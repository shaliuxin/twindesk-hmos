// TwinDesk 协议栈 —— 收屏观看信令路由（任务 #14，观看侧）。
// 移植自原版 windows/screen.js 的中继职责，但信令族按 GT37（Windows 分享侧）实际发出的 rtc2.* 对接。
// 出处（MLA）：InukaAsith. "windows/screen.js / windows/pcscreen.js / windows/sender-renderer.js".
// TwinDesk 源码仓库, github.com/InukaAsith/TwinDesk.
//
// 角色与信令族（关键事实，决定本文件正确性）：
//   · GT37（Windows 分享侧）跑 windows/pcscreen.js + sender.js，发出 rtc2.offer / rtc2.ice / rtc2.stop，
//     收 rtc2.answer / rtc2.ice（sender.js:44,140；sender-renderer.js:135,182）。
//   · 原版 windows/screen.js（Monitor 2 观看渲染层）监听 rtc.*/stream.info，但那是 Mac 角色路径
//     （screen.js 头注释 "answers the Mac's WebRTC offer"）。protocol.js 的 ROLE_SWAP（500-503 行）
//     只在 Mac↔PC 角色互换时做 rtc.offer↔rtc2.offer 转换；同是 Windows 角色时不转换。
//   · 手机（ArkWeb）扮演 Windows 观看侧看 GT37，故信令族用 rtc2.*，而非照搬 screen.js 的 rtc.*。
//
// 本文件职责（对应 screen.js 的主进程中继，渲染层播放移到了 screen-viewer.js）：
//   · 收对端 screen.state / stream.info / rtc2.offer / rtc2.ice / rtc2.stop → 经 pushRtc 转发 web；
//   · 发 screen.policy {accept}（watching 变化时，screen.js:168-182）；
//   · 发 screen.ctl {share, mode}（screen.js:144-153）；
//   · 收 web 渲染层的 rtc2.answer / rtc2.ice 应答 → 发回对端。
//
// 平台偏差（如实记录）：
// 1. 播放与 RTCPeerConnection 在 ArkWeb 内核（screen-viewer.js），不在本文件——ArkTS 只路由信令。
// 2. 原版 watching = Monitor 窗口可见/最小化（screen.js:161-165）；此处映射为「收屏覆盖层是否显示」
//    （web 渲染层经 tdOpenMonitor / tdScreenRtc 告知）。
// 3. 原版 screen.policy 带显示器尺寸 {width, height}（screen.js:180，Extend 同尺寸用）；鸿蒙无
//    显示器尺寸 API，如实只发 {accept}，GT37 侧对缺尺寸字段容忍（pcscreen.js:57-58 width===undefined 沿用旧值）。
// 4. 未移植：KVM 输入（in.*）、文件拖放（drop）、App 窗口流（rtc2 win:'send'）、Multi-device（ch/multi）。

import { hilog } from '@kit.PerformanceAnalysisKit';
import { MsgType } from './Protocol';

const DOMAIN: number = 0xFF00;

// 对端 screen.state（pcscreen.js:312 {on, mode, remote, input, modes, touch}）。
export class TdScreenRemote {
  on: boolean = false;
  mode: string = '';
  remote: boolean = false;   // 对端是否允许我方 screen.ctl 启停/切换
  input: boolean = false;
  modes: string[] = [];
}

// 本端流状态（screen.js:26 this.state；buildState 的 stream 节读它）。
export class TdScreenState {
  state: string = 'off';     // 'off' | 'on'
  name: string = '';
  width: number = 0;
  height: number = 0;
  audio: boolean = false;
}

export class TdScreenSync {
  private sendFn: ((msg: Record<string, Object>) => boolean) | null = null;
  private connectedFn: (() => boolean) | null = null;
  private changedFn: (() => void) | null = null;
  // 转发给 web 渲染层（Index.ets 注入，runJavaScript → __tdPushScreen）。
  private pushRtc: ((msgJson: string) => void) | null = null;

  private remote: TdScreenRemote | null = null;   // 对端 screen.state；null = 未告知（旧版应用）
  private state: TdScreenState = new TdScreenState();
  private watching: boolean = false;               // 收屏覆盖层是否显示（偏差 2）
  private sentAccept: boolean | null = null;       // 上次发出的 screen.policy accept
  private startedByUs: boolean = false;             // 是我方开启的对端分享（关闭时应停掉）
  private wantStart: boolean = false;               // 打开收屏时对端 state 未到，稍后再启

  // sendFn 经 Link 已认证路径发送；connectedFn 报会话状态；changedFn 触发状态重推；
  // pushRtc 把信令消息序列化后推给 web 渲染层。
  init(sendFn: (msg: Record<string, Object>) => boolean,
    connectedFn: () => boolean,
    changedFn: () => void,
    pushRtc: (msgJson: string) => void): void {
    this.sendFn = sendFn;
    this.connectedFn = connectedFn;
    this.changedFn = changedFn;
    this.pushRtc = pushRtc;
  }

  stop(): void {
    this.sendFn = null;
    this.connectedFn = null;
    this.changedFn = null;
    this.pushRtc = null;
  }

  // ---- 会话事件（对应 screen.js:47-65 的 link.on('welcome'/'closed')）----

  onWelcome(): void {
    this.sentAccept = null;
    this.remote = null;
    this.startedByUs = false;
    this.wantStart = this.watching; // 重连时若仍在观看，稍后重新启分享
    this._pushRemote();
    this.policy();
  }

  onClosed(): void {
    this.wantStart = false;
    this.sentAccept = null;
    this.remote = null;
    this.startedByUs = false;
    this._pushRemote();
    this._stop();
  }

  // ---- 打开/关闭收屏（对应 screen.js:122-141 的 open/close）----

  // api.openMonitor()：打开收屏。若对端允许且未在分享，则发 screen.ctl {share:true} 启动它。
  open(): void {
    this.watching = true;
    const r: TdScreenRemote | null = this.remote;
    if (!this._connected()) {
      return;
    }
    if (r && !r.on && r.remote) {
      this.control(true, '');
    } else if (!r) {
      this.wantStart = true; // 对端 state 未到（或旧版应用），等它到了再启
    }
    this.policy();
    this._changed();
  }

  // 关闭收屏（覆盖层隐藏）：若是我方启动的分享，则停掉它（screen.js:403-412 close 分支）。
  close(): void {
    if (!this.watching) {
      return;
    }
    this.watching = false;
    this.wantStart = false;
    if (this.startedByUs) {
      this.control(false, '');
    }
    this.policy();
    this._changed();
  }

  // 收屏覆盖层显示状态（web 渲染层告知，偏差 2）。
  setWatching(on: boolean): void {
    if (on === this.watching) {
      return;
    }
    if (on) {
      this.open();
    } else {
      this.close();
    }
  }

  // ---- screen.ctl（对应 screen.js:144-153 的 control）----

  // share=true 启动对端分享，share=false 停止；mode='extend'|'mirror' 切换模式。
  control(share: boolean, mode: string): void {
    if (!this._connected()) {
      return;
    }
    const m: Record<string, Object> = { 't': MsgType.SCREEN_CTL };
    m['share'] = share;
    if (mode === 'extend' || mode === 'mirror') {
      m['mode'] = mode;
    }
    if (share && !(this.remote && this.remote.on)) {
      this.startedByUs = true;
    }
    if (!share) {
      this.startedByUs = false;
    }
    this._send(m);
    hilog.info(DOMAIN, 'twindesk', `[screen] screen.ctl sent: share=${share} mode=${mode || '-'}`);
  }

  // ---- screen.policy（对应 screen.js:168-182 的 policy）----

  // watching 变化时发 {accept}。偏差 3：不带显示器尺寸（鸿蒙无此 API）。
  policy(): void {
    if (!this._connected()) {
      return;
    }
    const accept: boolean = this.watching;
    this._startIfWatching();
    if (accept === this.sentAccept) {
      return;
    }
    this.sentAccept = accept;
    const m: Record<string, Object> = { 't': MsgType.SCREEN_POLICY, 'accept': accept };
    this._send(m);
    hilog.info(DOMAIN, 'twindesk', `[screen] screen.policy sent: accept=${accept}`);
    this._changed();
  }

  private _startIfWatching(): void {
    if (!this.wantStart || !this.remote || !this.watching) {
      return;
    }
    this.wantStart = false;
    if (this.remote.remote && !this.remote.on) {
      this.control(true, '');
    }
  }

  // ---- 收对端消息（TwinDeskCore.onMessage 分发到这里）----

  // 对端 screen.state（pcscreen.js:310-318）。
  onState(msg: Record<string, Object>): void {
    const was: TdScreenRemote | null = this.remote; // 先留旧值，供「刚开启分享」判断（screen.js:225,238）
    const r: TdScreenRemote = new TdScreenRemote();
    r.on = msg['on'] === true;
    r.mode = String(msg['mode'] || '');
    r.remote = msg['remote'] !== false;
    r.input = msg['input'] === true;
    const modes: Object | undefined = msg['modes'];
    if (Array.isArray(modes)) {
      for (const m of modes as Object[]) {
        if (typeof m === 'string') {
          r.modes.push(m as string);
        }
      }
    }
    this.remote = r;
    if (!r.on) {
      this.startedByUs = false;
    }
    this._startIfWatching();
    this._pushRemote();
    this._changed();
    // 对端刚开启分享且我方未在看：自动打开收屏（screen.js:233-238）。
    if (r.on && was && !was.on && !this.watching) {
      this.open();
    }
    hilog.info(DOMAIN, 'twindesk', `[screen] rx screen.state: on=${r.on} mode=${r.mode} remote=${r.remote}`);
  }

  // 对端 stream.info / rtc2.offer / rtc2.ice / rtc2.stop → 转发 web 渲染层。
  onStream(msg: Record<string, Object>): void {
    const t: string = String(msg['t'] || '');
    if (t === MsgType.STREAM_INFO) {
      this.state.state = 'on';
      this.state.name = typeof msg['name'] === 'string' ? (msg['name'] as string) : 'Shared screen';
      this.state.width = Number(msg['width']) || 0;
      this.state.height = Number(msg['height']) || 0;
      this.state.audio = msg['audio'] === true;
      hilog.info(DOMAIN, 'twindesk', `[screen] rx stream.info: name=${this.state.name} ${this.state.width}x${this.state.height} audio=${this.state.audio}`);
    } else if (t === MsgType.STREAM_STOP) {
      this._stop();
      hilog.info(DOMAIN, 'twindesk', '[screen] rx stream.stop');
    }
    this._relay(msg);
    this._changed();
  }

  // WebRTC 信令（rtc2.offer / rtc2.ice）→ 转发 web 渲染层。
  onRtc(msg: Record<string, Object>): void {
    this._relay(msg);
  }

  private _stop(): void {
    if (this.state.state === 'off') {
      return;
    }
    this.state.state = 'off';
    this.state.name = '';
    this.state.width = 0;
    this.state.height = 0;
    this.state.audio = false;
  }

  // ---- web 渲染层应答（screen-viewer.js 经 tdScreenRtc 发来）----

  // web 渲染层的应答消息：rtc2.answer / rtc2.ice → 发回对端；monitor-ctl / 其它 → 本地处理。
  // json 是 screen-viewer.js sendRtc 序列化的字符串。
  onViewerRtc(json: string): void {
    let msg: Record<string, Object> | null = null;
    try {
      msg = JSON.parse(json) as Record<string, Object>;
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `onViewerRtc parse: ${(e as Error).message}`);
      return;
    }
    if (!msg) {
      return;
    }
    const t: string = String(msg['t'] || '');
    if (t === MsgType.RTC_ANSWER || t === MsgType.RTC2_ANSWER) {
      // 应答：原样保留渲染层选定的族（同族回送）。GT37 host 的 swapIn 会把线上 rtc.answer 转回
      // 内部 rtc2.answer 给 sender.js（sender.js:33）；若对端是 Mac host 则 rtc2.answer 直达。
      const m: Record<string, Object> = { 't': t, 'session': msg['session'], 'sdp': msg['sdp'] };
      this._send(m);
      hilog.info(DOMAIN, 'twindesk', `[screen] answer sent t=${t} (session=${String(msg['session'])})`);
    } else if (t === MsgType.RTC_ICE || t === MsgType.RTC2_ICE) {
      const m: Record<string, Object> = { 't': t, 'session': msg['session'], 'candidate': msg['candidate'] };
      this._send(m);
    } else if (t === MsgType.SCREEN_CTL) {
      // 工具条动作：{share, mode}。
      const share: Object | undefined = msg['share'];
      const mode: Object | undefined = msg['mode'];
      if (typeof share === 'boolean') {
        this.control(share as boolean, typeof mode === 'string' ? (mode as string) : '');
      } else if (typeof mode === 'string') {
        this.control(true, mode as string);
      }
    }
  }

  // ---- 状态快照（buildState 的 stream 节，字段名与渲染层读取处对应）----

  // 原版 main.js:1469：stream: { ...screen.state, remote: screen.remote, watching: screen.sentAccept === true }。
  view(): Record<string, Object | null> {
    const out: Record<string, Object | null> = {
      'state': this.state.state,
      'name': this.state.name,
      'width': this.state.width,
      'height': this.state.height,
      'audio': this.state.audio,
      'watching': this.sentAccept === true,
    };
    if (this.remote) {
      const r: Record<string, Object> = {
        'on': this.remote.on,
        'mode': this.remote.mode,
        'remote': this.remote.remote,
        'modes': this.remote.modes,
      };
      out['remote'] = r;
    } else {
      out['remote'] = null;
    }
    return out;
  }

  private _connected(): boolean {
    return this.connectedFn ? this.connectedFn() : false;
  }

  private _pushRemote(): void {
    // 对端 screen.state 推给 web 渲染层（monitor.js:39-43 的 api.onRemote）。
    if (this.pushRtc && this.remote) {
      const r: Record<string, Object> = {
        'on': this.remote.on,
        'mode': this.remote.mode,
        'remote': this.remote.remote,
        'modes': this.remote.modes,
      };
      const m: Record<string, Object> = { 't': MsgType.SCREEN_STATE };
      for (const k of Object.keys(r)) {
        m[k] = r[k];
      }
      try {
        this.pushRtc(JSON.stringify(m));
      } catch (e) {
        hilog.warn(DOMAIN, 'twindesk', `_pushRemote: ${(e as Error).message}`);
      }
    }
  }

  private _relay(msg: Record<string, Object>): void {
    if (!this.pushRtc) {
      return;
    }
    try {
      this.pushRtc(JSON.stringify(msg));
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_relay: ${(e as Error).message}`);
    }
  }

  private _send(msg: Record<string, Object>): void {
    if (this.sendFn) {
      this.sendFn(msg);
    }
  }

  private _changed(): void {
    if (this.changedFn) {
      this.changedFn();
    }
  }
}