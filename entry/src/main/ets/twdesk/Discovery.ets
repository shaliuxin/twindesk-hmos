// TwinDesk 协议栈 —— UDP 发现层。
// 移植自原版 windows/discovery.js（Discovery v2：一个 UDP socket 发信标、应答探测、收邀请、
// 维护附近设备列表）。出处（MLA）：InukaAsith. "windows/discovery.js". TwinDesk 源码仓库,
// github.com/InukaAsith/TwinDesk.
//
// 线上格式与原版逐字一致：信标 {t:'beacon', v, id, name, port, fp, os, role}，
// 探测 {t:'probe', v, id}（应答以单播信标回发），邀请 {t:'invite', v, id, name, os, port, fp}。
//
// 平台偏差（如实记录，均因鸿蒙 API 所限）：
// 1. 广播目标只用 255.255.255.255（受限广播， stays 在本子网内，正是发现的范围）。
//    原版还发各网卡子网广播与默认网关——鸿蒙 @ohos.net.connection 的 NetCapabilities
//    不提供本机 IP/网关字段，拿不到，故省略。单播探测/应答不受影响。
// 2. 路由择优（orderRoutes 按网卡类型排序）简化为「最近收到的地址优先」——无网卡信息可排。
// 3. 蓝牙发现（blepipe.js）、rc 回收信标（reclaim）不在主控链路范围，未移植。

import { socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import {
  TD_PROTOCOL_VERSION, TD_DISCOVERY_PORT, TD_PORT, TD_BEACON_MS, TD_PROBE_MS,
  TD_PROBE_REPLY_MS, TD_DEVICE_STALE_MS, TD_OS_WIN, MsgType, tdNormFingerprint,
} from './Protocol';

const DOMAIN: number = 0xFF00;
const RETRY_BIND_MS: number = 5000;
const BCAST_ADDR: string = '255.255.255.255'; // 受限广播，stay 在本子网（原版发现广播目标之一）

// 发现的附近设备（原版 found Map 的条目）。
export class TdFound {
  id: string = '';
  name: string = '';
  os: string = '';
  address: string = '';
  port: number = TD_PORT;
  fp: string = '';
  lastSeen: number = 0;
  invited: boolean = false;
}

// 发现层事件（对应原版 EventEmitter 的 'change' / 'invite'）。
export class TdDiscoveryEvents {
  onChange: (() => void) | null = null;
  onInvite: ((d: TdFound) => void) | null = null;
  // 发现层自身状态（绑定成功/失败）变化时回调——对应原版 state.discovery.{on,error}。
  onStatus: ((on: boolean, error: string) => void) | null = null;
}

export class Discovery {
  private selfId: string = '';
  private selfName: string = '';
  private sock: socket.UDPSocket | null = null;
  private found: Map<string, TdFound> = new Map<string, TdFound>();
  private onFlag: boolean = false;
  private errMsg: string = '';
  private timerId: number = -1;
  private tickN: number = 0;
  private wantProbes: boolean = true;
  private bindTimerId: number = -1;
  private events: TdDiscoveryEvents = new TdDiscoveryEvents();
  private decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
  private waiters: Map<string, (d: TdFound | null) => void> = new Map<string, (d: TdFound | null) => void>();
  private sendErrKeys: Set<string> = new Set<string>();
  private stopped: boolean = false;
  // 鸿蒙广播被拒后改单播（见 _send 内注释）；false = 照原版走 255.255.255.255。
  private bcastBlocked: boolean = false;

  // 启动：绑定 47801，起一个 2s 定时器（信标 + 清理 + 每 10s 探测），与原版 start() 同构。
  start(selfId: string, selfName: string, events: TdDiscoveryEvents): void {
    this.stopped = false;
    this.selfId = selfId;
    this.selfName = selfName;
    this.events = events;
    this._bind();
    const every: number = Math.max(1, Math.round(TD_PROBE_MS / TD_BEACON_MS));
    this.timerId = setInterval(() => {
      this._beacon();
      this._prune();
      this.tickN++;
      if (this.tickN % every === 0 && this.wantProbes) {
        this.probe('');
      }
    }, TD_BEACON_MS);
  }

  stop(): void {
    this.stopped = true;
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
    if (this.bindTimerId >= 0) {
      clearTimeout(this.bindTimerId);
      this.bindTimerId = -1;
    }
    if (this.sock) {
      try {
        this.sock.close();
      } catch (e) {
        // 已关闭，忽略（同原版）
      }
      this.sock = null;
    }
  }

  // 附近设备列表（排序同原版：invited 优先，再按名字）。
  list(): TdFound[] {
    const out: TdFound[] = [];
    this.found.forEach((d) => out.push(d));
    out.sort((a, b) => {
      const ia: number = a.invited ? 1 : 0;
      const ib: number = b.invited ? 1 : 0;
      if (ib !== ia) {
        return ib - ia;
      }
      return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0);
    });
    return out;
  }

  get(id: string): TdFound | null {
    const d: TdFound | undefined = this.found.get(id);
    return d ? d : null;
  }

  // 连接中关掉主动探测（同原版 wantProbes）。
  setWantProbes(on: boolean): void {
    this.wantProbes = on;
  }

  // 刷新：忘掉非邀请设备，重发信标与探测（原版 refresh()）。
  refresh(): void {
    let changed: boolean = false;
    const ids: string[] = [];
    this.found.forEach((d, id) => ids.push(id));
    for (const id of ids) {
      const d: TdFound | undefined = this.found.get(id);
      if (d && !d.invited) {
        this.found.delete(id);
        changed = true;
      }
    }
    if (changed) {
      this._emitChange();
    }
    this._beacon();
    this.probe('');
    setTimeout(() => this.probe(''), 500); // UDP 可能丢一个（同原版）
  }

  // 广播探测（所有人以信标应答），或单播到某个地址（原版 probe(address)）。
  probe(address: string): void {
    const msg: Record<string, Object> = {
      't': MsgType.PROBE,
      'v': TD_PROTOCOL_VERSION,
      'id': this.selfId,
    };
    const text: string = JSON.stringify(msg);
    if (address) {
      this._send(text, address, TD_DISCOVERY_PORT);
      return;
    }
    if (!this.bcastBlocked) {
      this._send(text, BCAST_ADDR, TD_DISCOVERY_PORT);
      return;
    }
    // 广播被平台拒：探测改单播到每个已知设备（应答仍以单播信标回发，闭环不依赖广播）。
    this.found.forEach((d) => {
      if (d.address) {
        this._send(text, d.address, TD_DISCOVERY_PORT);
      }
    });
  }

  // 问一个地址上有没有人：单播探测，PROBE_REPLY_MS 内应答则返回设备，否则 null（原版 ask()）。
  // connectAddress 用它先学到主机的信标（含 fp，SAS 配对码要用）。
  ask(address: string): Promise<TdFound | null> {
    if (!Discovery.isIPv4(address)) {
      return Promise.resolve(null);
    }
    return new Promise<TdFound | null>((resolve) => {
      let done: boolean = false;
      const finish = (d: TdFound | null): void => {
        if (done) {
          return;
        }
        done = true;
        clearTimeout(timerId);
        this.waiters.delete(address);
        resolve(d);
      };
      const timerId: number = setTimeout(() => finish(null), TD_PROBE_REPLY_MS);
      this.waiters.set(address, finish);
      this.probe(address);
      setTimeout(() => {
        if (this.waiters.has(address)) {
          this.probe(address);
        }
      }, 500); // UDP 可能丢一个（同原版）
    });
  }

  // 用户处理完邀请（配对或取消）：恢复普通条目（原版 clearInvite）。
  clearInvite(id: string): void {
    const d: TdFound | undefined = this.found.get(id);
    if (d && d.invited) {
      d.invited = false;
      this._emitChange();
    }
  }

  // ---- 内部 ----

  private _bind(): void {
    if (this.stopped) {
      return;
    }
    const sock: socket.UDPSocket = socket.constructUDPSocketInstance();
    sock.on('message', (info: socket.SocketMessageInfo) => {
      this._onMessage(info);
    });
    sock.on('error', (err: Error) => {
      hilog.warn(DOMAIN, 'twindesk', `[discovery] ${err.message}`);
      if (sock !== this.sock) {
        return;
      }
      this.sock = null;
      try {
        sock.close();
      } catch (e) {
        // 已关闭
      }
      this._setStatus(false, "Can't listen (" + err.message + ')');
      this.bindTimerId = setTimeout(() => this._bind(), RETRY_BIND_MS);
    });
    this.sock = sock;
    sock.bind({ address: '0.0.0.0', port: TD_DISCOVERY_PORT }, (err: Error) => {
      if (err) {
        hilog.warn(DOMAIN, 'twindesk', `[discovery] bind: ${err.message}`);
        this._setStatus(false, 'Port ' + TD_DISCOVERY_PORT + ' is in use (' + err.message + ')');
        this.bindTimerId = setTimeout(() => this._bind(), RETRY_BIND_MS);
        return;
      }
      this._setStatus(true, '');
      this._beacon();
      this.probe('');
      hilog.info(DOMAIN, 'twindesk', `[discovery] bound 0.0.0.0:${TD_DISCOVERY_PORT}, beaconing`);
    });
  }

  private _setStatus(on: boolean, error: string): void {
    if (this.onFlag === on && this.errMsg === error) {
      return;
    }
    this.onFlag = on;
    this.errMsg = error;
    if (this.events.onStatus) {
      this.events.onStatus(on, error);
    }
    this._emitChange();
  }

  // 信标消息（原版 _beaconMsg）。role 照桌面版发 'host'（当前协议版本不消费该字段，
  // 与原版线上行为逐字一致）；fp 为空——本移植不做主机角色，无自签证书。
  private _beaconMsg(): Record<string, Object> {
    return {
      't': MsgType.BEACON,
      'v': TD_PROTOCOL_VERSION,
      'id': this.selfId,
      'name': this.selfName,
      'port': TD_PORT,
      'fp': '',
      'os': TD_OS_WIN,
      'role': 'host',
    };
  }

  private _beacon(): void {
    const text: string = JSON.stringify(this._beaconMsg());
    if (!this.bcastBlocked) {
      this._send(text, BCAST_ADDR, TD_DISCOVERY_PORT);
      return;
    }
    // 广播被平台拒（见 _send）：改单播到每个已知设备，效果等价——它们都在监听 47801。
    this.found.forEach((d) => {
      if (d.address) {
        this._send(text, d.address, TD_DISCOVERY_PORT);
      }
    });
  }

  private _send(text: string, address: string, port: number): void {
    if (!this.sock) {
      return;
    }
    this.sock.send({ data: text, address: { address: address, port: port } }, (err: Error) => {
      if (!err) {
        return;
      }
      // 平台偏差（真机实证，2026-12-06）：鸿蒙拒绝对 255.255.255.255 的 UDP 广播发送
      // （code=2301013 Permission denied），单播正常。首次撞上即标记，之后信标/探测改单播到已知设备。
      const be: BusinessError = err as BusinessError;
      if (address === BCAST_ADDR && be.code === 2301013 && !this.bcastBlocked) {
        this.bcastBlocked = true;
        hilog.info(DOMAIN, 'twindesk', `[discovery] broadcast blocked (${be.message}); falling back to unicast beacons`);
      }
      const key: string = address + ':' + err.message;
      if (this.sendErrKeys.has(key)) {
        return;
      }
      this.sendErrKeys.add(key);
      hilog.warn(DOMAIN, 'twindesk', `[discovery] send to ${address} failed: ${err.message}`);
    });
  }

  private _onMessage(info: socket.SocketMessageInfo): void {
    let text: string = '';
    try {
      // SDK 的 decodeToString 只收 Uint8Array（本 SDK 版本签名），ArrayBuffer 需先包一层视图。
      text = this.decoder.decodeToString(new Uint8Array(info.message));
    } catch (e) {
      return;
    }
    let m: Record<string, Object> | null = null;
    try {
      m = JSON.parse(text) as Record<string, Object>;
    } catch (e) {
      return; // 非 JSON，忽略（同原版）
    }
    if (!m) {
      return;
    }
    const v: number = Number(m['v']);
    const idVal: Object | undefined = m['id'];
    const t: string = String(m['t'] || '');
    if (v !== TD_PROTOCOL_VERSION || typeof idVal !== 'string' || (idVal as string) === this.selfId) {
      return; // 版本不符 / 无 id / 是自己（同原版）
    }
    const id: string = idVal as string;
    const remoteAddr: string = info.remoteInfo.address;
    const remotePort: number = info.remoteInfo.port;
    if (t === MsgType.PROBE) {
      // 应答探测：以单播信标回发（同原版）
      this._send(JSON.stringify(this._beaconMsg()), remoteAddr, remotePort > 0 ? remotePort : TD_DISCOVERY_PORT);
      return;
    }
    if (t !== MsgType.BEACON && t !== MsgType.INVITE) {
      return;
    }
    const portVal: Object | undefined = m['port'];
    let port: number = TD_PORT;
    if (typeof portVal === 'number' && (portVal as number) > 0 && (portVal as number) < 65536) {
      port = portVal as number;
    }
    const osVal: string = String(m['os'] || '');
    const os: string = (osVal === 'mac' || osVal === 'win' || osVal === 'linux' || osVal === 'android' || osVal === 'ios')
      ? osVal : 'mac'; // 老信标无 os 视为 Mac（同原版）
    const old: TdFound | undefined = this.found.get(id);
    const now: number = Date.now();
    const d: TdFound = old ? old : new TdFound();
    const nameVal: Object | undefined = m['name'];
    d.id = id;
    d.name = (typeof nameVal === 'string' && (nameVal as string)) ? (nameVal as string).slice(0, 100) : 'PC';
    d.os = os;
    d.address = remoteAddr; // 简化：最近收到的地址优先（原版按网卡类型择优）
    d.port = port;
    d.fp = tdNormFingerprint(String(m['fp'] || ''));
    d.lastSeen = now;
    d.invited = (old ? old.invited : false) || t === MsgType.INVITE;
    this.found.set(id, d);
    // 单播探测的等待者（原版 waiters）
    const w: ((d: TdFound | null) => void) | undefined = this.waiters.get(remoteAddr);
    if (w) {
      w(this.get(id));
    }
    if (t === MsgType.INVITE && this.events.onInvite) {
      this.events.onInvite(d);
    }
    if (!old || d.name !== (old ? old.name : '') || d.address !== (old ? old.address : '')
      || d.os !== (old ? old.os : '') || d.invited !== (old ? old.invited : false)) {
      this._emitChange();
    }
  }

  private _prune(): void {
    const now: number = Date.now();
    let changed: boolean = false;
    const ids: string[] = [];
    this.found.forEach((d, id) => ids.push(id));
    for (const id of ids) {
      const d: TdFound | undefined = this.found.get(id);
      if (!d) {
        continue;
      }
      if (now - d.lastSeen > TD_DEVICE_STALE_MS) {
        this.found.delete(id);
        changed = true;
      }
    }
    if (changed) {
      this._emitChange();
    }
  }

  private _emitChange(): void {
    if (this.events.onChange) {
      this.events.onChange();
    }
  }

  static isIPv4(s: string): boolean {
    if (!/^(\d{1,3})(\.\d{1,3}){3}$/.test(s)) {
      return false;
    }
    return s.split('.').every((o) => Number(o) < 256);
  }
}