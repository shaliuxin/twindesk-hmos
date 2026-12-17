// TwinDesk 协议栈 —— ArkTS 移植基础层。
// 移植自原版 shared/protocol.js（TwinDesk, Copyright (C) 2026 inukaasith, GPL-3.0）。
// 出处（MLA）：InukaAsith. "shared/protocol.js". TwinDesk 源码仓库, github.com/InukaAsith/TwinDesk.
// 本文件只定义「主控链路」所需的消息类型子集与加密助手；其余消息类型按需追加。
// 加密用 HarmonyOS cryptoFramework（SHA-256 摘要 + CTR_DRBG 安全随机数），与原版 Node crypto 语义对齐。

import { cryptoFramework } from '@kit.CryptoArchitectureKit';

// ===== 协议常量（shared/protocol.js 的 P 对象）=====
export const TD_PROTOCOL_VERSION: number = 1;
export const TD_PORT: number = 47800;            // WSS 控制通道；主机监听
export const TD_DISCOVERY_PORT: number = 47801;  // UDP 信标 / 探测 / 邀请
export const TD_SAS_LABEL: string = 'macshare-sas-v1';
export const TD_CLIP_MAX_BYTES: number = 256 * 1024;      // 剪贴板文本上限（UTF-8）
export const TD_MAX_PAYLOAD: number = 16 * 1024 * 1024;   // 控制通道单条消息上限
export const TD_BEACON_MS: number = 2000;   // 信标广播间隔
export const TD_PROBE_MS: number = 10000;   // 未连接时的广播探测间隔
export const TD_PROBE_REPLY_MS: number = 1500; // 单播探测这么久没应答 = 那里没人（原版 PROBE_REPLY_MS）
export const TD_DEVICE_STALE_MS: number = 10000; // 发现设备静默这么久后丢弃（原版 DEVICE_STALE_MS）
export const TD_PING_MS: number = 1000;     // 会话心跳间隔
export const TD_TIMEOUT_MS: number = 8000;  // 静默多久断开会话
export const TD_HELLO_TIMEOUT_MS: number = 4000; // hello 之后这么久没 welcome = 重试（原版 HELLO_TIMEOUT_MS）
export const TD_PAIR_TIMEOUT_MS: number = 60000; // 配对超时（原版 PAIR_TIMEOUT_MS，主机侧计时）
export const TD_RECONNECT_MS: number[] = [1000, 2000, 3000]; // 重连退避，用尽后沿用末值（原版 RECONNECT_MS）
export const TD_MAX_DEVICES: number = 10; // 多设备上限（原版 protocol.js:31 MAX_DEVICES: 10；mesh 配对列表封顶）
export const TD_PONG_TS_KEY: string = 'ts';
// 离线队列（shared/clipqueue.js）：对端离开期间的复制，最多 MAX 条、合计 MAX_BYTES 字节，仅内存。
export const TD_CLIP_QUEUE_MAX: number = 50;
export const TD_CLIP_QUEUE_MAX_BYTES: number = 1024 * 1024;

// ===== 操作系统标识（protocol.js 的 OS 对象）=====
export const TD_OS_MAC: string = 'mac';
export const TD_OS_WIN: string = 'win';
export const TD_OS_LINUX: string = 'linux';
export const TD_OS_ANDROID: string = 'android';
export const TD_OS_IOS: string = 'ios';

// ===== 错误码（protocol.js 的 E 对象，error 消息的 code 字段）=====
export const TD_E_VERSION_MISMATCH: string = 'version_mismatch';
export const TD_E_BAD_TOKEN: string = 'bad_token';
export const TD_E_PAIR_REFUSED: string = 'pair_refused';
export const TD_E_PAIR_TIMEOUT: string = 'pair_timeout';
export const TD_E_BUSY: string = 'busy';
export const TD_E_REPLACED: string = 'replaced';
export const TD_E_RELEASED: string = 'released';

// ===== 消息类型（protocol.js 的 T 对象，主控链路子集）=====
export class MsgType {
  // 发现（UDP）
  static readonly BEACON: string = 'beacon';
  static readonly PROBE: string = 'probe';
  static readonly INVITE: string = 'invite';
  // 配对
  static readonly PAIR_START: string = 'pair.start';
  static readonly PAIR_NONCE: string = 'pair.nonce';
  static readonly PAIR_REVEAL: string = 'pair.reveal';
  static readonly PAIR_CONFIRM: string = 'pair.confirm';
  static readonly PAIR_OK: string = 'pair.ok';
  static readonly PAIR_CANCEL: string = 'pair.cancel';
  // 会话
  static readonly HELLO: string = 'hello';
  static readonly WELCOME: string = 'welcome';
  static readonly ERROR: string = 'error';
  static readonly PING: string = 'ping';
  static readonly PONG: string = 'pong';
  static readonly BYE: string = 'bye';
  // 收屏（WebRTC 信令 + 流控制）
  static readonly STREAM_INFO: string = 'stream.info';
  static readonly STREAM_STOP: string = 'stream.stop';
  static readonly RTC_OFFER: string = 'rtc.offer';
  static readonly RTC_ANSWER: string = 'rtc.answer';
  static readonly RTC_ICE: string = 'rtc.ice';
  // rtc2.* 族（GT37 Windows 分享侧实际发出的信令，见 shared/protocol.js:194-197）
  static readonly RTC2_OFFER: string = 'rtc2.offer';
  static readonly RTC2_ANSWER: string = 'rtc2.answer';
  static readonly RTC2_ICE: string = 'rtc2.ice';
  static readonly RTC2_STOP: string = 'rtc2.stop';
  // 输入（Monitor 窗口内，绝对归一化坐标）
  static readonly IN_MOVE: string = 'in.mm';
  static readonly IN_DOWN: string = 'in.md';
  static readonly IN_UP: string = 'in.mu';
  static readonly IN_WHEEL: string = 'in.wh';
  static readonly IN_KEY_DOWN: string = 'in.kd';
  static readonly IN_KEY_UP: string = 'in.ku';
  // 剪贴板
  static readonly CLIP: string = 'clip';
  static readonly CLIP_REQUEST: string = 'clip.request';
  static readonly CLIP_POLICY: string = 'clip.policy';
  static readonly CLIP_LATEST: string = 'clip.latest';
  static readonly CLIP_QUEUE: string = 'clip.queue';
  // 收屏策略 / 控制 / 状态
  static readonly SCREEN_POLICY: string = 'screen.policy';
  static readonly SCREEN_CTL: string = 'screen.ctl';
  static readonly SCREEN_STATE: string = 'screen.state';
  // 文件传输（#37-P2）。常量值与 shared/protocol.js:161-167、android/Proto.kt:63-72 一致：
  //   file.offer  {id, drop, size, batch, count, bytes, rel/name}（W→M/电脑→手机）
  //   file.accept {id} / file.chunk {id, seq, data(base64)} / file.end {id, sha256}
  //   file.done   {id, ok, path?, error?} / file.cancel {id, pause?} / file.refuse {id, why}
  //   file.pull   {id}（fx 快速通道；本机不支持→回 {failed:true} 对端回退 file.chunk）
  //   files.done {batch, ok}（整批完成）/ drag.policy {accept}（拖拽策略）
  static readonly FILE_OFFER: string = 'file.offer';
  static readonly FILE_ACCEPT: string = 'file.accept';
  static readonly FILE_REFUSE: string = 'file.refuse';
  static readonly FILE_CHUNK: string = 'file.chunk';
  static readonly FILE_END: string = 'file.end';
  static readonly FILE_DONE: string = 'file.done';
  static readonly FILE_CANCEL: string = 'file.cancel';
  static readonly FILE_PULL: string = 'file.pull';
  static readonly FILES_DONE: string = 'files.done';
  static readonly DRAG_POLICY: string = 'drag.policy';
  // drag 族（跨边缘拖文件，protocol.js:179-182 + Files.kt:280-299）：
  // drag.start {drag, items, dirs, list, files, bytes}（owner→receiver）
  // drag.cancel {drag}（owner→receiver）/ drag.end {drag, result, where?}（receiver→owner）
  static readonly DRAG_START: string = 'drag.start';
  static readonly DRAG_CANCEL: string = 'drag.cancel';
  static readonly DRAG_END: string = 'drag.end';
  // hub 族（手机能力开关声明）：手机发 hub.set {what, on}，电脑端收到后写入自己的
  // settings.hub 并持久化（phonehub.js:135-141）。上游安卓 filesOn 默认 false，
  // 用户在手机 UI 打开 Files 开关才发 hub.set（Hub.kt:42,173）——电脑端 upload()
  // 门控 !settings.hub.files 静默拦截（phonehub.js:394），这就是「选完文件没然后」的根因。
  static readonly HUB_SET: string = 'hub.set';

  // 手机身份消息（#22）。常量值与 rawfile/shared/protocol.js:254,265,277-278 一致。
  static readonly PHONE_INFO: string = 'phone.info';
  // phone.mirror {open}：手机侧主动请求（protocol.js:265，phone→computer）——open true 让对端
  // 开镜像窗口（GT37 phoneview.js:69-72 收到即 openScreen()，绕过 UI 按钮的 adb 门控），false 关窗。
  static readonly PHONE_MIRROR: string = 'phone.mirror';
  static readonly PHONE_MIRROR_WANT: string = 'phone.mirror.want';
  static readonly PHONE_MIRROR_STATE: string = 'phone.mirror.state';
  // 远控输入（电脑→手机，#32）。权威格式 = twindesk-src/shared/phoneinput.js:8-12：
  //   {t:'phone.in', a:'m', x, y}          移动（PC 侧 30ms 节流）
  //   {t:'phone.in', a:'d'|'u', x, y}     左键按下/释放（仅左键，actionButton===1）
  //   {t:'phone.in', a:'s', x, y, h, v}   滚动（wheel steps，+ = 上/左）
  //   {t:'phone.in', a:'k', d:0|1, k, m}  按键（Android keycode；映射见 KeyCodes.ets）
  //   {t:'phone.in', a:'z', ...}           捏合（未实现，仅记日志）
  // 坐标空间 = 本机 PhoneShare.sendState 上报的 sw/sh（display.width/height，vp）。
  // 上游语义：手机侧自己应用这些输入（phoneinput.js:4-5 "TwinDesk on the phone applies
  // it itself"）；鸿蒙版无安卓 Accessibility，用 OH_Input 注入对应（td_input.cpp）。
  static readonly PHONE_IN: string = 'phone.in';
  // 手机输入声明族（#48 M3 路径 A 激活）。protocol.js:260-262：
  //   phone.input     phone→computer {on, via?:'adb'|'phone'}：本机能自行应用 phone.in
  //                   （桌面 PhoneBridge.phoneInput 收到 on:true 才置位，phone-bridge.js:91-93）；
  //   phone.input.ask computer→phone：桌面请求本机打开上述声明（phone-bridge.js:739）；
  //   phone.input.via computer→phone {via}：输入方式选择在桌面侧变了（phone-bridge.js:643）。
  // phone.pointer（protocol.js:257）：computer→phone {on, x?, y?}——桌面上方驱动本机的
  // 指针位置（安卓侧用它画虚拟指针；鸿蒙版无虚拟指针渲染，RemoteInput.onPointer 直接注入
  // 真实指针，偏差如实记录）。
  static readonly PHONE_INPUT: string = 'phone.input';
  static readonly PHONE_INPUT_ASK: string = 'phone.input.ask';
  static readonly PHONE_INPUT_VIA: string = 'phone.input.via';
  static readonly PHONE_POINTER: string = 'phone.pointer';
  // ===== #48 M3 KVM（鼠标键盘跨边缘共享）。类型字符串出处 = twindesk-src/shared/
  // protocol.js:113-143（KVM_LAYOUT…K_GESTURE 逐项核对）；语义出处 = windows/mesh/kvm.js
  // （_onTake :917 / kvm.release :104 / _inject :1025 / _linkLost :1180）。
  static readonly KVM_LAYOUT: string = 'kvm.layout';
  static readonly KVM_TAKE: string = 'kvm.take';
  static readonly KVM_ACCEPT: string = 'kvm.accept';
  static readonly KVM_REFUSE: string = 'kvm.refuse';
  static readonly KVM_RELEASE: string = 'kvm.release';
  static readonly KVM_HOME: string = 'kvm.home';
  static readonly KVM_LINK: string = 'kvm.link';
  static readonly KVM_LOCK: string = 'kvm.lock';
  static readonly KVM_DISPLAYS: string = 'kvm.displays';
  static readonly KVM_IDENTIFY: string = 'kvm.identify';
  static readonly KVM_CAPS: string = 'kvm.caps';
  static readonly KVM_NEXT: string = 'kvm.next';
  static readonly K_MOVE: string = 'k.mm';
  static readonly K_CROSSING_MODIFIERS: string = 'k.mod';
  static readonly K_DOWN: string = 'k.md';
  static readonly K_UP: string = 'k.mu';
  static readonly K_WHEEL: string = 'k.wh';
  static readonly K_KEY_DOWN: string = 'k.kd';
  static readonly K_KEY_UP: string = 'k.ku';
  static readonly K_GESTURE: string = 'k.ge';
}

// ===== kvm.refuse 的 why（protocol.js:468 REFUSE）=====
export const TD_REFUSE_NOT_ALLOWED: string = 'not_allowed';
export const TD_REFUSE_BUSY: string = 'busy';

// ===== hex / bytes / UTF-8 助手 =====

// 字节数组 -> 小写 hex 字符串。
export function tdBytesToHex(bytes: Uint8Array): string {
  let hex: string = '';
  for (let i: number = 0; i < bytes.length; i++) {
    hex += bytes[i].toString(16).padStart(2, '0');
  }
  return hex;
}

// hex 字符串 -> 字节数组。
export function tdHexToBytes(hex: string): Uint8Array {
  const clean: string = hex.replace(/[^0-9a-fA-F]/g, '');
  const len: number = Math.floor(clean.length / 2);
  const bytes: Uint8Array = new Uint8Array(len);
  for (let i: number = 0; i < len; i++) {
    bytes[i] = parseInt(clean.substring(i * 2, i * 2 + 2), 16);
  }
  return bytes;
}

// 字符串 -> UTF-8 字节（标准编码器，覆盖 ASCII 与多字节）。
export function tdUtf8Bytes(str: string): Uint8Array {
  const out: number[] = [];
  for (let i: number = 0; i < str.length; i++) {
    let code: number = str.codePointAt(i) as number;
    if (code > 0xFFFF) {
      i++; // 代理对占两个 code unit，跳过低半部分
    }
    if (code < 0x80) {
      out.push(code);
    } else if (code < 0x800) {
      out.push(0xC0 | (code >> 6), 0x80 | (code & 0x3F));
    } else if (code < 0x10000) {
      out.push(0xE0 | (code >> 12), 0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F));
    } else {
      out.push(0xF0 | (code >> 18), 0x80 | ((code >> 12) & 0x3F),
        0x80 | ((code >> 6) & 0x3F), 0x80 | (code & 0x3F));
    }
  }
  return new Uint8Array(out);
}

// 拼接多段字节。
export function tdConcatBytes(parts: Uint8Array[]): Uint8Array {
  let total: number = 0;
  for (let i: number = 0; i < parts.length; i++) {
    total += parts[i].length;
  }
  const all: Uint8Array = new Uint8Array(total);
  let off: number = 0;
  for (let i: number = 0; i < parts.length; i++) {
    all.set(parts[i], off);
    off += parts[i].length;
  }
  return all;
}

// ===== 加密助手（对齐原版 protocol.js 的 crypto 部分）=====

// SHA-256 -> 小写 hex。原版：nodeCrypto.createHash('sha256')。
export async function tdSha256Hex(data: Uint8Array): Promise<string> {
  const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
  const input: cryptoFramework.DataBlob = { data: data };
  await md.update(input);
  const result: cryptoFramework.DataBlob = await md.digest();
  return tdBytesToHex(result.data);
}

// 安全随机 hex。原版：nodeCrypto.randomBytes(bytes).toString('hex')。
export async function tdRandomHex(byteLen: number): Promise<string> {
  const random: cryptoFramework.Random = cryptoFramework.createRandom();
  const blob: cryptoFramework.DataBlob = await random.generateRandom(byteLen);
  return tdBytesToHex(blob.data);
}

// 指纹归一化："AB:CD:..." -> "abcd..."。原版 normFingerprint。
export function tdNormFingerprint(fp: string): string {
  return String(fp || '').replace(/:/g, '').toLowerCase();
}

// 配对提交：sha256(nonce 字节) 的 hex。原版 commitOf。
export async function tdCommitOf(nonceHex: string): Promise<string> {
  return tdSha256Hex(tdHexToBytes(nonceHex));
}

// 双端显示的 6 位配对码。
// 原版：sha256(SAS_LABEL || fp字节 || nw字节 || nm字节)，前 4 字节按 uint32 大端，对 1e6 取模，补足 6 位。
export async function tdSasCode(fp: string, nwHex: string, nmHex: string): Promise<string> {
  const parts: Uint8Array[] = [
    tdUtf8Bytes(TD_SAS_LABEL),
    tdHexToBytes(tdNormFingerprint(fp)),
    tdHexToBytes(nwHex),
    tdHexToBytes(nmHex),
  ];
  const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
  await md.update({ data: tdConcatBytes(parts) });
  const result: cryptoFramework.DataBlob = await md.digest();
  const h: Uint8Array = result.data;
  const u32: number = (((h[0] << 24) | (h[1] << 16) | (h[2] << 8) | h[3]) >>> 0);
  return String(u32 % 1000000).padStart(6, '0');
}

// 令牌与存储的 sha256 hex 哈希做恒定时间比较。原版 tokenMatches。
export async function tdTokenMatches(token: string, hashHex: string): Promise<boolean> {
  if (typeof token !== 'string' || typeof hashHex !== 'string') {
    return false;
  }
  const a: string = await tdSha256Hex(tdUtf8Bytes(token));
  const b: string = hashHex.toLowerCase();
  if (a.length !== b.length) {
    return false;
  }
  // 恒定时间比较：累积异或，不因提前短路泄露前缀。
  let diff: number = 0;
  for (let i: number = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

// 剪贴板文本是否可发送（UTF-8 体积上限）。原版 clipAllowed。
export function tdClipAllowed(text: string): boolean {
  return typeof text === 'string' && tdUtf8Bytes(text).length <= TD_CLIP_MAX_BYTES;
}