// TwinDesk 协议栈 —— 多链路管理器（#25 M2）。
// 移植自原版 windows/mesh/links.js（LinkManager：Map<macId, Link>、pairings 列表持久化、
// 单配对进行中、MAX_DEVICES 上限、_save/_drop 存储闭包）。
// 出处（MLA）：InukaAsith. "windows/mesh/links.js". TwinDesk 源码仓库, github.com/InukaAsith/TwinDesk.
//
// 与原版逐条对齐的语义：
// - 持久化：preferences 'td_link' store，新键 'pairings'（JSON 数组，= 原版 pairings.json）；
//   首次加载时若列表键缺失而旧 'pairing' 单键有效则迁移并删除旧键（= links.js:_load 的
//   OLD_FILE 迁移语义）。升级后旧配对（如 GT37）免重配对。
// - startPairing 一次一个：pairLink 存在且 phase !== 'failed' → 拒绝（links.js:70-73）。
// - 容量：TD_MAX_DEVICES（= 原版 protocol.js MAX_DEVICES: 10）。
// - 选择（hub.js 语义）：第一个连接成功的设备自动被选；选中者断开 → 另选一个连接的。
// - forget(id)：Link.forget() → store.clear 闭包 → _drop（Map 删除 + 列表持久化 + 选择清理）。
//
// 未移植（范围决策，如实记录）：
// - inbound server（server.js）/ tie-break 等待 / BLE 通道 / addGrant（设备互介）/ alts 地址轮询：
//   这些是原版主机侧或互配（两台电脑互拨）场景的扩展；本移植为纯主控（guest）单向拨出，
//   互配去重靠 MAX_DEVICES 与配对流程本身，缺这些不影响多设备配对与连接。

import { hilog } from '@kit.PerformanceAnalysisKit';
import { preferences } from '@kit.ArkData';
import { TD_MAX_DEVICES, TD_PORT, TD_OS_WIN } from './Protocol';
import { TdDevice } from './Identity';
import { Link, TdPairOpts, TdSeen, TdLinkEvents, TdLinkStore, TdPairing } from './Link';

const DOMAIN: number = 0xFF00;
const STORE_NAME: string = 'td_link';
const KEY_PAIRINGS: string = 'pairings';
const KEY_PAIRING: string = 'pairing'; // 旧单键（一对一版数据，迁移源）

// 管理器事件（TwinDeskCore 注入）：
// onChange —— 任一链路状态变化/选择变化（对应原版 links 'change' 事件）；
// onWelcome/onClosed/onMessage —— 带链路 macId（原版 EventEmitter 的 (link, msg) 对应物）。
export class TdManagerEvents {
  onChange: (() => void) | null = null;
  onWelcome: ((id: string) => void) | null = null;
  onClosed: ((id: string) => void) | null = null;
  onMessage: ((id: string, msg: Record<string, Object>) => void) | null = null;
}

export class LinkManager {
  private links: Map<string, Link> = new Map(); // macId -> Link（原版 this.links Map）
  private pairLink: Link | null = null; // 进行中的配对链路（尚未成链路）
  private entries: TdPairing[] = []; // pairings 列表（持久化镜像）
  private selectedId: string | null = null; // hub 选择语义
  private events: TdManagerEvents = new TdManagerEvents();
  private ctx: Context | null = null;
  private device: TdDevice = new TdDevice();
  private resolveAddress: ((macId: string) => TdSeen | null) | null = null;
  private closed: boolean = false;
  // 无任何链路时的兜底：未初始化的 Link（pairing=null、status=not_paired、发送恒 false）。
  // 渲染层判空路径与一对一版未配对时完全一致。
  private fallback: Link = new Link();

  // 初始化：加载 pairings 列表（含旧单键迁移），为每个条目建 Link。
  async init(ctx: Context, device: TdDevice, events: TdManagerEvents,
    resolveAddress: ((macId: string) => TdSeen | null) | null): Promise<void> {
    this.ctx = ctx;
    this.device = device;
    this.events = events;
    this.resolveAddress = resolveAddress;
    this.entries = this._load();
    for (const entry of this.entries) {
      const link: Link = this._newLink(entry);
      this.links.set(entry.macId, link);
    }
    hilog.info(DOMAIN, 'twindesk', `[manager] init: ${this.links.size} paired host(s)`);
  }

  // ---- 公共 API ----

  list(): Link[] {
    const out: Link[] = [];
    this.links.forEach((link: Link): void => { out.push(link); });
    return out;
  }

  get(id: string): Link | null {
    const link: Link | undefined = this.links.get(id);
    return link ? link : null;
  }

  // 进行中的配对状态（原版 links.pairState() 的对应物）；无进行中配对时 null。
  pairState(): Record<string, Object | null> | null {
    const link: Link | null = this.pairLink;
    return link ? link.currentPairState() : null;
  }

  // 拨号配对（原版 startPairing，一次一个 + MAX_DEVICES 上限）。
  startPairing(opts: TdPairOpts): boolean {
    if (this.closed) {
      return false;
    }
    const cur: Link | null = this.pairLink;
    if (cur) {
      if (cur.pairingActive) {
        return false; // 已有配对进行中（phase !== 'failed'）
      }
      this.cancelPair();
    }
    if (this.links.size >= TD_MAX_DEVICES) {
      hilog.warn(DOMAIN, 'twindesk', '[manager] startPairing: MAX_DEVICES reached');
      return false;
    }
    const link: Link = this._newLink(null);
    this.pairLink = link;
    link.startPairing(opts);
    this._notifyChange();
    return true;
  }

  confirmCode(): void {
    const link: Link | null = this.pairLink;
    if (link) {
      link.confirmCode();
    }
  }

  cancelPair(): void {
    const link: Link | null = this.pairLink;
    if (!link) {
      return;
    }
    this.pairLink = null;
    link.cancelPair();
    this._notifyChange();
  }

  // 忘记某主机（原版 manager.forget → link.forget → store.clear → _drop）。
  forget(id: string): void {
    const link: Link | null = this.get(id);
    if (!link) {
      hilog.warn(DOMAIN, 'twindesk', `[manager] forget: unknown id ${id}`);
      return;
    }
    link.forget(); // → _drop：Map 删除 + 列表持久化 + 选择清理 + onChange
  }

  // 选择（hub.select 语义：要求目标已连接）。返回是否选中。
  select(id: string): boolean {
    const link: Link | null = this.get(id);
    if (!link || link.getStatus() !== 'connected') {
      return false;
    }
    if (this.selectedId === id) {
      return true;
    }
    this.selectedId = id;
    this._notifyChange();
    return true;
  }

  // 拨全部（原版 start()：for each link.start()）。
  start(): void {
    this._pickAuto();
    this.links.forEach((link: Link): void => { link.start(); });
  }

  // 收敛（原版 close() 的对应物）：全部断开（stoppedWhy='local'，不再重连）。存储保留。
  close(): void {
    this.closed = true;
    this.links.forEach((link: Link): void => { link.disconnect(); });
    const link: Link | null = this.pairLink;
    if (link) {
      this.pairLink = null;
      link.cancelPair();
    }
  }

  // 主链路（primaryLink）：选中者 → 第一个连接的 → 第一个 → 兜底空 Link。
  // TwinDeskCore 的所有业务闭包读 this.link（每次事件后刷新），即自动跟随主链路。
  primaryLink(): Link {
    if (this.selectedId !== null) {
      const sel: Link | undefined = this.links.get(this.selectedId);
      if (sel) {
        return sel;
      }
    }
    let firstConnected: Link | null = null;
    this.links.forEach((link: Link): void => {
      if (firstConnected === null && link.getStatus() === 'connected') {
        firstConnected = link;
      }
    });
    if (firstConnected !== null) {
      return firstConnected;
    }
    let anyLink: Link | null = null;
    this.links.forEach((link: Link): void => {
      if (anyLink === null) {
        anyLink = link;
      }
    });
    if (anyLink !== null) {
      return anyLink;
    }
    return this.fallback;
  }

  // peers 列表（原版 hub.peers() 的主控子集，sidebar-model.buildTiles 消费）：
  // {id, name, os, state, rtt, selected, connected, via, address, role}。
  // 经 __tdPushState 的 Object.assign 合并语义，此键必须恒为数组（可能为空）——
  // 省略键会残留旧值（2026-12-06 配对横幅教训同因）。
  peers(): Record<string, Object | null>[] {
    const out: Record<string, Object | null>[] = [];
    this.links.forEach((link: Link, id: string): void => {
      const p: TdPairing | null = link.pairedEndpoint();
      const connected: boolean = link.getStatus() === 'connected';
      const rtt: number = link.getRtt();
      const rec: Record<string, Object | null> = {
        'id': id,
        'name': p ? p.macName : '',
        'os': p ? p.os : TD_OS_WIN,
        'state': link.getStatus(),
        'rtt': connected && rtt >= 0 ? rtt : null,
        'address': p ? p.address : '',
        'role': 'guest',
        'selected': this.selectedId === id,
        'connected': connected,
        'via': [] as Object[],
      };
      out.push(rec);
    });
    return out;
  }

  // ---- internals ----

  private _idOf(link: Link): string {
    const p: TdPairing | null = link.pairedEndpoint();
    return p ? p.macId : '';
  }

  private _notifyChange(): void {
    if (this.events.onChange) {
      this.events.onChange();
    }
  }

  // 链路状态变化 → 选择自动维护（hub 语义：第一个连接的自动被选；选中者断开另选）。
  private _onLinkState(): void {
    this._pickAuto();
    this._notifyChange();
  }

  // 选择维护：选中者仍连接 → 保持；否则取第一个连接的（Map 插入序 = 配对序）。
  private _pickAuto(): void {
    if (this.selectedId !== null) {
      const cur: Link | undefined = this.links.get(this.selectedId);
      if (cur && cur.getStatus() === 'connected') {
        return;
      }
      this.selectedId = null;
    }
    let picked: Link | null = null;
    this.links.forEach((link: Link): void => {
      if (picked === null && link.getStatus() === 'connected') {
        picked = link;
      }
    });
    if (picked !== null) {
      const id: string = this._idOf(picked);
      if (id) {
        this.selectedId = id;
      }
    }
  }

  // 每条链路一个 Link 实例 + 注入持久化/事件闭包（原版 links._newLink 的对应物）。
  private _newLink(entry: TdPairing | null): Link {
    const link: Link = new Link();
    const store: TdLinkStore = new TdLinkStore();
    store.load = (): TdPairing | null => entry;
    store.save = (p: TdPairing): void => { this._save(link, p); };
    store.clear = (): void => { this._drop(link); };
    const ev: TdLinkEvents = new TdLinkEvents();
    ev.onState = (): void => { this._onLinkState(); };
    ev.onWelcome = (): void => {
      const id: string = this._idOf(link);
      hilog.info(DOMAIN, 'twindesk', `[manager] welcome: ${id}`);
      if (this.events.onWelcome) {
        this.events.onWelcome(id);
      }
    };
    ev.onClosed = (): void => {
      const id: string = this._idOf(link);
      hilog.info(DOMAIN, 'twindesk', `[manager] closed: ${id}`);
      if (this.events.onClosed) {
        this.events.onClosed(id);
      }
    };
    ev.onMessage = (msg: Record<string, Object>): void => {
      const id: string = this._idOf(link);
      if (this.events.onMessage) {
        this.events.onMessage(id, msg);
      }
    };
    // init 是 async（加载配对），此处 fire-and-forget：store.load 为同步闭包，
    // pairing 立即可用；后续 _savePairing 经注入闭包回管理器。
    // manager.init 先赋 this.ctx 再建链路，ctx 此处必非空；判空仅为类型收敛。
    const ctx: Context | null = this.ctx;
    if (ctx) {
      link.init(ctx, this.device, ev, this.resolveAddress, store);
    }
    return link;
  }

  // 配对成功/记录变化（Link._savePairing 经注入闭包调入；原版 links._save 的对应物）：
  // 更新 entries 列表并持久化；若调入者是进行中的 pairLink → 转正入 Map。
  private _save(link: Link, p: TdPairing): void {
    const id: string = p.macId;
    if (!id) {
      return;
    }
    this.entries = this.entries.filter((e: TdPairing): boolean => e.macId !== id);
    this.entries.push(p);
    this._write();
    if (this.pairLink === link) {
      this.pairLink = null;
      const old: Link | undefined = this.links.get(id);
      if (old && old !== link) {
        // 重配对同一主机（token 轮换）：弃旧实例（断开防重连），新实例接管。
        this.links.delete(id);
        old.disconnect();
      }
      this.links.set(id, link);
      hilog.info(DOMAIN, 'twindesk', `[manager] paired: ${id} (${p.macName})`);
    }
    this._notifyChange();
  }

  // 链路被忘记（Link._clearPairingStore 经注入闭包调入；原版 links._drop 的对应物）。
  private _drop(link: Link): void {
    const id: string = this._idOf(link);
    if (!id) {
      return;
    }
    this.links.delete(id);
    this.entries = this.entries.filter((e: TdPairing): boolean => e.macId !== id);
    this._write();
    if (this.selectedId === id) {
      this.selectedId = null; // 选中者被忘记 → _pickAuto 在下次状态变化时另选
    }
    hilog.info(DOMAIN, 'twindesk', `[manager] forgotten: ${id}`);
    this._notifyChange();
  }

  // pairings 列表持久化（= 原版 pairings.json 写入）。
  private _write(): void {
    if (!this.ctx) {
      return;
    }
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: STORE_NAME });
      const arr: string[] = [];
      for (const e of this.entries) {
        arr.push(JSON.stringify(this._recOf(e)));
      }
      store.putSync(KEY_PAIRINGS, '[' + arr.join(',') + ']');
      store.flush().catch(() => {});
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_write: ${(e as Error).message}`);
    }
  }

  // pairings 列表加载（= 原版 links._load：列表键优先，旧单键迁移）。
  private _load(): TdPairing[] {
    if (!this.ctx) {
      return [];
    }
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: STORE_NAME });
      let list: TdPairing[] = [];
      const rawList: string = store.getSync(KEY_PAIRINGS, '') as string;
      if (rawList) {
        const parsed: Object = JSON.parse(rawList) as Object;
        if (Array.isArray(parsed)) {
          const items: Object[] = parsed as Object[];
          for (const it of items) {
            if (it && typeof it === 'object') {
              const p: TdPairing | null = this._parsePairing(JSON.stringify(it));
              if (p) {
                list.push(p);
              }
            }
          }
        }
      }
      if (list.length === 0) {
        // 旧单键迁移（links.js:_load 的 OLD_FILE 语义）：一对一版数据升级为列表。
        const oldRaw: string = store.getSync(KEY_PAIRING, '') as string;
        const old: TdPairing | null = this._parsePairing(oldRaw);
        if (old) {
          list = [old];
          this._write();
          store.deleteSync(KEY_PAIRING);
          hilog.info(DOMAIN, 'twindesk', '[manager] migrated legacy single pairing → pairings list');
        }
      }
      return list.slice(0, TD_MAX_DEVICES);
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_load: ${(e as Error).message}`);
      return [];
    }
  }

  // 形状校验 + 解析（= 原版 links.js:23 valid：macId/token/fp/address 齐 + port 整数）。
  private _parsePairing(raw: string): TdPairing | null {
    if (!raw) {
      return null;
    }
    try {
      const m: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const p: TdPairing = new TdPairing();
      p.macId = String(m['macId'] || '');
      p.macName = String(m['macName'] || '');
      p.address = String(m['address'] || '');
      const port: number = Number(m['port']);
      p.port = Number.isInteger(port) && port > 0 ? port : TD_PORT;
      p.fp = String(m['fp'] || '');
      p.token = String(m['token'] || '');
      p.os = String(m['os'] || TD_OS_WIN);
      p.route = String(m['route'] || '');
      if (p.macId && p.token && p.fp && p.address && p.port >= 1) {
        return p;
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_parsePairing: ${(e as Error).message}`);
    }
    return null;
  }

  // TdPairing → 持久化记录（与 Link._savePairing 的 rec 字段一致）。
  private _recOf(p: TdPairing): Record<string, Object> {
    const rec: Record<string, Object> = {
      'macId': p.macId, 'macName': p.macName, 'address': p.address, 'port': p.port,
      'fp': p.fp, 'token': p.token, 'os': p.os,
    };
    if (p.route) {
      rec['route'] = p.route;
    }
    return rec;
  }
}