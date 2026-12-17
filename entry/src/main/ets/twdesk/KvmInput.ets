// TwinDesk — M3 KVM 被驱动状态机（#48）。
//
// 角色：本机是「被驱动侧」（driven）。桌面版 TwinDesk 的鼠标移出自己屏幕边缘、经共享布局
// 找到本机后，经 ws 发来 kvm.take；本机回 kvm.accept 进入 driven 态，随后桌面把鼠标/键盘/
// 滚轮事件以 k.mm / k.md / k.mu / k.wh / k.kd / k.ku 族发来，本机用 OH_Input 注入应用。
//
// 消息语义权威出处（均已逐行核验）：
//   协议常量：twindesk-src/shared/protocol.js:113-143（kvm.* 与 k.* 类型字符串）、
//     :468（REFUSE {NOT_ALLOWED:'not_allowed', BUSY:'busy'}）、
//     :471（BUTTON {LEFT:0, RIGHT:1, MIDDLE:2, BACK:3, FORWARD:4}）、
//     :478-479（opposite）、:71（SIDES）。
//   被驱动状态机：twindesk-src/windows/mesh/kvm.js
//     _onTake :917-969（driving→refuse busy；driven 且他链路→refuse busy；
//       driven 同伙伴且 route<=peerRoute→忽略；否则 accept + keyboardOnly=mouse===false）；
//     kvm.release 处理 :104-106（driven 且 from===partner 且 route>=peerRoute → 全释放回 home）；
//     _inject :1025-1057（仅 driven 且 from===partner；K_MOVE 乘 speed；K_KEY_* 读 code 字符串）；
//     _linkLost :1180-1189 / _onPeerDown :319-325（伙伴链路断开 → 全释放回 home）；
//     kvm.link :338+ / kvm.lock :136-138 / kvm.layout :295-304（mesh 设备不改布局，仅旧式应用）/
//     kvm.displays / kvm.caps / kvm.identify：本机仅记录状态（无对应本地行为）。
//   指针落位公式：twindesk-src/windows/mesh/phone-bridge.js:754-758（_take）：
//     off = clamp(m.offset||0.5, 0, 1)；side 'left'→x=0、'right'→x=w-1、'top'→y=0、
//     'bottom'→y=h-1，另一轴 = off*(边长-1)；side 缺失/非法 → 屏幕中心（kvm.js:966 center:true）。
//   移动缩放：phone-bridge.js:798（路径 A 公式 scale = max(1, min(3.5, dpi/160))×speed）。
//
// 双路径事实（决定本类必须处理网络 k.* 族）：
//   桌面 Kvm._drive（kvm.js:878-883）：伙伴是手机且 PhoneBridge.drives() 为真 → 本地转译
//   （路径 A，phone.in）；否则经 ws 发出（路径 B，kvm.*/k.*）。桌面 server.current 优先非手机
//   客户端（windows/mesh/server.js:89-102），用户环境有 win/mac 客户端在线 → 路径 B 为稳定路径。
//
// 偏差（如实记录）：
//   1) 同意/授权门控（桌面侧 _beDrivenFor = consent 'cursor' 'in'，kvm.js:252-254）在桌面发出
//      kvm.take 之前已完成；本机对已配对链路一律接受（与 PHONE_IN 同口径：注入是本机行为）。
//   2) via 中继（桌面请本机替它驱动另一台手机，kvm.js:944-949）：本机无 adb，如实 refuse not_allowed。
//   3) k.mm 的 dx/dy 坐标空间（桌面侧单位 vs 本机 display vp）未真机核验：缩放常数
//      KVM_MOVE_SCALE_DPI_BASE 沿用路径 A 公式（dpi/160 夹取），#49 真机若手感比例不对再调。
//   4) 指针位置由本机跟踪（OH_Input 无查询当前指针位置的 API）：take 落位 + k.mm 累积 +
//      夹取。用户在本机物理动过指针会与跟踪值漂移（与上游 PhoneBridge.kvm 跟踪同构）。
//   5) 键码映射见 KeyCodes.ets（DOM code / Android keycode → OHOS）。
import { hilog } from '@kit.PerformanceAnalysisKit';
import display from '@ohos.display';
import { MsgType, TD_REFUSE_BUSY, TD_REFUSE_NOT_ALLOWED } from './Protocol';
import { TdKeyCodes } from './KeyCodes';
import {
  tdInputIs2in1, tdInputRequestAuth,
  tdInputMouseMove, tdInputMouseButton, tdInputWheel, tdInputKey,
} from 'libtdinput.so';

const DOMAIN: number = 0xFF00;
const TAG: string = 'twindesk';

// 路径 A 同款缩放（phone-bridge.js:798）：scale = max(1, min(3.5, dpi/160))。
// dpi = 本机 phone.info.display.dpi（densityDPI，PhoneShare.sendInfo 上报值）。
const KVM_MOVE_SCALE_DPI_BASE: number = 160;
const KVM_MOVE_SCALE_MIN: number = 1;
const KVM_MOVE_SCALE_MAX: number = 3.5;

export type TdKvmSendFn = (msg: Record<string, Object>) => boolean;

export class KvmInput {
  // ---- 状态（kvm.js 的 mode/partner/peerRoute/keyboardOnly 对应物）----
  private mode: string = 'home';        // 'home' | 'driven'
  private partnerId: string = '';       // 驱动方链路 id（LinkManager 的 macId）
  private peerRoute: number = 0;        // 驱动方 kvm.take 的 route 序号
  private keyboardOnly: boolean = false; // mouse===false：只收键盘，不落位/不收鼠标
  private linked: boolean = true;       // kvm.link {on}（仅记录）
  private locked: boolean = false;      // kvm.lock {on}（仅记录）
  // ---- 指针跟踪（display vp 空间；OH_Input 单位待 #49 核验，与 phone.in 路径同空间）----
  private px: number = 0;
  private py: number = 0;
  private screenW: number = 0;
  private screenH: number = 0;
  private dpi: number = 0;
  // ---- 授权（与 RemoteInput 同模式：首事件触发系统弹窗，5s 节流）----
  private is2in1: boolean | null = null;
  private lastAuthReqMs: number = 0;
  // ---- 统计（hilog 节流）----
  private nTake: number = 0;
  private nMove: number = 0;
  private nButton: number = 0;
  private nWheel: number = 0;
  private nKey: number = 0;
  private nErr: number = 0;
  private lastLogMs: number = 0;
  private heldButton: number = -1;      // 当前按住的鼠标键（td_input 按钮号；-1 = 无）

  // 分发（TwinDeskCore.mEvents.onMessage 门控前特判调入）。
  // t = 消息类型；from = 来源链路 id；send = 回发函数（必须回在原链路上）。
  handle(t: string, msg: Record<string, Object>, from: string, send: TdKvmSendFn | null): void {
    if (t === MsgType.KVM_TAKE) {
      this._onTake(msg, from, send);
    } else if (t === MsgType.KVM_RELEASE) {
      this._onRelease(msg, from);
    } else if (t === MsgType.KVM_HOME) {
      // kvm.home 是 driven→owner 方向（protocol.js:118-121）；本机是被驱动侧，正常收不到。
      // 上游对 driven 侧收到 kvm.home 亦无处理分支（kvm.js:107-128 只判 driving）。如实记日志。
      hilog.info(DOMAIN, TAG, `[kvm] rx t=kvm.home（本机为被驱动侧，不处理）mode=${this.mode} route=${String(msg['route'])}`);
    } else if (t === MsgType.KVM_LINK) {
      this.linked = msg['on'] === true;
      hilog.info(DOMAIN, TAG, `[kvm] rx t=kvm.link: on=${this.linked}（仅记录）`);
    } else if (t === MsgType.KVM_LOCK) {
      this.locked = msg['on'] === true;
      hilog.info(DOMAIN, TAG, `[kvm] rx t=kvm.lock: on=${this.locked}（仅记录；光标锁定为桌面侧概念）`);
    } else if (t === MsgType.KVM_LAYOUT) {
      // mesh 设备的 kvm.layout 不改共享布局（kvm.js:294-295），仅旧式一对一应用才生效。
      hilog.debug(DOMAIN, TAG, `[kvm] rx t=kvm.layout: pcSide=${String(msg['pcSide'] || '-')}（mesh 设备不处理）`);
    } else if (t === MsgType.KVM_DISPLAYS) {
      hilog.debug(DOMAIN, TAG, `[kvm] rx t=kvm.displays（仅记录）`);
    } else if (t === MsgType.KVM_CAPS) {
      hilog.debug(DOMAIN, TAG, `[kvm] rx t=kvm.caps: on=${String(msg['on'])}（仅记录）`);
    } else if (t === MsgType.KVM_IDENTIFY) {
      hilog.debug(DOMAIN, TAG, `[kvm] rx t=kvm.identify（本机无显示器编号渲染，忽略）`);
    } else if (t === MsgType.K_MOVE) {
      this._onMove(msg);
    } else if (t === MsgType.K_DOWN) {
      this._onButton(msg, true);
    } else if (t === MsgType.K_UP) {
      this._onButton(msg, false);
    } else if (t === MsgType.K_WHEEL) {
      this._onWheel(msg);
    } else if (t === MsgType.K_KEY_DOWN) {
      this._onKey(msg, true);
    } else if (t === MsgType.K_KEY_UP) {
      this._onKey(msg, false);
    } else if (t === MsgType.K_CROSSING_MODIFIERS || t === MsgType.K_GESTURE) {
      // k.mod（返回边的物理修饰位）/ k.ge（Mac 触控板手势）：无本机对应行为。
      hilog.debug(DOMAIN, TAG, `[kvm] rx t=${t}（无对应行为，忽略）`);
    } else {
      hilog.warn(DOMAIN, TAG, `[kvm] 未知类型 t='${t}'`);
    }
  }

  // 伙伴链路断开（TwinDeskCore.mEvents.onClosed 调入）：等价上游 _onPeerDown→_linkLost
  // （kvm.js:319-325）——本机全释放回 home。链路已断，kvm.home 发不出去，只本地复位。
  onClosed(linkId: string): void {
    if (this.mode === 'driven' && this.partnerId === linkId) {
      hilog.info(DOMAIN, TAG, `[kvm] 驱动方链路断开（${linkId}）：全释放回 home`);
      this._goHome('link closed');
    }
  }

  // 状态节（hilog/调试用；未接入 buildState——web 渲染层暂无消费者）。
  view(): Record<string, Object> {
    const rec: Record<string, Object> = {
      'mode': this.mode, 'partner': this.partnerId, 'route': this.peerRoute,
      'keyboardOnly': this.keyboardOnly, 'linked': this.linked, 'locked': this.locked,
      'x': Math.round(this.px), 'y': Math.round(this.py),
      'take': this.nTake, 'move': this.nMove, 'button': this.nButton,
      'wheel': this.nWheel, 'key': this.nKey, 'err': this.nErr,
    };
    return rec;
  }

  // ---- kvm.take（kvm.js:917-969 的被驱动分支）----
  private _onTake(msg: Record<string, Object>, from: string, send: TdKvmSendFn | null): void {
    const route: number = Number(msg['route']) || 0;
    this.nTake++;
    if (this.mode === 'driven' && this.partnerId !== from) {
      // 另一台设备正在驱动本机：refuse busy（kvm.js:925-929）
      hilog.info(DOMAIN, TAG, `[kvm] take from ${from} 被拒：${this.partnerId} 正在驱动（busy）`);
      this._sendAck(send, MsgType.KVM_REFUSE, route, TD_REFUSE_BUSY);
      return;
    }
    if (this.mode === 'driven' && route <= this.peerRoute) {
      return; // 同伙伴的过期/重复 take（kvm.js:930）
    }
    const via: string = String(msg['via'] || '');
    if (via) {
      // 桌面请本机替它驱动另一台手机（adb 中继，kvm.js:944-949）：本机无 adb，如实拒绝。
      hilog.info(DOMAIN, TAG, `[kvm] take 带 via=${via}（中继驱动他机）：本机无 adb，refuse not_allowed`);
      this._sendAck(send, MsgType.KVM_REFUSE, route, TD_REFUSE_NOT_ALLOWED);
      return;
    }
    if (this.is2in1 === null) {
      this.is2in1 = tdInputIs2in1();
      hilog.info(DOMAIN, TAG, `[kvm] input module: is2in1=${this.is2in1}`);
    }
    if (!this.is2in1) {
      // 非 2in1 无鼠标指针，OH_Input 注入无意义（RemoteInput 同语义）：如实拒绝。
      hilog.warn(DOMAIN, TAG, `[kvm] take 被拒：非 2in1 形态，注入不可用`);
      this._sendAck(send, MsgType.KVM_REFUSE, route, TD_REFUSE_NOT_ALLOWED);
      return;
    }
    this.partnerId = from;
    this.peerRoute = route;
    this.mode = 'driven';
    this.keyboardOnly = msg['mouse'] === false;
    this._sendAck(send, MsgType.KVM_ACCEPT, route, '');
    hilog.info(DOMAIN, TAG,
      `[kvm] take from ${from} route=${route} side=${String(msg['side'] || '-')} ` +
      `offset=${String(msg['offset'] ?? '-')} → accept，driven（keyboardOnly=${this.keyboardOnly}）`);
    this.ensureAuth();
    if (msg['mouse'] !== false) {
      this._place(String(msg['side'] || ''), Number(msg['offset']));
    }
    this.statsLog(true);
  }

  // 指针落位（phone-bridge.js:754-758 同款公式）。side 缺失/非法 → 屏幕中心（kvm.js:966）。
  private _place(side: string, rawOffset: number): void {
    let dw: number = 0;
    let dh: number = 0;
    let dpi: number = 0;
    try {
      const d = display.getDefaultDisplaySync();
      dw = d.width;
      dh = d.height;
      dpi = d.densityDPI;
    } catch (e) {
      hilog.error(DOMAIN, TAG, `[kvm] display 不可读：${(e as Error).message}（落位/夹取受限）`);
    }
    this.screenW = dw;
    this.screenH = dh;
    this.dpi = dpi;
    let off: number = Number.isFinite(rawOffset) ? rawOffset : 0.5;
    if (off < 0) {
      off = 0;
    }
    if (off > 1) {
      off = 1;
    }
    let x: number;
    let y: number;
    if (side === 'left') {
      x = 0;
      y = off * (dh - 1);
    } else if (side === 'right') {
      x = dw - 1;
      y = off * (dh - 1);
    } else if (side === 'top') {
      x = off * (dw - 1);
      y = 0;
    } else if (side === 'bottom') {
      x = off * (dw - 1);
      y = dh - 1;
    } else {
      // side 缺失/非法：中心（上游 {center:true}）
      x = (dw - 1) / 2;
      y = (dh - 1) / 2;
    }
    this.px = x;
    this.py = y;
    if (dw > 0 && dh > 0) {
      const rc: number = tdInputMouseMove(Math.round(x), Math.round(y));
      this.trackRc(rc);
      hilog.info(DOMAIN, TAG, `[kvm] place side=${side || '-'} off=${off} → (${Math.round(x)},${Math.round(y)}) rc=${rc}`);
    } else {
      hilog.warn(DOMAIN, TAG, `[kvm] place：屏幕尺寸不可读，指针位置仅本机跟踪`);
    }
  }

  // k.mm 相对位移（kvm.js:1046-1048：dx/dy 乘 speed；本机缩放见头注释偏差 3）。
  private _onMove(msg: Record<string, Object>): void {
    if (this.mode !== 'driven' || this.keyboardOnly) {
      return;
    }
    const dx: number = Number(msg['dx']) || 0;
    const dy: number = Number(msg['dy']) || 0;
    if (dx === 0 && dy === 0) {
      return;
    }
    const s: number = this.moveScale();
    this.px += dx * s;
    this.py += dy * s;
    if (this.px < 0) {
      this.px = 0;
    }
    if (this.py < 0) {
      this.py = 0;
    }
    if (this.screenW > 0 && this.px > this.screenW - 1) {
      this.px = this.screenW - 1;
    }
    if (this.screenH > 0 && this.py > this.screenH - 1) {
      this.py = this.screenH - 1;
    }
    this.nMove++;
    const rc: number = tdInputMouseMove(Math.round(this.px), Math.round(this.py));
    this.trackRc(rc);
    this.statsLog(false);
  }

  // 缩放常数：路径 A 同款（phone-bridge.js:798）。dpi 不可读时用 420（上游同默认）。
  private moveScale(): number {
    const dpi: number = this.dpi > 0 ? this.dpi : 420;
    let s: number = dpi / KVM_MOVE_SCALE_DPI_BASE;
    if (s < KVM_MOVE_SCALE_MIN) {
      s = KVM_MOVE_SCALE_MIN;
    }
    if (s > KVM_MOVE_SCALE_MAX) {
      s = KVM_MOVE_SCALE_MAX;
    }
    return s;
  }

  // k.md/k.mu 鼠标键（P.BUTTON：0 左 1 右 2 中 3 后退 4 前进；tdInputMouseButton：0 左 1 中 2 右）。
  private _onButton(msg: Record<string, Object>, down: boolean): void {
    if (this.mode !== 'driven' || this.keyboardOnly) {
      return;
    }
    const b: number = Number(msg['b']);
    let btn: number = -1;
    if (b === 0) {
      btn = 0;   // LEFT
    } else if (b === 2) {
      btn = 1;   // MIDDLE
    } else if (b === 1) {
      btn = 2;   // RIGHT
    } else {
      // BACK(3)/FORWARD(4) 或非法值：OH_Input 无对应键，如实记日志。
      hilog.debug(DOMAIN, TAG, `[kvm] 鼠标键 b=${b}（后退/前进/非法）无对应注入，忽略`);
      return;
    }
    this.nButton++;
    const rc: number = tdInputMouseButton(btn, down ? 1 : 0, Math.round(this.px), Math.round(this.py));
    this.trackRc(rc);
    if (down) {
      this.heldButton = btn;
    } else if (this.heldButton === btn) {
      this.heldButton = -1;
    }
    this.statsLog(false);
  }

  // k.wh 滚轮。符号约定：kvm.js:1115-1124 的 zoom 用例以 dy<0 表「滚轮向上」，
  // 与 tdInputWheel「vertical + = 上」相反 → 取反透传（#49 真机若方向反再调）。
  private _onWheel(msg: Record<string, Object>): void {
    if (this.mode !== 'driven' || this.keyboardOnly) {
      return;
    }
    const dx: number = Number(msg['dx']) || 0;
    const dy: number = Number(msg['dy']) || 0;
    if (dx === 0 && dy === 0) {
      return;
    }
    this.nWheel++;
    const rc: number = tdInputWheel(Math.round(this.px), Math.round(this.py), -dy, -dx);
    this.trackRc(rc);
    this.statsLog(false);
  }

  // k.kd/k.ku 键盘（code = DOM KeyboardEvent.code 字符串 → OHOS keycode，KeyCodes.ets）。
  // 键事件不受 keyboardOnly 限制（kvm.js:1038-1045 无该门控；keyboardOnly 只关鼠标）。
  private _onKey(msg: Record<string, Object>, down: boolean): void {
    if (this.mode !== 'driven') {
      return;
    }
    const code: string = String(msg['code'] || '');
    if (!code) {
      return;
    }
    this.nKey++;
    const oh: number = TdKeyCodes.fromDomCode(code);
    if (oh < 0) {
      hilog.debug(DOMAIN, TAG, `[kvm] 键 code='${code}' 无 OHOS 对应（${down ? 'down' : 'up'}），如实忽略`);
      this.statsLog(false);
      return;
    }
    this.ensureAuth();
    const rc: number = tdInputKey(oh, down ? 1 : 0);
    this.trackRc(rc);
    this.statsLog(false);
  }

  // kvm.release（kvm.js:104-106）：driven 且 from===partner 且 route>=peerRoute → 全释放回 home。
  private _onRelease(msg: Record<string, Object>, from: string): void {
    if (this.mode !== 'driven' || from !== this.partnerId) {
      return;
    }
    const route: number = Number(msg['route']) || 0;
    if (route < this.peerRoute) {
      return; // 过期
    }
    this._goHome('driver released (kvm.release)');
  }

  // 全释放 + 回 home（上游 _drivenHome 的 releaseAll 语义，kvm.js:1171-1178）。
  private _goHome(reason: string): void {
    if (this.heldButton >= 0) {
      const rc: number = tdInputMouseButton(this.heldButton, 0, Math.round(this.px), Math.round(this.py));
      this.trackRc(rc);
      this.heldButton = -1;
    }
    this.mode = 'home';
    this.partnerId = '';
    this.peerRoute = 0;
    this.keyboardOnly = false;
    hilog.info(DOMAIN, TAG, `[kvm] home（${reason}）`);
    this.statsLog(true);
  }

  private _sendAck(send: TdKvmSendFn | null, t: string, route: number, why: string): void {
    if (!send) {
      hilog.warn(DOMAIN, TAG, `[kvm] 无回发函数（链路缺失），${t} route=${route} 发不出去`);
      return;
    }
    const msg: Record<string, Object> = why
      ? { 't': t, 'route': route, 'why': why } as Record<string, Object>
      : { 't': t, 'route': route } as Record<string, Object>;
    const ok: boolean = send(msg);
    if (!ok) {
      hilog.warn(DOMAIN, TAG, `[kvm] ${t} route=${route} 发送失败（链路未就绪）`);
    }
  }

  // 注入授权（与 RemoteInput.ensureAuth 同模式：首事件触发系统弹窗，5s 节流）。
  private ensureAuth(): void {
    if (this.is2in1 === null) {
      this.is2in1 = tdInputIs2in1();
    }
    if (!this.is2in1) {
      return;
    }
    const now: number = Date.now();
    if (now - this.lastAuthReqMs < 5000) {
      return;
    }
    this.lastAuthReqMs = now;
    const rc: number = tdInputRequestAuth();
    hilog.info(DOMAIN, TAG, `[kvm] tdInputRequestAuth → rc=${rc}（0=授权流程中/已授权）`);
  }

  private trackRc(rc: number): void {
    if (rc !== 0) {
      this.nErr++;
      this.ensureAuth();
    }
  }

  private statsLog(force: boolean): void {
    const now: number = Date.now();
    if (!force && now - this.lastLogMs < 1000) {
      return;
    }
    this.lastLogMs = now;
    const v: Record<string, Object> = this.view();
    hilog.info(DOMAIN, TAG,
      `[kvm] stats: mode=${String(v['mode'])} take=${this.nTake} move=${this.nMove} ` +
      `button=${this.nButton} wheel=${this.nWheel} key=${this.nKey} err=${this.nErr} ` +
      `xy=(${Math.round(this.px)},${Math.round(this.py)})`);
  }
}