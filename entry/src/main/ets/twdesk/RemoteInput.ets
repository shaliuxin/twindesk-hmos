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
  tdInputIs2in1, tdInputRequestAuth, tdInputQueryAuth,
  tdInputMouseMove, tdInputMouseButton, tdInputWheel,
} from 'libtdinput.so';

const DOMAIN: number = 0xFF00;
const TAG: string = 'twindesk';

export class RemoteInput {
  private active: boolean = false;          // 是否收到过输入（远控活跃）
  private is2in1: boolean | null = null;   // 形态缓存（首查后不再问）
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
      // Android keycode（msg['k']）→ OHOS keycode 映射未实现（OHOS 键码体系与
      // AKEYCODE 的对应关系需真机验证；C++ 侧 tdInputKey 能力已就绪）。如实记日志。
      this.nKey++;
      hilog.debug(DOMAIN, TAG,
        `[remote] phone.in a:'k' ignored（Android keycode=${String(msg['k'])} d=${String(msg['d'])} 映射未实现）`);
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

  // 远控是否活跃（状态上报用）。
  isActive(): boolean {
    return this.active;
  }
}