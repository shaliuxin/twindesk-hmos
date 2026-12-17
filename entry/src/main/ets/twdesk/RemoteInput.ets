// TwinDesk — 远控输入接收（#32-#34）：电脑侧镜像窗口的鼠标事件 → 本机 OH_Input 注入。
//
// 消息来源：PC 端 TwinDesk 镜像窗（windows/phoneview-renderer.js 捕获 pointer/wheel/key →
// windows/phoneview.js _input → shared/nativescreen.js touch/mouse/scroll →
// shared/phoneinput.js PhoneInput → ws `phone.in`）。消息格式权威 = twindesk-src/shared/
// phoneinput.js:8-12 文件头注释：
//   {t:'phone.in', a:'m', x, y}          移动（PC 侧 30ms 节流）
//   {t:'phone.in', a:'d'|'u', x, y}     左键按下/释放（仅左键）
//   {t:'phone.in', a:'s', x, y, h, v}   滚动（wheel steps，+ = 上/左）
//   {t:'phone.in', a:'k', d:0|1, k, m}  按键（Android keycode）
//   {t:'phone.in', a:'z', ...}            捏合
//
// 坐标空间：x,y 在本机 PhoneShare.sendState 上报的 sw/sh 空间（= display.width/height，
// vp）。PC 端 NativeScreen._at（twindesk-src/shared/nativescreen.js:193-198）把镜像窗
// 画布坐标线性映射到该空间，故本机收到的即屏幕坐标。OH_Input 的 DisplayX/Y 单位
// （vp 还是 px）官方头文件未注明，**待真机验证**：若注入点与点击点成固定密度比偏移，
// 说明 OH_Input 用 px，需在此处乘 densityPixels 换算（td_input.cpp 只收最终坐标）。
//
// 上游语义对照：phoneinput.js:4-5 明言 phone.in 是「TwinDesk on the phone applies it
// itself（its Accessibility service）」——安卓版的手机侧应用者；鸿蒙版无安卓
// Accessibility，OH_Input 鼠标注入是等价物（HPR-W72 为 2in1，devicetype=2 实测）。
//
// 授权：注入权限走运行时系统弹窗（OH_Input_RequestInjection，API 20+）。首个 phone.in
// 事件到达时触发请求（5s 节流防抖）；非 2in1 设备如实不请求（td_input 返回 -1）。
import { hilog } from '@kit.PerformanceAnalysisKit';
import { MsgType } from './Protocol';
import {
  TdKeyCodes, TD_META_SHIFT, TD_META_ALT, TD_META_CTRL, TD_META_META,
  tdMetaShiftKey, tdMetaAltKey, tdMetaCtrlKey, tdMetaMetaKey, tdMetaDump,
} from './KeyCodes';
import {
  tdInputIs2in1, tdInputRequestAuth, tdInputQueryAuth,
  tdInputMouseMove, tdInputMouseButton, tdInputWheel, tdInputKey,
} from 'libtdinput.so';

const DOMAIN: number = 0xFF00;
const TAG: string = 'twindesk';

export class RemoteInput {
  private active: boolean = false;          // 是否收到过输入（远控活跃）
  private is2in1: boolean | null = null;   // 形态缓存（首查后不再问）
  // #48 键盘修饰位跟踪（phone.in a:'k' 的 m 字段，Android meta 位）：
  // 当前已按差量注入的修饰键通用位（shift/alt/ctrl/meta），_applyMeta 据此差量按放。
  private metaHeld: number = 0;
  private lastAuthReqMs: number = 0;       // 授权请求节流（ms 时间戳）
  private authRequested: boolean = false;  // 已触发过授权请求
  // 统计（hilog 节流日志 + 状态上报用）
  private nMove: number = 0;
  private nButton: number = 0;
  private nScroll: number = 0;
  private nKey: number = 0;
  private nPinch: number = 0;
  private nInjectErr: number = 0;
  private lastLogMs: number = 0;

  // 首个输入事件到达时触发系统授权弹窗（5s 节流；非 2in1 只记一次日志）。
  private ensureAuth(): void {
    if (this.is2in1 === null) {
      this.is2in1 = tdInputIs2in1();
      hilog.info(DOMAIN, TAG, `[remote] input module: is2in1=${this.is2in1}`);
    }
    if (!this.is2in1) {
      return;  // 手机/平板形态无鼠标指针，注入无意义（rustdesk ohos_input_can_inject 同语义）
    }
    const now: number = Date.now();
    if (now - this.lastAuthReqMs < 5000) {
      return;  // 5s 内不重复请求（系统弹窗已就绪时 rc 直接 0/3900007）
    }
    this.lastAuthReqMs = now;
    const rc: number = tdInputRequestAuth();
    this.authRequested = true;
    hilog.info(DOMAIN, TAG, `[remote] tdInputRequestAuth → rc=${rc}（0=授权流程中/已授权）`);
  }

  // 统计日志（1s 节流；有注入错误立即记）。
  private statsLog(force: boolean): void {
    const now: number = Date.now();
    if (!force && now - this.lastLogMs < 1000) {
      return;
    }
    this.lastLogMs = now;
    hilog.info(DOMAIN, TAG,
      `[remote] stats: move=${this.nMove} button=${this.nButton} scroll=${this.nScroll} ` +
      `key=${this.nKey} pinch=${this.nPinch} err=${this.nInjectErr}`);
  }

  // phone.in 分发（TwinDeskCore.mEvents.onMessage 门控前特判调入）。
  handle(msg: Record<string, Object>): void {
    const a: string = String(msg['a'] || '');
    const x: number = Number(msg['x']) || 0;
    const y: number = Number(msg['y']) || 0;
    this.active = true;
    this.ensureAuth();
    if (a === 'm') {
      this.nMove++;
      const rc: number = tdInputMouseMove(this.clamp(x), this.clamp(y));
      this.trackRc(rc);
    } else if (a === 'd' || a === 'u') {
      this.nButton++;
      const rc: number = tdInputMouseButton(0, a === 'd' ? 1 : 0, this.clamp(x), this.clamp(y));
      this.trackRc(rc);
    } else if (a === 's') {
      this.nScroll++;
      const h: number = Number(msg['h']) || 0;
      const v: number = Number(msg['v']) || 0;
      const rc: number = tdInputWheel(this.clamp(x), this.clamp(y), v, h);
      this.trackRc(rc);
    } else if (a === 'k') {
      this._onKey(msg);
    } else if (a === 'z') {
      // 捏合（双指缩放）需要触摸注入或轴缩放事件，本期不做（用户选定鼠标注入路线）。
      this.nPinch++;
      hilog.debug(DOMAIN, TAG, '[remote] phone.in a:\'z\' ignored（捏合未实现）');
    } else {
      hilog.warn(DOMAIN, TAG, `[remote] phone.in 未知 a='${a}'`);
    }
    this.statsLog(false);
  }

  private clamp(v: number): number {
    return v < 0 ? 0 : v;
  }

  private trackRc(rc: number): void {
    if (rc !== 0) {
      this.nInjectErr++;
      // 注入失败可能是未授权（rc 由系统定义）：触发一次授权请求（节流内自动去重）。
      this.ensureAuth();
    }
  }

  // ---- #48 键盘（phone.in a:'k' {d, k, m}）----
  // 事实链（逐行核验）：
  //   phoneview-renderer.js:446-451 捕获 keydown/keyup → IPC t:'key'（含 shift/ctrl/meta 位）；
  //   phoneview.js:700-707 PhoneType.fromWindow 定键位 → KeyState.event（android-keys.js:52-60）
  //   出 {keycode, meta} → phoneinput.js:59-61 发 {a:'k', d, k, m}。
  //   每个键（含修饰键本身）都是独立事件；m = 当前按住修饰位的并集（含本事件，
  //   android-keys.js:53-56 先记 held 再算 meta）。
  // 策略：修饰键以 m 位为唯一事实源（_applyMeta 差量按放），修饰键自身的独立事件
  //   （59/60 shift、113/114 ctrl、57/58 alt、117/118 meta）不再单独注入——
  //   避免同一修饰键 double-press（OH_Input 键事件无 repeat 语义，重复按下可能卡键）；
  //   其余键码经 TdKeyCodes.fromAndroid 映射后注入。
  private _onKey(msg: Record<string, Object>): void {
    this.nKey++;
    const acode: number = Number(msg['k']) || 0;
    const down: boolean = Number(msg['d']) === 1;
    const meta: number = Number(msg['m']) || 0;
    this._applyMeta(meta);
    // 修饰键自身：m 位已处理，不重复注入。
    if (acode === 59 || acode === 60 || acode === 113 || acode === 114 ||
      acode === 57 || acode === 58 || acode === 117 || acode === 118) {
      return;
    }
    const oh: number = TdKeyCodes.fromAndroid(acode);
    if (oh < 0) {
      // 无 OHOS 对应（如 APP_SWITCH=187/WAKEUP=224/ALL_APPS=284）：如实记日志，不编造。
      hilog.debug(DOMAIN, TAG,
        `[remote] phone.in a:'k' code=${acode}（meta=${tdMetaDump(meta)}）无 OHOS 对应，忽略（${down ? 'down' : 'up'}）`);
      return;
    }
    const rc: number = tdInputKey(oh, down ? 1 : 0);
    this.trackRc(rc);
    hilog.debug(DOMAIN, TAG,
      `[remote] key ${acode}->${oh} ${down ? 'down' : 'up'} meta=${tdMetaDump(meta)} rc=${rc}`);
  }

  // meta 位差量修饰键（OHOS 键码 2047/2045/2072/2076）。通用位判「是否按住」
  // （左右变体位 0x40/0x80 等同置，KeyCodes.ets 头注释）；NUM_LOCK_ON 位无 OHOS 对应，仅记录。
  private _applyMeta(meta: number): void {
    let want: number = 0;
    if ((meta & TD_META_SHIFT) !== 0) {
      want |= TD_META_SHIFT;
    }
    if ((meta & TD_META_ALT) !== 0) {
      want |= TD_META_ALT;
    }
    if ((meta & TD_META_CTRL) !== 0) {
      want |= TD_META_CTRL;
    }
    if ((meta & TD_META_META) !== 0) {
      want |= TD_META_META;
    }
    if (want === this.metaHeld) {
      return;
    }
    const released: number = this.metaHeld & ~want;
    if ((released & TD_META_SHIFT) !== 0) {
      tdInputKey(tdMetaShiftKey(), 0);
    }
    if ((released & TD_META_ALT) !== 0) {
      tdInputKey(tdMetaAltKey(), 0);
    }
    if ((released & TD_META_CTRL) !== 0) {
      tdInputKey(tdMetaCtrlKey(), 0);
    }
    if ((released & TD_META_META) !== 0) {
      tdInputKey(tdMetaMetaKey(), 0);
    }
    const pressed: number = want & ~this.metaHeld;
    if ((pressed & TD_META_SHIFT) !== 0) {
      tdInputKey(tdMetaShiftKey(), 1);
    }
    if ((pressed & TD_META_ALT) !== 0) {
      tdInputKey(tdMetaAltKey(), 1);
    }
    if ((pressed & TD_META_CTRL) !== 0) {
      tdInputKey(tdMetaCtrlKey(), 1);
    }
    if ((pressed & TD_META_META) !== 0) {
      tdInputKey(tdMetaMetaKey(), 1);
    }
    hilog.info(DOMAIN, TAG, `[remote] meta 差量：held ${tdMetaDump(this.metaHeld)} -> ${tdMetaDump(want)}（raw=0x${meta.toString(16)}）`);
    this.metaHeld = want;
  }

  // ---- #48 phone.pointer {on, x?, y?}（protocol.js:257）----
  // 语义：电脑侧告知「Mac 的指针在哪」，安卓侧画虚拟指针（phoneinput.js:5）。
  // 偏差（如实记录）：鸿蒙版无虚拟指针渲染层——on=true 且带坐标时直接注入真实指针
  // （tdInputMouseMove，x/y 为 PhoneShare.sendState 上报的 sw/sh 空间，与 phone.in a:'m'
  // 同空间）；on=false 无对应行为，记日志。
  onPointer(msg: Record<string, Object>): void {
    const on: boolean = msg['on'] === true;
    if (!on) {
      hilog.debug(DOMAIN, TAG, '[remote] phone.pointer on=false（无虚拟指针渲染，忽略）');
      return;
    }
    const x: number = Number(msg['x']);
    const y: number = Number(msg['y']);
    if (!Number.isFinite(x) || !Number.isFinite(y)) {
      hilog.debug(DOMAIN, TAG, '[remote] phone.pointer on=true 无坐标，忽略');
      return;
    }
    this.active = true;
    this.ensureAuth();
    const rc: number = tdInputMouseMove(this.clamp(x), this.clamp(y));
    this.trackRc(rc);
    hilog.info(DOMAIN, TAG, `[remote] phone.pointer -> (${Math.round(x)},${Math.round(y)}) rc=${rc}`);
  }

  // 远控是否活跃（状态上报用）。
  isActive(): boolean {
    return this.active;
  }
}