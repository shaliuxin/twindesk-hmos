// TwinDesk 协议栈 —— WSS 控制通道 + 配对 + 会话。
// 移植自原版 windows/link.js（WSS 客户端：证书固定、配对、hello、心跳、重连）。
// 出处（MLA）：InukaAsith. "windows/link.js". TwinDesk 源码仓库, github.com/InukaAsith/TwinDesk.
//
// 配对时序（与主机侧 windows/hostpair.js 逐字段核对过）：
//   连上 → pair.start{v,id,name,os,commit=sha256(nw)} → pair.nonce{nonce=nm}
//   → pair.reveal{nonce=nw} → 双端显示 sasCode(fp,nw,nm) → 用户确认 pair.confirm{}
//   → 主机侧 Allow → pair.ok{token,macId,macName,os} → 存配对 → hello{token,fx:1} → welcome
//   → 每 1s PING{ts} / PONG{ts}，静默 8s 断开。
//
// 平台偏差（如实记录）：
// 1. 证书固定未移植：原版在 TLS upgrade 事件读对端证书 SHA-256 指纹并比对（link.js:288,396）。
//    鸿蒙 @ohos.net.webSocket 不暴露对端证书（WebSocketOpenInfo 无证书字段），无法读取。
//    替代：SAS 配对码所需的 fp 改用发现层信标里的 fp——两者同源同值（main.js:583 把 identity
//    证书指纹塞进信标；hostpair.js:162 用同一指纹算码；identity.js:66 指纹=证书 SHA-256）。
//    安全影响：重连时无法检测「主机证书变了」（identity_changed 检查缺位）；会话仍需有效
//    token（主机校验），首次配对的信任锚是用户双端核对 SAS 码，与原版一致。
// 2. skipServerCertVerification（API 20+）对应原版 rejectUnauthorized:false；设备 API 低于 20
//    时该选项无效，连自签 WSS 会报证书错误——如实失败并在 DIAG 记录。
// 3. 未移植：蓝牙通道（ble）、Tailscale、Quiet  idle 心跳、fx2/il 输入通道、会话迁移（resume）。
//    这些在原版均为可选扩展，主机侧对缺失字段全部容忍（"older hosts: none"）。
// 4. 仅主控（guest）角色：主机侧服务器（server.js/hostpair.js）不在本移植范围。

import { webSocket } from '@kit.NetworkKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import {
  TD_PROTOCOL_VERSION, TD_PORT, TD_PING_MS, TD_TIMEOUT_MS, TD_HELLO_TIMEOUT_MS,
  TD_RECONNECT_MS, TD_OS_WIN, TD_OS_MAC, TD_OS_LINUX, TD_OS_ANDROID, TD_OS_IOS,
  TD_E_BAD_TOKEN, TD_E_VERSION_MISMATCH, TD_E_PAIR_REFUSED, TD_E_PAIR_TIMEOUT,
  TD_E_BUSY, TD_E_REPLACED, TD_E_RELEASED, MsgType,
  tdRandomHex, tdCommitOf, tdSasCode,
} from './Protocol';
import { TdDevice } from './Identity';

const DOMAIN: number = 0xFF00;
const STORE_NAME: string = 'td_link';
const KEY_PAIRING: string = 'pairing';
const NETWORK_RETRY_MS: number = 15000;

// 配对记录（原版 store.save 的 pairing 对象）。
export class TdPairing {
  macId: string = '';
  macName: string = '';
  address: string = '';
  port: number = TD_PORT;
  fp: string = '';
  token: string = '';
  os: string = TD_OS_WIN;
  route: string = '';
}

// 配对过程状态（原版 link.pairState）。phase: connecting|starting|code|waiting|failed。
export class TdPairState {
  phase: string = 'connecting';
  address: string = '';
  port: number = TD_PORT;
  macName: string = '';
  id: string = '';
  route: string = '';
  code: string = '';
  error: string = '';
}

// startPairing 入参（原版 {address, port, macName, id, route}；fp 为平台适配新增，见文件头偏差 1）。
export class TdPairOpts {
  address: string = '';
  port: number = TD_PORT;
  macName: string = '';
  id: string = '';
  route: string = '';
  fp: string = '';
}

// 地址解析回调：按 macId 查发现层（原版 resolveAddress）。
export class TdSeen {
  address: string = '';
  port: number = TD_PORT;
}

export class TdLinkEvents {
  onState: (() => void) | null = null;
  onWelcome: (() => void) | null = null;
  onClosed: (() => void) | null = null;
  // 认证通过后的业务消息（剪贴板/收屏等，按 t 分发）。
  onMessage: ((msg: Record<string, Object>) => void) | null = null;
}

// 配对持久化钩子（#25 M2，对应原版 links.js:_newLink 的 store:{load,save,clear} 闭包）：
// 多链路时由 LinkManager 注入——每台主机的配对记录由管理器统一存 pairings 列表；
// 不注入（store=null）时 Link 用自身默认存储（td_link/pairing 单键，向后兼容一对一）。
export class TdLinkStore {
  load: (() => TdPairing | null) | null = null;
  save: ((p: TdPairing) => void) | null = null;
  clear: (() => void) | null = null;
}

export class Link {
  private device: TdDevice = new TdDevice();
  private ctx: Context | null = null;
  private events: TdLinkEvents = new TdLinkEvents();
  private resolveAddress: ((macId: string) => TdSeen | null) | null = null;
  // 配对持久化钩子（#25 M2）：null = 默认单键存储；LinkManager 注入列表存储。
  private store: TdLinkStore | null = null;

  // 镜像探针（#21）用：当前配对记录（地址/端口），未配对时为 null。只读。
  pairedEndpoint(): TdPairing | null {
    return this.pairing;
  }

  private pairing: TdPairing | null = null;
  private pairState: TdPairState | null = null;
  private statusState: string = 'not_paired';
  private statusMessage: string = '';
  private rttValue: number = -1; // -1 = 无（原版 null）
  private busyBy: string = '';
  private mode: string = '';
  private authed: boolean = false;
  private stoppedWhy: string = ''; // '' | 'local' | 'released' | 'replaced'
  private stoppedMessage: string = '';
  private takeover: boolean = false;
  private attempt: number = 0;

  private ws: webSocket.WebSocket | null = null;
  private wsOpened: boolean = false;
  private lastRx: number = 0;
  private lastError: string = '';
  private seq: number = 0;
  private pairingFp: string = ''; // 本轮配对用的 fp（信标指纹，SAS 算码用）
  private nw: string = '';
  private nm: string = '';

  private pingTimerId: number = -1;
  private helloTimerId: number = -1;
  private reconnectTimerId: number = -1;
  private openTimerId: number = -1; // connect 10s 超时兜底（真机有无声挂起实证）

  // ---- 生命周期 ----

  // 初始化：加载已存配对（形状校验同 main.js:276）。
  // store（#25 M2）非空时配对记录由外部（LinkManager）提供/持久化；为空时走默认单键存储。
  async init(ctx: Context, device: TdDevice, events: TdLinkEvents,
    resolveAddress: ((macId: string) => TdSeen | null) | null,
    store?: TdLinkStore | null): Promise<void> {
    this.ctx = ctx;
    this.device = device;
    this.events = events;
    this.resolveAddress = resolveAddress;
    this.store = store || null;
    this.pairing = this.store && this.store.load ? this.store.load() : await this._loadPairing();
    this.statusState = this.pairing ? 'connecting' : 'not_paired';
  }

  // 已配对则连会话（原版 start()）。
  start(): void {
    if (this.pairing) {
      this._connect('session');
    }
  }

  private async _loadPairing(): Promise<TdPairing | null> {
    if (!this.ctx) {
      return null;
    }
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: STORE_NAME });
      const raw: string = store.getSync(KEY_PAIRING, '') as string;
      if (!raw) {
        return null;
      }
      const m: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const p: TdPairing = new TdPairing();
      p.macId = String(m['macId'] || '');
      p.macName = String(m['macName'] || '');
      p.address = String(m['address'] || '');
      p.port = Number(m['port']) || TD_PORT;
      p.fp = String(m['fp'] || '');
      p.token = String(m['token'] || '');
      p.os = String(m['os'] || TD_OS_WIN);
      p.route = String(m['route'] || '');
      // 形状校验（同 main.js:276：macId/token/fp/address 齐才算有效配对）
      if (p.macId && p.token && p.fp && p.address) {
        return p;
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_loadPairing: ${(e as Error).message}`);
    }
    return null;
  }

  private async _savePairing(): Promise<void> {
    if (!this.ctx || !this.pairing) {
      return;
    }
    try {
      const p: TdPairing = this.pairing;
      const rec: Record<string, Object> = {
        'macId': p.macId, 'macName': p.macName, 'address': p.address, 'port': p.port,
        'fp': p.fp, 'token': p.token, 'os': p.os,
      };
      if (p.route) {
        rec['route'] = p.route;
      }
      if (this.store && this.store.save) {
        // #25 M2：管理器注入的列表存储（links.js:_save → pairings.json 语义）。
        this.store.save(p);
        return;
      }
      const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: STORE_NAME });
      await store.put(KEY_PAIRING, JSON.stringify(rec));
      await store.flush();
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_savePairing: ${(e as Error).message}`);
    }
  }

  // ---- 公共 API ----

  // 发起配对（原版 startPairing）。fp 为空时无法算 SAS 码，直接如实失败。
  startPairing(opts: TdPairOpts): void {
    if (this.reconnectTimerId >= 0) {
      clearTimeout(this.reconnectTimerId);
      this.reconnectTimerId = -1;
    }
    const ps: TdPairState = new TdPairState();
    ps.address = opts.address;
    ps.port = opts.port || TD_PORT;
    ps.macName = opts.macName || opts.address;
    ps.id = opts.id || '';
    ps.route = opts.route || '';
    this.pairState = ps;
    this.pairingFp = opts.fp || '';
    if (!this.pairingFp) {
      // 原版用 TLS 握手指纹，本移植用信标指纹；拿不到指纹就没法算双端一致的 SAS 码。
      this._pairFailed("Can't get a pairing fingerprint for this device.");
      return;
    }
    this._connect('pair');
    this._changed();
  }

  // 用户核对双端码一致后确认（原版 confirmCode）。
  confirmCode(): void {
    const ps: TdPairState | null = this.pairState;
    if (!ps || ps.phase !== 'code' || this.mode !== 'pair') {
      return;
    }
    this._raw({ 't': MsgType.PAIR_CONFIRM });
    ps.phase = 'waiting';
    this._changed();
  }

  cancelPair(): void {
    const ps: TdPairState | null = this.pairState;
    if (!ps) {
      return;
    }
    if (this.mode === 'pair' && ps.phase !== 'failed') {
      this._raw({ 't': MsgType.PAIR_CANCEL });
    }
    this.pairState = null;
    if (this.mode === 'pair') {
      this._closeSocket();
    }
    this._resume();
  }

  // 主动断开（原版 disconnect）。
  disconnect(): void {
    if (!this.pairing) {
      return;
    }
    this.stoppedWhy = 'local';
    this.stoppedMessage = '';
    if (this.reconnectTimerId >= 0) {
      clearTimeout(this.reconnectTimerId);
      this.reconnectTimerId = -1;
    }
    if (this.authed) {
      this._raw({ 't': MsgType.BYE }); // 故意：主机不等我们（同原版）
    }
    this._closeSocket();
    this._setStatus('stopped', '');
  }

  // 重连 / Take over（原版 connect）。
  connect(takeover: boolean): void {
    if (!this.pairing || this.pairingActive) {
      return;
    }
    this.stoppedWhy = '';
    this.stoppedMessage = '';
    this.takeover = !!takeover;
    this.attempt = 0;
    this._connect('session');
  }

  // 忘记配对（原版 forget）。
  forget(): void {
    this.stoppedWhy = '';
    this.stoppedMessage = '';
    if (this.reconnectTimerId >= 0) {
      clearTimeout(this.reconnectTimerId);
      this.reconnectTimerId = -1;
    }
    this._closeSocket();
    this._clearPairingStore();
    this.pairing = null;
    this._setStatus('not_paired', '');
  }

  // 选择经哪张网络连主机（原版 setRoute；会话迁移未移植，仅存选择）。
  setRoute(address: string): void {
    if (!this.pairing) {
      return;
    }
    const route: string = (typeof address === 'string' && /^(\d{1,3})(\.\d{1,3}){3}$/.test(address)) ? address : '';
    if ((this.pairing.route || '') === route) {
      return;
    }
    this.pairing.route = route;
    this._savePairing();
    this._changed();
    if (!route || this.stoppedWhy || this.pairingActive) {
      return;
    }
    if (!this.authed) {
      this.poke();
    }
  }

  //  poke（原版 poke）：立刻再试一次。
  poke(): void {
    if (!this.pairing || this.pairingActive || this.ws || this.stoppedWhy || this.statusState === 'identity_changed') {
      return;
    }
    this.attempt = 0;
    if (this.reconnectTimerId >= 0) {
      clearTimeout(this.reconnectTimerId);
    }
    this.reconnectTimerId = setTimeout(() => {
      if (!this.pairing || this.pairingActive) {
        return;
      }
      this._connect('session');
    }, 300);
  }

  get pairingActive(): boolean {
    return !!this.pairState && this.pairState.phase !== 'failed';
  }

  // 状态快照（原版 snapshot()，字段逐一对应；rtt 无值时省略键，UI 真值判断与 null 等价）。
  snapshot(): Record<string, Object | null> {
    const p: TdPairing | null = this.pairing;
    const link: Record<string, Object> = {
      'state': this.statusState,
      'message': this.statusMessage,
      'busy': this.authed ? '' : this.busyBy,
      'macName': p ? p.macName : '',
      'address': p ? p.address : '',
      'transport': this.authed ? 'ip' : '',
    };
    if (this.rttValue >= 0) {
      link['rtt'] = this.rttValue;
    }
    // 原版 link.js:117-118：pairing/paired 两键恒在（非活跃时显式 null）。
    // 桩的 __tdPushState 是 Object.assign 合并语义——省略键会残留旧值，
    // 导致配对横幅关不掉（2026-12-06 真机实证），故必须显式置 null。
    const out: Record<string, Object | null> = { 'link': link, 'pairing': null, 'paired': null };
    if (this.pairState) {
      const ps: TdPairState = this.pairState;
      const pairingRec: Record<string, Object> = {
        'phase': ps.phase, 'address': ps.address, 'port': ps.port, 'macName': ps.macName,
        'id': ps.id, 'route': ps.route, 'code': ps.code, 'error': ps.error,
      };
      out['pairing'] = pairingRec;
    }
    if (p) {
      const pairedRec: Record<string, Object> = {
        'macId': p.macId, 'macName': p.macName, 'address': p.address, 'port': p.port,
        'os': p.os, 'route': p.route,
      };
      out['paired'] = pairedRec;
    }
    return out;
  }

  getStatus(): string {
    return this.statusState;
  }

  // rtt 读数（#25 M2，peers 状态用）：-1 = 无（原版 null）。
  getRtt(): number {
    return this.rttValue;
  }

  // 配对进行中的状态记录（#25 M2，配对横幅用；原版 links.js pairState() 的对应物）。
  // 无进行中配对时返回 null。字段与 snapshot() 的 pairing 记录一致。
  currentPairState(): Record<string, Object> | null {
    const ps: TdPairState | null = this.pairState;
    if (!ps) {
      return null;
    }
    return {
      'phase': ps.phase, 'address': ps.address, 'port': ps.port, 'macName': ps.macName,
      'id': ps.id, 'route': ps.route, 'code': ps.code, 'error': ps.error,
    };
  }

  // ---- 连接 ----

  private _connect(mode: string): void {
    if (mode === 'session' && !this.pairingActive) {
      this.pairState = null;
    }
    this._closeSocket();
    if (this.reconnectTimerId >= 0) {
      clearTimeout(this.reconnectTimerId);
      this.reconnectTimerId = -1;
    }
    this.mode = mode;
    this.nw = '';
    this.nm = '';
    let address: string = '';
    let port: number = TD_PORT;
    if (mode === 'pair') {
      const ps: TdPairState | null = this.pairState;
      if (!ps) {
        return;
      }
      address = ps.address;
      port = ps.port;
    } else {
      const p: TdPairing | null = this.pairing;
      if (!p) {
        return;
      }
      address = p.address;
      port = p.port;
      // 选路：pairing.route 优先，其次发现层看到的地址（原版 routesOf 简化；会话迁移未移植）
      if (p.route) {
        address = p.route;
      } else if (this.resolveAddress) {
        const seen: TdSeen | null = this.resolveAddress(p.macId);
        if (seen && seen.address) {
          address = seen.address;
          port = seen.port;
        }
      }
    }
    const seq: number = ++this.seq;
    this._open(address, port, seq);
  }

  private _open(address: string, port: number, seq: number): void {
    if (!address) {
      return;
    }
    const ws: webSocket.WebSocket = webSocket.createWebSocket();
    this.ws = ws;
    this.wsOpened = false;
    // 真机实证（2026-12-06）：对自签证书主机 connect 可能既不开也不报错（无声挂起），
    // 加 10s 超时兜底——超时如实记失败并走 _onClose 的重连退避，不无限等。
    if (this.openTimerId >= 0) {
      clearTimeout(this.openTimerId);
    }
    this.openTimerId = setTimeout(() => {
      this.openTimerId = -1;
      if (ws !== this.ws || seq !== this.seq || this.wsOpened) {
        return;
      }
      hilog.warn(DOMAIN, 'twindesk', `[link] connect timeout (10s) wss://${address}:${port}`);
      this.lastError = 'Connection timed out';
      try {
        ws.close();
      } catch (e) {
        // 未建立的连接，忽略
      }
      this._onClose();
    }, 10000);
    ws.on('open', () => {
      if (ws !== this.ws || seq !== this.seq) {
        return;
      }
      if (this.openTimerId >= 0) {
        clearTimeout(this.openTimerId);
        this.openTimerId = -1;
      }
      this.wsOpened = true;
      hilog.info(DOMAIN, 'twindesk', `[link] ws open (mode=${this.mode})`);
      this._onOpen();
    });
    ws.on('message', (err: BusinessError, data: string | ArrayBuffer) => {
      if (err || ws !== this.ws || seq !== this.seq) {
        return;
      }
      this.lastRx = Date.now();
      if (typeof data === 'string') {
        this._onMessage(data as string);
      }
    });
    ws.on('close', () => {
      if (ws !== this.ws || seq !== this.seq) {
        return;
      }
      this._onClose();
    });
    ws.on('error', (err: Error) => {
      if (ws === this.ws) {
        this.lastError = err.message;
        hilog.warn(DOMAIN, 'twindesk', `[link] ws error: ${err.message}`);
      }
    });
    const url: string = 'wss://' + address + ':' + port;
    hilog.info(DOMAIN, 'twindesk', `[link] connecting ${url} mode=${this.mode}`);
    // skipServerCertVerification（API 20+）对应原版 rejectUnauthorized:false（自签证书，指纹固定）。
    ws.connect(url, { skipServerCertVerification: true }, (err: Error) => {
      if (err) {
        hilog.warn(DOMAIN, 'twindesk', `[link] connect failed: ${err.message}`);
        this.lastError = err.message;
        if (ws === this.ws && !this.authed) {
          this._onClose();
        }
      }
    });
  }

  private _onOpen(): void {
    this.lastRx = Date.now();
    this.lastError = '';
    if (this.mode === 'pair') {
      this._pairStart();
      return;
    }
    // 原版此处比对 seenFp 与 pairing.fp（identity_changed）——鸿蒙读不到对端证书，跳过（见文件头偏差 1）。
    this._hello();
  }

  // 配对第一步：nw=randomHex(16)，commit=sha256(nw)（原版 _onOpen 的 pair 分支）。
  private async _pairStart(): Promise<void> {
    try {
      this.nw = await tdRandomHex(16);
      const commit: string = await tdCommitOf(this.nw);
      this._raw({
        't': MsgType.PAIR_START, 'v': TD_PROTOCOL_VERSION,
        // 身份=手机（#22）：GT37 端 isPhoneOs(os)∈{android,ios} 才启用手机功能
        //（发现/镜像/phone 视图，protocol.js:640）。与上游安卓客户端（PhoneInfo.kt/Link.kt）一致。
        'id': this.device.id, 'name': this.device.name, 'os': TD_OS_ANDROID, 'commit': commit,
      });
      hilog.info(DOMAIN, 'twindesk', `[pair] pair.start sent (commit=${commit.slice(0, 12)}…)`);
      if (this.pairState) {
        this.pairState.phase = 'starting';
      }
      this._changed();
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_pairStart: ${(e as Error).message}`);
      this._pairFailed('Pairing failed (' + ((e as Error).message) + ').');
    }
  }

  private _hello(): void {
    const p: TdPairing | null = this.pairing;
    if (!p) {
      return;
    }
    const msg: Record<string, Object> = {
      't': MsgType.HELLO, 'v': TD_PROTOCOL_VERSION,
      // 身份=手机（#22）：同 _pairStart 的 os 说明。已配对记录不受影响（fp 在证书层）。
      'id': this.device.id, 'name': this.device.name, 'os': TD_OS_ANDROID,
      'token': p.token, 'fx': 1,
    };
    if (this.takeover) {
      msg['takeover'] = true;
    }
    this._raw(msg);
    this.helloTimerId = setTimeout(() => {
      this.lastError = 'No welcome from {name}';
      if (this.ws) {
        try {
          this.ws.close();
        } catch (e) {
          // 已关闭
        }
      }
    }, TD_HELLO_TIMEOUT_MS);
  }

  private _onMessage(text: string): void {
    let msg: Record<string, Object> | null = null;
    try {
      msg = JSON.parse(text) as Record<string, Object>;
    } catch (e) {
      return;
    }
    if (!msg) {
      return;
    }
    const t: string = String(msg['t'] || '');
    if (!t) {
      return;
    }
    this.lastRx = Date.now();
    if (t !== MsgType.PING && t !== MsgType.PONG) {
      hilog.info(DOMAIN, 'twindesk', `[link] rx t=${t}`); // 心跳除外，避免刷屏
    }
    switch (t) {
      case MsgType.PAIR_NONCE:
        this._onNonce(msg);
        break;
      case MsgType.PAIR_OK:
        this._onPairOk(msg);
        break;
      case MsgType.PAIR_CANCEL:
        this._pairFailed('Pairing was cancelled on {name}.');
        break;
      case MsgType.WELCOME:
        this._onWelcome(msg);
        break;
      case MsgType.ERROR:
        this._onError(msg);
        break;
      case MsgType.PING:
        if (this.authed && this.wsOpened) {
          this._raw({ 't': MsgType.PONG, 'ts': msg['ts'] });
        }
        break;
      case MsgType.PONG: {
        const ts: Object | undefined = msg['ts'];
        if (typeof ts === 'number' && (ts as number) >= 0) {
          this.rttValue = Math.max(0, Date.now() - (ts as number));
        }
        this._changed();
        break;
      }
      default:
        if (this.authed && this.events.onMessage) {
          this.events.onMessage(msg);
        }
        break;
    }
  }

  // 配对第二步：收主机 nonce，校验格式，回 reveal，算双端 SAS 码（原版 _onNonce）。
  private _onNonce(msg: Record<string, Object>): void {
    const ps: TdPairState | null = this.pairState;
    if (this.mode !== 'pair' || !ps || !this.nw || this.nm) {
      return;
    }
    const nonce: string = String(msg['nonce'] || '');
    if (!/^[0-9a-f]{32,128}$/.test(nonce) || nonce.length % 2 !== 0) {
      this._pairFailed('{Name} sent a bad pairing message.');
      return;
    }
    this.nm = nonce;
    this._raw({ 't': MsgType.PAIR_REVEAL, 'nonce': this.nw });
    tdSasCode(this.pairingFp, this.nw, this.nm).then((code: string) => {
      if (this.pairState) {
        this.pairState.code = code;
        this.pairState.phase = 'code';
      }
      this._changed();
    }).catch((e: Error) => {
      hilog.warn(DOMAIN, 'twindesk', `_onNonce sas: ${e.message}`);
      this._pairFailed('Pairing failed (' + e.message + ').');
    });
  }

  // 配对完成：存配对（token/macId），切会话模式，发 hello（原版 _onPairOk）。
  private _onPairOk(msg: Record<string, Object>): void {
    const ps: TdPairState | null = this.pairState;
    if (this.mode !== 'pair' || !ps || ps.phase !== 'waiting') {
      return;
    }
    const token: string = String(msg['token'] || '');
    const macId: string = String(msg['macId'] || '');
    if (!token || !macId) {
      this._pairFailed('{Name} sent a bad pairing message.');
      return;
    }
    const p: TdPairing = new TdPairing();
    p.macId = macId;
    const macName: string = String(msg['macName'] || '');
    p.macName = macName ? macName : ps.macName;
    p.address = ps.address;
    p.port = ps.port;
    p.fp = this.pairingFp;
    p.token = token;
    p.os = Link.osOf(String(msg['os'] || ''));
    if (ps.route) {
      p.route = ps.route;
    }
    this.pairing = p;
    this._savePairing();
    this.pairState = null;
    this.mode = 'session';
    this._setStatus('connecting', '');
    this._hello();
  }

  // 会话建立（原版 _onWelcome）：起心跳，状态 connected。
  private _onWelcome(msg: Record<string, Object>): void {
    if (this.mode !== 'session' || this.authed) {
      return;
    }
    if (this.helloTimerId >= 0) {
      clearTimeout(this.helloTimerId);
      this.helloTimerId = -1;
    }
    this.authed = true;
    this.attempt = 0;
    const p: TdPairing | null = this.pairing;
    if (p) {
      const macName: string = String(msg['macName'] || '');
      if (macName && macName !== p.macName) {
        p.macName = macName;
      }
      const os: string = Link.osOf(String(msg['os'] || p.os));
      if (os !== p.os) {
        p.os = os;
      }
      this._savePairing();
    }
    this.rttValue = -1;
    if (this.pingTimerId >= 0) {
      clearInterval(this.pingTimerId);
    }
    this.pingTimerId = setInterval(() => {
      this._beat();
    }, TD_PING_MS);
    this.takeover = false;
    this.busyBy = '';
    this._setStatus('connected', '');
    if (this.events.onWelcome) {
      this.events.onWelcome();
    }
  }

  // 心跳（原版 _onWelcome 内 beat 的网络分支；Quiet idle 未移植）。
  private _beat(): void {
    const now: number = Date.now();
    if (now - this.lastRx > TD_TIMEOUT_MS) {
      this.lastError = '{Name} stopped answering';
      if (this.ws) {
        try {
          this.ws.close();
        } catch (e) {
          // 已关闭
        }
      }
      return;
    }
    if (this.wsOpened) {
      this._raw({ 't': MsgType.PING, 'ts': now });
    }
  }

  private _onError(msg: Record<string, Object>): void {
    const code: string = String(msg['code'] || '');
    if (this.mode === 'pair') {
      let why: string = '';
      if (code === TD_E_VERSION_MISMATCH) {
        why = '{Name} runs a different TwinDesk version. Update both apps.';
      } else if (code === TD_E_PAIR_REFUSED) {
        why = '{Name} refused pairing.';
      } else if (code === TD_E_PAIR_TIMEOUT) {
        why = 'Pairing timed out.';
      } else if (code === TD_E_BUSY) {
        why = '{Name} is already pairing with another device.';
      } else {
        why = 'Pairing failed (' + code + ').';
      }
      this._pairFailed(why);
      return;
    }
    if (code === TD_E_BAD_TOKEN) {
      this.forget();
      this._setStatus('not_paired', 'Your Mac forgot {me}. Pair again.');
      return;
    }
    if (code === TD_E_VERSION_MISMATCH) {
      this.lastError = '{Name} runs a different TwinDesk version. Update both apps.';
    } else if (code === TD_E_REPLACED || code === TD_E_RELEASED) {
      this.stoppedWhy = code;
      const m: string = String(msg['message'] || (code === TD_E_RELEASED ? '{Name} disconnected' : 'Another device took over'));
      this.stoppedMessage = m.slice(0, 120);
    } else if (code === TD_E_BUSY) {
      this.lastError = '';
      this.busyBy = String(msg['message'] || 'In use by another device').slice(0, 120);
    } else {
      this.lastError = '{Name} closed the link (' + code + ')';
    }
    // 主机发错后关闭 socket，_onClose 负责重连（同原版）。
  }

  private _pairFailed(error: string): void {
    const ps: TdPairState | null = this.pairState;
    if (!ps) {
      return;
    }
    ps.phase = 'failed';
    ps.error = error;
    this._closeSocket();
    this._changed();
    this._resume();
  }

  private _onClose(): void {
    const wasAuthed: boolean = this.authed;
    this._clearSocketTimers();
    this.ws = null;
    this.wsOpened = false;
    this.authed = false;
    if (wasAuthed && this.events.onClosed) {
      this.events.onClosed();
    }
    if (this.mode === 'pair') {
      const ps: TdPairState | null = this.pairState;
      if (ps && ps.phase !== 'failed') {
        const nobody: boolean = /^(ECONNREFUSED|ETIMEDOUT|EHOSTUNREACH|ENETUNREACH)$/.test(this.lastError);
        this._pairFailed(ps.phase === 'connecting'
          ? (nobody ? 'No TwinDesk at ' + ps.address + '.' : 'Could not connect to ' + ps.address + (this.lastError ? ' (' + this.lastError + ')' : '') + '.')
          : 'The connection to {name} closed.');
      }
      return;
    }
    if (this.stoppedWhy) {
      this._setStatus('stopped', this.stoppedMessage);
      return;
    }
    if (this.pairing && this.statusState !== 'identity_changed') {
      this._scheduleReconnect();
    }
  }

  private _resume(): void {
    if (this.pairing) {
      this.attempt = 0;
      if (!this.ws || this.mode !== 'session') {
        this._scheduleReconnect();
      }
    } else {
      this._setStatus('not_paired', this.statusMessage);
    }
  }

  private _scheduleReconnect(): void {
    if (this.reconnectTimerId >= 0) {
      clearTimeout(this.reconnectTimerId);
      this.reconnectTimerId = -1;
    }
    if (this.stoppedWhy) {
      this._setStatus('stopped', this.stoppedMessage);
      return;
    }
    const delays: number[] = TD_RECONNECT_MS;
    const delay: number = this.busyBy ? 10000 : delays[Math.min(this.attempt, delays.length - 1)];
    this.attempt++;
    this._setStatus('reconnecting', this.lastError);
    this.reconnectTimerId = setTimeout(() => {
      if (!this.pairing || this.pairingActive) {
        return;
      }
      // 发现层看到的新地址优先（同原版 _scheduleReconnect）
      if (this.resolveAddress) {
        const seen: TdSeen | null = this.resolveAddress(this.pairing.macId);
        if (seen && (seen.address !== this.pairing.address || seen.port !== this.pairing.port)) {
          this.pairing.address = seen.address;
          this.pairing.port = seen.port;
          this._savePairing();
        }
      }
      this._connect('session');
    }, delay);
  }

  private _closeSocket(): void {
    const ws: webSocket.WebSocket | null = this.ws;
    this._clearSocketTimers();
    this.seq++;
    this.ws = null;
    this.wsOpened = false;
    const wasAuthed: boolean = this.authed;
    this.authed = false;
    if (wasAuthed && this.events.onClosed) {
      this.events.onClosed();
    }
    if (!ws) {
      return;
    }
    try {
      ws.close();
    } catch (e) {
      // 已关闭
    }
  }

  private _clearSocketTimers(): void {
    if (this.pingTimerId >= 0) {
      clearInterval(this.pingTimerId);
      this.pingTimerId = -1;
    }
    if (this.helloTimerId >= 0) {
      clearTimeout(this.helloTimerId);
      this.helloTimerId = -1;
    }
  }

  private async _clearPairingStore(): Promise<void> {
    if (this.store && this.store.clear) {
      // #25 M2：管理器注入的列表存储（links.js:_drop → pairings 移除语义）。
      this.store.clear();
      return;
    }
    if (!this.ctx) {
      return;
    }
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: STORE_NAME });
      await store.delete(KEY_PAIRING);
      await store.flush();
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_clearPairingStore: ${(e as Error).message}`);
    }
  }

  // 业务消息发送入口（剪贴板等，原版 link.send 的对应物）：返回是否已提交发送。
  // 原版 link.send 在未连接时返回 false；发送失败（socket 错误）由 close/error 路径处理。
  sendBusiness(msg: Record<string, Object>): boolean {
    if (this.ws && this.wsOpened) {
      this._raw(msg);
      return true;
    }
    return false;
  }

  private _raw(msg: Record<string, Object>): void {
    if (this.ws && this.wsOpened) {
      try {
        this.ws.send(JSON.stringify(msg), (err: Error) => {
          if (err) {
            hilog.warn(DOMAIN, 'twindesk', `[link] send ${String(msg['t'])}: ${err.message}`);
          }
        });
      } catch (e) {
        hilog.warn(DOMAIN, 'twindesk', `_raw: ${(e as Error).message}`);
      }
    }
  }

  private _setStatus(state: string, message: string): void {
    this.statusState = state;
    this.statusMessage = message;
    if (state !== 'connected') {
      this.rttValue = -1;
    }
    this._changed();
  }

  private _changed(): void {
    if (this.events.onState) {
      this.events.onState();
    }
  }

  // 老消息无 os 视为 Mac（同原版 osOf）。
  static osOf(o: string): string {
    return (o === TD_OS_MAC || o === TD_OS_WIN || o === TD_OS_LINUX || o === TD_OS_ANDROID || o === TD_OS_IOS)
      ? o : TD_OS_MAC;
  }
}