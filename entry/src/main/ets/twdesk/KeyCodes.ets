// TwinDesk — 键码映射（#48 M3 KVM）。
//
// 上游有两条键盘输入路径，携带的键码体系不同（均已核验源码）：
//   路径 A（phone.in a:'k'）：k 字段 = Android KeyEvent keycode。
//     出处：twindesk-src/shared/phoneinput.js（{a:'k', d:0|1, k, m}）+
//     twindesk-src/windows/android-keys.js:7-37（KEYCODE 表 DOM code→Android keycode、
//     ANDROID 表 BACK:4/HOME:3/POWER:26 等、META 修饰位）。
//   路径 B（kvm 族 k.kd/k.ku）：code 字段 = DOM KeyboardEvent.code 字符串（'KeyA'/'Escape'…）。
//     出处：twindesk-src/windows/mesh/kvm.js:1029-1045（_inject 对 K_KEY_DOWN/UP 读 ev.code）。
//
// 出口统一为 OHOS keycode，交 td_input.cpp 的 tdInputKey（OH_Input_CreateKeyEvent +
// SetKeyEventKeyCode + InjectKeyEvent）注入。
//
// OHOS 键码表权威出处（两处独立来源核对一致）：
//   华为开发者联盟《oh_key_code.h》API 参考
//   https://developer.huawei.com/consumer/cn/doc/harmonyos-references/capi-oh-key-code-h
//   openharmony/docs 镜像 zh-cn/application-dev/reference/apis-input-kit/capi-oh-key-code-h.md
//   关键值：HOME=1、BACK=2（起始版本 22，HPR-W72 实测 API 26 满足）、POWER=18、
//   VOLUME_UP=16、VOLUME_DOWN=17、VOLUME_MUTE=22、数字 0-9=2000-2009、
//   DPAD 上/下/左/右=2012-2015、A-Z=2017-2042、COMMA=2043、PERIOD=2044、
//   ALT 左/右=2045/2046、SHIFT 左/右=2047/2048、TAB=2049、SPACE=2050、ENTER=2054、
//   DEL(退格)=2055、GRAVE=2056、MINUS=2057、EQUALS=2058、左/右括号=2059/2060、
//   BACKSLASH=2061、SEMICOLON=2062、APOSTROPHE=2063、SLASH=2064、MENU=2067、
//   PAGE_UP=2068、PAGE_DOWN=2069、ESCAPE=2070、FORWARD_DEL=2071、CTRL 左/右=2072/2073、
//   CAPS_LOCK=2074、META 左/右=2076/2077、MOVE_HOME=2081、MOVE_END=2082、INSERT=2083、
//   F1-F12=2090-2101、NUM_LOCK=2102、NUMPAD_0-9=2103-2112、
//   NUMPAD_DIVIDE/MULTIPLY/SUBTRACT/ADD/DOT/COMMA/ENTER/EQUALS/括号=2113-2122。
//   媒体键：MEDIA_PLAY_PAUSE=10、MEDIA_NEXT=12、MEDIA_PREVIOUS=13。
//
// 偏差（如实记录）：
//   1) Android KEYCODE_APP_SWITCH=187（最近任务）无 OHOS 键码对应 → 返回 -1，如实不注入；
//   2) Android KEYCODE_WAKEUP=224 同上；
//   3) OH_Input 键事件只有 keycode 无字符通道：可打印字符依赖系统输入法按 keycode 生成
//      文本（与外接物理键盘同管线），真机验证归 #49；
//   4) 路径 A 的 m 字段（Android meta 位）无 OHOS 键事件对应：修饰键须按 meta 位差量
//      先行按下/释放（RemoteInput._applyMeta 实现），本表只出键码。
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0xFF00;
const TAG: string = 'twindesk';

export class TdKeyCodes {
  // DOM KeyboardEvent.code → OHOS keycode（路径 B：k.kd/k.ku 的 code 字段）。
  // 值域与 android-keys.js:7-25 的 KEYCODE 表逐项对齐（DOM code 集合一致），
  // 右列换成本表头核验的 OHOS 值。
  private static domMap: Map<string, number> | null = null;

  private static buildDom(): Map<string, number> {
    const m: Map<string, number> = new Map<string, number>();
    m.set('Enter', 2054);
    m.set('NumpadEnter', 2119);
    m.set('Escape', 2070);
    m.set('Backspace', 2055);
    m.set('Delete', 2071);          // FORWARD_DEL（Android 侧 Delete=112 同义）
    m.set('Tab', 2049);
    m.set('Space', 2050);
    m.set('Minus', 2057);
    m.set('Equal', 2058);
    m.set('BracketLeft', 2059);
    m.set('BracketRight', 2060);
    m.set('Backslash', 2061);
    m.set('IntlBackslash', 2061);
    m.set('Semicolon', 2062);
    m.set('Quote', 2063);           // APOSTROPHE
    m.set('Backquote', 2056);       // GRAVE
    m.set('Comma', 2043);
    m.set('Period', 2044);
    m.set('Slash', 2064);
    m.set('ArrowUp', 2012);         // DPAD_UP
    m.set('ArrowDown', 2013);
    m.set('ArrowLeft', 2014);
    m.set('ArrowRight', 2015);
    m.set('PageUp', 2068);
    m.set('PageDown', 2069);
    m.set('Home', 2081);            // MOVE_HOME（光标行首，非系统 Home 键）
    m.set('End', 2082);             // MOVE_END
    m.set('Insert', 2083);
    m.set('CapsLock', 2074);
    m.set('NumLock', 2102);
    m.set('ShiftLeft', 2047);
    m.set('ShiftRight', 2048);
    m.set('ControlLeft', 2072);
    m.set('ControlRight', 2073);
    m.set('AltLeft', 2045);
    m.set('AltRight', 2046);
    m.set('MetaLeft', 2076);
    m.set('MetaRight', 2077);
    m.set('ContextMenu', 2067);     // MENU
    m.set('NumpadDivide', 2113);
    m.set('NumpadMultiply', 2114);
    m.set('NumpadSubtract', 2115);
    m.set('NumpadAdd', 2116);
    m.set('NumpadDecimal', 2117);
    m.set('NumpadEqual', 2120);
    m.set('AudioVolumeUp', 16);
    m.set('AudioVolumeDown', 17);
    m.set('AudioVolumeMute', 22);
    m.set('MediaPlayPause', 10);
    m.set('MediaTrackNext', 12);
    m.set('MediaTrackPrevious', 13);
    // KeyA-Z = 2017+i（android-keys.js:20 同构）
    for (let i = 0; i < 26; i++) {
      m.set('Key' + String.fromCharCode(65 + i), 2017 + i);
    }
    // Digit0-9 = 2000+i；Numpad0-9 = 2103+i；F1-F12 = 2090+i-1
    for (let i = 0; i < 10; i++) {
      m.set('Digit' + String(i), 2000 + i);
      m.set('Numpad' + String(i), 2103 + i);
    }
    for (let i = 1; i <= 12; i++) {
      m.set('F' + String(i), 2089 + i);
    }
    return m;
  }

  // DOM code → OHOS keycode；无对应返回 -1（调用方如实记日志，不编造）。
  static fromDomCode(code: string): number {
    if (TdKeyCodes.domMap === null) {
      TdKeyCodes.domMap = TdKeyCodes.buildDom();
    }
    const v: number | undefined = TdKeyCodes.domMap.get(code);
    return v === undefined ? -1 : v;
  }

  // Android KeyEvent keycode → OHOS keycode（路径 A：phone.in a:'k' 的 k 字段）。
  // 左列 = android-keys.js:7-37 的 KEYCODE 表值 + ANDROID 表（BACK:4/HOME:3/POWER:26/
  // APP_SWITCH:187/WAKEUP:224/MENU:82/VOLUME_*），右列 = OHOS 键码。
  private static andMap: Map<number, number> | null = null;

  private static buildAnd(): Map<number, number> {
    const m: Map<number, number> = new Map<number, number>();
    m.set(66, 2054);   // Enter
    m.set(160, 2119);  // NumpadEnter
    m.set(111, 2070);  // Escape
    m.set(67, 2055);   // Backspace（DEL）
    m.set(112, 2071);  // Delete（FORWARD_DEL）
    m.set(61, 2049);   // Tab
    m.set(62, 2050);   // Space
    m.set(69, 2057);   // Minus
    m.set(70, 2058);   // Equal
    m.set(71, 2059);   // BracketLeft
    m.set(72, 2060);   // BracketRight
    m.set(73, 2061);   // Backslash
    m.set(74, 2062);   // Semicolon
    m.set(75, 2063);   // Quote
    m.set(68, 2056);   // Backquote
    m.set(55, 2043);   // Comma
    m.set(56, 2044);   // Period
    m.set(76, 2064);   // Slash
    m.set(19, 2012);   // DPAD_UP
    m.set(20, 2013);   // DPAD_DOWN
    m.set(21, 2014);   // DPAD_LEFT
    m.set(22, 2015);   // DPAD_RIGHT
    m.set(92, 2068);   // PageUp
    m.set(93, 2069);   // PageDown
    m.set(122, 2081);  // Home（MOVE_HOME）
    m.set(123, 2082);  // End（MOVE_END）
    m.set(124, 2083);  // Insert
    m.set(115, 2074);  // CapsLock
    m.set(143, 2102);  // NumLock
    m.set(59, 2047);   // ShiftLeft
    m.set(60, 2048);   // ShiftRight
    m.set(113, 2072);  // ControlLeft
    m.set(114, 2073);  // ControlRight
    m.set(57, 2045);   // AltLeft
    m.set(58, 2046);   // AltRight
    m.set(117, 2076);  // MetaLeft
    m.set(118, 2077);  // MetaRight
    m.set(82, 2067);   // ContextMenu / MENU
    m.set(154, 2113);  // NumpadDivide
    m.set(155, 2114);  // NumpadMultiply
    m.set(156, 2115);  // NumpadSubtract
    m.set(157, 2116);  // NumpadAdd
    m.set(158, 2117);  // NumpadDecimal
    m.set(161, 2120);  // NumpadEqual
    m.set(24, 16);     // VolumeUp
    m.set(25, 17);     // VolumeDown
    m.set(164, 22);    // VolumeMute
    m.set(85, 10);     // MediaPlayPause
    m.set(87, 12);     // MediaTrackNext
    m.set(88, 13);     // MediaTrackPrevious
    // ANDROID 表特例：BACK=4→OHOS BACK=2；HOME=3→OHOS HOME=1；POWER=26→OHOS POWER=18。
    // APP_SWITCH=187、WAKEUP=224、ALL_APPS=284 无 OHOS 对应：不入表（返回 -1，如实记日志）。
    m.set(4, 2);
    m.set(3, 1);
    m.set(26, 18);
    // KeyA-Z = 29+i → OHOS 2017+i（android-keys.js:20）
    for (let i = 0; i < 26; i++) {
      m.set(29 + i, 2017 + i);
    }
    // Digit0-9 = 7+i → 2000+i；Numpad0-9 = 144+i → 2103+i；F1-F12 = 130+i → 2089+i
    for (let i = 0; i < 10; i++) {
      m.set(7 + i, 2000 + i);
      m.set(144 + i, 2103 + i);
    }
    for (let i = 1; i <= 12; i++) {
      m.set(130 + i, 2089 + i);
    }
    return m;
  }

  // Android keycode → OHOS keycode；无对应返回 -1。
  static fromAndroid(acode: number): number {
    if (TdKeyCodes.andMap === null) {
      TdKeyCodes.andMap = TdKeyCodes.buildAnd();
    }
    const v: number | undefined = TdKeyCodes.andMap.get(acode);
    return v === undefined ? -1 : v;
  }
}

// ===== Android meta 位（android-keys.js:27-35 META 表）=====
// 通用位（左/右变体位 0x40/0x80、0x10/0x20、0x2000/0x4000、0x20000/0x40000 与之同置，
// 取通用位即可判「是否按住」；左/右区分对 OHOS 注入无意义——两侧键码都注入了）。
export const TD_META_SHIFT: number = 0x1;
export const TD_META_ALT: number = 0x2;
export const TD_META_CTRL: number = 0x1000;
export const TD_META_META: number = 0x10000;
export const TD_META_NUM_LOCK_ON: number = 0x200000; // 仅记录，OHOS 无对应处理

// meta 位 → OHOS 修饰键键码（左变体；android-keys.js META 表的 OHOS 对应）。
export function tdMetaShiftKey(): number {
  return 2047; // SHIFT_LEFT
}
export function tdMetaAltKey(): number {
  return 2045; // ALT_LEFT
}
export function tdMetaCtrlKey(): number {
  return 2072; // CTRL_LEFT
}
export function tdMetaMetaKey(): number {
  return 2076; // META_LEFT
}

// meta 位快照日志助手（#49 真机排障用：注入失败时看修饰位是否同步）。
export function tdMetaDump(meta: number): string {
  const parts: string[] = [];
  if ((meta & TD_META_SHIFT) !== 0) {
    parts.push('shift');
  }
  if ((meta & TD_META_ALT) !== 0) {
    parts.push('alt');
  }
  if ((meta & TD_META_CTRL) !== 0) {
    parts.push('ctrl');
  }
  if ((meta & TD_META_META) !== 0) {
    parts.push('meta');
  }
  if ((meta & TD_META_NUM_LOCK_ON) !== 0) {
    parts.push('num');
  }
  return parts.length ? parts.join('+') : '-';
}