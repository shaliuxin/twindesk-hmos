// TwinDesk — 手机分享侧（#22 控制面 / #30 视频管线）。
// 上游对照（只读参考）：TwinDesk/android/.../PhoneInfo.kt:115-131（sendInfo 字段）、
// Mirror.kt（want 处理、scrcpy 包格式、背压与单一长 POST 语义）。
// 桌面接收侧权威：twindesk-src/shared/nativescreen.js（PATH='/twindesk/mirror'、
// HEADER='x-twindesk-mirror'、_stream 解析器 per-request 无状态 → 连续短命 POST 可行）。
//
// #30 视频管线架构（2026-12-08 定稿）：
//   C++ libtdmirror.so（OH_AVScreenCapture ENCODED_STREAM → H.264 直通 → scrcpy 包 → base64 队列）
//   → ArkTS 250ms 轮询 tdMirrorPoll() → base64 解码 → HTTPS POST https://addr:port/twindesk/mirror
//   （header x-twindesk-mirror: key；remoteValidation:'skip' 对应 ws 的 skipServerCertVerification，
//   同一自签会话语义）。每个 POST 体以 session packet 开头（桌面解析器幂等），帧流跨 POST 无缝。
//
// 与安卓的偏差（如实记录）：
//   1) 传输用连续短命 POST 而非单一长 POST（@ohos.net.http 无流式 body；解析器无状态使其可行）；
//   2) sync:true（要关键帧）无法从应用层强制 OH 截屏服务出 IDR——只记日志，靠编码器自身 IDR 周期；
//   3) caps 仍为 ['mirror.native']（GT37 门控判 mirrorVia==='native'，phonemodes.js:37）。
import { hilog } from '@kit.PerformanceAnalysisKit';
import { deviceInfo, BusinessError } from '@kit.BasicServicesKit';
import batteryInfo from '@ohos.batteryInfo';
import display from '@ohos.display';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { MsgType } from './Protocol';
import { TdPairing } from './Link';
import { tdMirrorStart, tdMirrorStop, tdMirrorPoll, tdMirrorState } from 'libtdmirror.so';

const DOMAIN: number = 0xFF00;
const TAG: string = 'twindesk';

export type TdSendFn = (msg: Record<string, Object>) => boolean;
export type TdEndpointFn = () => TdPairing | null;

export class PhoneShare {
  // #52 共享屏幕页页内设置（maxHeight/mbps/fps）：TwinDeskCore.setPcScreenCfg 写入，
  // startPipeline 以它与 viewer 请求取 min 作上限（0/缺省=不设上限）。
  cfg: Record<string, Object> = {};
  private sendFn: TdSendFn | null = null;
  // #30 修复：最近一次 phone.mirror.want 所在链路的回发函数（state 必须回在原链路上）。
  private stateSend: TdSendFn | null = null;
  private endpointFn: TdEndpointFn | null = null;
  private lastInfo: string = '';
  // 最近一次 want（控制面状态；视频管线由本类接管）。
  private wantOn: boolean = false;
  private stateCb: (() => void) | null = null;
  // 竞态兜底（#30）：调试触发（aa start --ps tdAction）可能早于 core.init 的异步装配完成，
  // 此时 sendFn 为 null，sendOpen 不能静默丢弃——暂存意图，init 就位后（含链路未就绪时）自动重放。
  private pendingOpen: boolean | null = null;

  // ---- #30 视频管线状态 ----
  private mirrorKey: string = '';
  private pipelineRunning: boolean = false;
  private postBusy: boolean = false;          // 前一 POST 未完成不发下一个（顺序背压）
  private postTimerId: number = -1;
  private postFailStreak: number = 0;
  private postedFrames: number = 0;
  private postedBytes: number = 0;
  // 2026-12-14 用户实撞「PC 点显示窗口→黑屏+手机已停止共享」死循环的修复字段：
  // lastPostCode：最近一次 POST 响应码（-1 哨兵=尚无响应/网络异常），403 快路径判据；
  // healCount：连续自愈计数——每次「放弃管线→强制 PC 重建窗口」+1，流恢复正常（首帧 200）清零，
  //   上限 2 次防「PC 侧真坏了」时无限重建刷屏。
  private lastPostCode: number = -1;
  private healCount: number = 0;
  private outW: number = 0;                   // 实际编码尺寸（session packet 上报值）
  private outH: number = 0;
  // #32-#34 远控：本机屏幕尺寸（display.width/height，vp 空间）。经 phone.mirror.state
  // 的 sw/sh 上报给 PC 端 NativeScreen（twindesk-src/shared/nativescreen.js:115）→
  // _at(:193-198) 把镜像窗画布坐标线性映射到该空间 → phone.in 的 x,y 即本机屏幕坐标。
  // 发 0 会让 PC 端回退用画面尺寸（maxSize 缩放时坐标空间错位），故必须填真实值。
  private dispW: number = 0;
  private dispH: number = 0;
  private httpReq: http.HttpRequest | null = null;
  private b64: util.Base64Helper = new util.Base64Helper();

  init(sendFn: TdSendFn, stateCb?: (() => void), endpointFn?: TdEndpointFn): void {
    this.sendFn = sendFn;
    this.stateCb = stateCb ?? null;
    this.endpointFn = endpointFn ?? null;
    this.flushPendingOpen();
  }

  // 重放暂存的 phone.mirror 意图：sendFn 就位后链路可能仍在重连（sendBusiness 返回 false），
  // 故 500ms 一拍重试，直到发出成功或 30s 超时（30 拍）。
  private flushPendingOpen(): void {
    if (this.pendingOpen === null || !this.sendFn) {
      return;
    }
    const want = this.pendingOpen;
    let tries = 0;
    const tick = (): void => {
      tries++;
      if (!this.sendFn) {
        return; // init 被再次调用/复位：放弃本轮
      }
      const ok: boolean = this.sendFn({ 't': MsgType.PHONE_MIRROR, 'open': want } as Record<string, Object>);
      hilog.info(DOMAIN, TAG, `[phone] replay t=phone.mirror: open=${want} ok=${ok} (try ${tries})`);
      if (ok) {
        this.pendingOpen = null;
        return;
      }
      if (tries < 30) {
        setTimeout(tick, 500);
      } else {
        hilog.error(DOMAIN, TAG, '[phone] replay phone.mirror 超时（链路 30s 未就绪），丢弃');
        this.pendingOpen = null;
      }
    };
    tick();
  }

  // 渲染层状态节（TwinDeskCore.buildState 的 phoneMirror 子节）。
  view(): Record<string, Object> {
    const rec: Record<string, Object> = {
      'want': this.wantOn,
      'running': this.pipelineRunning,
      'frames': this.postedFrames,
      'bytes': this.postedBytes,
    };
    return rec;
  }

  // phone.info：与上游 PhoneInfo.sendInfo 字段对齐（无 wallpaper/colors 真实来源，发空）。
  // over（#30 修复）：多链路下按「刚 welcome 的那条链路」回送身份——默认主链路会让非主链路的
  // 电脑（如 NovaStudio）永远收不到 caps，「显示屏幕」按钮因此永远灰（2026-12-11 实撞）。
  sendInfo(over?: TdSendFn): void {
    const send: TdSendFn | null = over ?? this.sendFn;
    if (!send) {
      return;
    }
    let battery: number = -1;
    let charging: boolean = false;
    try {
      battery = batteryInfo.batterySOC; // 0-100（d.ts:35）
      // BatteryChargeState 枚举（d.ts:146-179）：NONE=0, ENABLE=1, DISABLE=2, FULL=3；充着电=1 或 3。
      charging = batteryInfo.chargingStatus === 1 || batteryInfo.chargingStatus === 3;
    } catch (e) {
      hilog.info(DOMAIN, TAG, `[phone] batteryInfo unavailable: ${(e as Error).message}`);
    }
    let dw: number = 0;
    let dh: number = 0;
    let dpi: number = 0;
    try {
      const d = display.getDefaultDisplaySync();
      dw = d.width;
      dh = d.height;
      dpi = d.densityDPI;
    } catch (e) {
      hilog.info(DOMAIN, TAG, `[phone] display unavailable: ${(e as Error).message}`);
    }
    const msg: Record<string, Object> = {
      't': MsgType.PHONE_INFO,
      'model': deviceInfo.productModel,
      'maker': deviceInfo.brand,
      'release': deviceInfo.osFullName,
      'sdk': deviceInfo.sdkApiVersion, // d.ts:369（上游安卓此字段是 Build.VERSION.SDK_INT，语义对应 API 版本）
      'battery': battery,
      'charging': charging,
      'colors': [] as Object[],
      'display': { 'w': dw, 'h': dh, 'rot': 0, 'dpi': dpi } as Record<string, number>,
      'app': '3.4.1-hmos', // 与 AppScope versionName 同步（移植版版本体系跟随上游）
      'caps': ['mirror.native'] as string[],
    };
    const ok: boolean = send(msg);
    hilog.info(DOMAIN, TAG, `[phone] send t=phone.info: ok=${ok} model=${deviceInfo.productModel} caps=mirror.native`);
    this.lastInfo = JSON.stringify(msg);
  }

  // phone.mirror {open}（手机→GT37）：手机侧主动触发（上游 PhoneInfo.kt:439 showOnComputer）。
  // open true → GT37 phoneview.js:69-72 调 openScreen()（绕过 UI「Show Phone Screen」按钮的 adb 门控，
  // 该按钮在 adb 未就绪时 disabled，鸿蒙无安卓无线调试配对码永远点不亮）；open false → 关 GT37 镜像窗。
  // openScreen() 随后经 caps 判 mirrorVia==='native'（phonemodes.js:37），回发 phone.mirror.want。
  sendOpen(open: boolean): void {
    if (!this.sendFn) {
      // 竞态兜底：core.init 尚未完成异步装配（调试触发早于 init 回调装配时实测发生）。
      // 暂存意图并记日志，init() 就位后自动重放——不再静默丢弃。
      this.pendingOpen = open;
      hilog.warn(DOMAIN, TAG, `[phone] sendOpen(${open}) 早于 init：暂存待重放`);
      return;
    }
    const msg: Record<string, Object> = {
      't': MsgType.PHONE_MIRROR,
      'open': open,
    };
    const ok: boolean = this.sendFn(msg);
    hilog.info(DOMAIN, TAG, `[phone] send t=phone.mirror: open=${open} ok=${ok}`);
    if (!ok) {
      this.pendingOpen = open; // 链路未就绪（sendBusiness false）：同样暂存重放
    }
  }

  // phone.mirror.want（桌面→手机）：{on:true, key, maxSize, bitrate, fps} 开始 / {on:true, sync:true} 要关键帧 /
  // {on:false, key} 停止（rawfile protocol.js:277）。
  // reply（#30 修复）：state 必须回在「发来 want 的那条链路」上——多链路下主链路可能是别的电脑，
  // 默认 sendFn 会把 state 发错对象，桌面端 start() 等不到 state 就超时（2026-12-11 实撞）。
  onMirrorWant(msg: Record<string, Object>, reply?: TdSendFn): void {
    const on: boolean = msg['on'] === true;
    const sync: boolean = msg['sync'] === true;
    const key: string = String(msg['key'] || '');
    const maxSize: number = Number(msg['maxSize']) || 0;
    const bitrate: number = Number(msg['bitrate']) || 0;
    const fps: number = Number(msg['fps']) || 0;
    const wasWant = this.wantOn;
    this.wantOn = on;
    this.stateSend = reply ?? null; // #30：后续 state（含管线错误路径）都回在这条链路上
    hilog.info(DOMAIN, TAG,
      `[phone] rx t=phone.mirror.want: on=${on} sync=${sync} key=${key ? key.slice(0, 8) + '…' : '-'} ` +
      `maxSize=${maxSize} bitrate=${bitrate} fps=${fps}`);

    if (on && sync && !wasWant) {
      // 桌面要关键帧刷新：应用层无法强制 OH 截屏服务出 IDR（偏差 2），靠编码器周期。
      hilog.warn(DOMAIN, TAG, '[phone] want sync:true — 无法从应用层强制关键帧（OH 截屏服务控制 IDR 周期）');
    }

    if (on && !sync) {
      this.startPipeline(key, maxSize, bitrate, fps);
    } else if (!on) {
      this.stopPipeline('want on=false');
    }
    if (this.stateCb) {
      this.stateCb();
    }
    this.sendState(on, key, undefined, reply);
  }

  // ---- #30 视频管线 ----

  private startPipeline(key: string, maxSize: number, bitrate: number, fps: number): void {
    // #52：共享屏幕页页内设置作上限（maxHeight/mbps/fps）：与 viewer 请求取 min；0/缺省=不设上限。
    const cfg: Record<string, Object> = this.cfg;
    const capMax: number = Number(cfg['maxHeight']) || 0;
    const capMbps: number = Number(cfg['mbps']) || 0;
    const capFps: number = Number(cfg['fps']) || 0;
    if (capMax > 0 && (maxSize <= 0 || maxSize > capMax)) { maxSize = capMax; }
    // 单位对齐：页内 mbps 设置是 Mbps，want 的 bitrate 是 bps（实撞 8000000=8Mbps）→ 换算后比较。
    if (capMbps > 0 && (bitrate <= 0 || bitrate > capMbps * 1000000)) { bitrate = capMbps * 1000000; }
    if (capFps > 0 && (fps <= 0 || fps > capFps)) { fps = capFps; }
    if (capMax > 0 || capMbps > 0 || capFps > 0) {
      hilog.info(DOMAIN, TAG, `[mirror] 页内设置上限生效: maxSize=${maxSize} bitrate=${bitrate} fps=${fps}`);
    }
    if (this.pipelineRunning) {
      if (key && key !== this.mirrorKey) {
        hilog.warn(DOMAIN, TAG, '[mirror] want key 变化但管线已在跑：先停再起');
        this.stopPipeline('key change');
      } else {
        hilog.info(DOMAIN, TAG, '[mirror] 管线已在运行，忽略重复 want');
        return;
      }
    }
    if (!key) {
      hilog.error(DOMAIN, TAG, '[mirror] want 无 key，无法建立 POST 通道');
      this.sendState(false, '', 'no mirror key');
      return;
    }
    this.mirrorKey = key;
    this.postFailStreak = 0;
    this.postedFrames = 0;
    this.postedBytes = 0;

    // 编码尺寸：display 物理尺寸，maxSize>0 时按长边缩放（保 aspect，取偶数）。
    let w: number = 0;
    let h: number = 0;
    try {
      const d = display.getDefaultDisplaySync();
      w = d.width;
      h = d.height;
      this.dispW = w;  // #32-#34：原始屏幕尺寸（未经 maxSize 缩放），供 sendState 上报 sw/sh
      this.dispH = h;
    } catch (e) {
      hilog.error(DOMAIN, TAG, `[mirror] display unavailable: ${(e as Error).message}`);
    }
    if (w <= 0 || h <= 0) {
      w = 720;
      h = 1280;
    }
    if (maxSize > 0) {
      const longSide: number = Math.max(w, h);
      if (longSide > maxSize) {
        const scale: number = maxSize / longSide;
        w = Math.max(2, Math.round(w * scale / 2) * 2);
        h = Math.max(2, Math.round(h * scale / 2) * 2);
      }
    }
    this.outW = w;
    this.outH = h;

    const resultJson: string = tdMirrorStart(w, h, bitrate, fps);
    let ok: boolean = false;
    try {
      const r = JSON.parse(resultJson) as Record<string, Object>;
      ok = r['ok'] === true;
      hilog.info(DOMAIN, TAG, `[mirror] tdMirrorStart → ${resultJson}`);
    } catch (e) {
      hilog.error(DOMAIN, TAG, `[mirror] tdMirrorStart 返回解析失败: ${resultJson}`);
    }
    if (!ok) {
      this.sendState(false, key, 'pipeline start failed');
      return;
    }
    this.pipelineRunning = true;
    // 轮询：250ms 一拍（与安卓单一长 POST 的持续写出等价；顺序背压由 postBusy 保证）。
    this.postTimerId = setInterval(() => {
      this.pollTick();
    }, 250);
    hilog.info(DOMAIN, TAG, `[mirror] 管线启动: ${w}x${h} bitrate=${bitrate} fps=${fps} → POST https://<peer>/twindesk/mirror`);
  }

  private stopPipeline(reason: string): void {
    if (this.postTimerId >= 0) {
      clearInterval(this.postTimerId);
      this.postTimerId = -1;
    }
    const was = this.pipelineRunning;
    this.pipelineRunning = false;
    this.postBusy = false;
    this.mirrorKey = '';
    if (was) {
      try {
        tdMirrorStop();
      } catch (e) {
        hilog.error(DOMAIN, TAG, `[mirror] tdMirrorStop 异常: ${(e as Error).message}`);
      }
      hilog.info(DOMAIN, TAG, `[mirror] 管线停止: ${reason}（共发 ${this.postedFrames} 帧 / ${this.postedBytes} 字节）`);
    }
    this.postedFrames = 0;
    this.postedBytes = 0;
  }

  private pollTick(): void {
    if (!this.pipelineRunning || this.postBusy) {
      return;
    }
    let payload: string = '';
    try {
      payload = tdMirrorPoll();
    } catch (e) {
      hilog.error(DOMAIN, TAG, `[mirror] tdMirrorPoll 异常: ${(e as Error).message}`);
      this.stopPipeline('poll error');
      return;
    }
    if (!payload) {
      return;
    }
    const ep: TdPairing | null = this.endpointFn ? this.endpointFn() : null;
    if (!ep || !ep.address) {
      // 无对端地址可发：停管线（连接断开语义由 onClosed 兜底）。
      hilog.warn(DOMAIN, TAG, '[mirror] 无对端地址，停止管线');
      this.stopPipeline('no endpoint');
      return;
    }
    this.postBusy = true;
    this.postOne(ep.address, ep.port, payload).then((okPost: boolean) => {
      this.postBusy = false;
      if (!okPost) {
        this.postFailStreak++;
        // 2026-12-14 死循环修复：403（PC 侧本会话已死/键失效）连 3 次即放弃——不必等 40 次 10s；
        // 其余失败仍走 40 次常规阈值。两条放弃路径都进 giveUpAndHeal：强制 PC 重建窗口+会话。
        const giveUp403: boolean = this.lastPostCode === 403 && this.postFailStreak >= 3;
        if (giveUp403 || this.postFailStreak >= 40) {
          hilog.error(DOMAIN, TAG, `[mirror] 放弃管线: streak=${this.postFailStreak} lastCode=${this.lastPostCode} → 自愈重建`);
          this.giveUpAndHeal(this.mirrorKey, giveUp403 ? 'computer refused the picture' : 'post failures');
        }
      } else {
        this.postFailStreak = 0;
      }
    }).catch((e: Error) => {
      this.postBusy = false;
      hilog.warn(DOMAIN, TAG, `[mirror] post 异常: ${e.message}`);
    });
  }

  private async postOne(address: string, port: number, payloadB64: string): Promise<boolean> {
    try {
      if (!this.httpReq) {
        this.httpReq = http.createHttp();
      }
      const bytes: Uint8Array = this.b64.decodeSync(payloadB64);
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.POST,
        header: { 'x-twindesk-mirror': this.mirrorKey, 'Content-Type': 'application/octet-stream' } as Record<string, string>,
        extraData: bytes.buffer as ArrayBuffer,
        connectTimeout: 3000,
        readTimeout: 8000,
        // 'skip' 跳过 CA 校验（API 18+）：对应 ws 的 skipServerCertVerification（Link.ets:519），
        // 同一自签会话语义（GT37 会话证书）。
        remoteValidation: 'skip',
      };
      const url: string = 'https://' + address + ':' + String(port) + '/twindesk/mirror';
      const resp: http.HttpResponse = await this.httpReq.request(url, options);
      const code: number = resp.responseCode;
      this.lastPostCode = code;
      if (code === 200) {
        this.postedFrames++;
        this.postedBytes += bytes.length;
        if (this.postedFrames === 1) {
          this.healCount = 0; // 流恢复正常（新一管线首帧 200）：自愈计数清零
        }
        if (this.postedFrames % 100 === 1) {
          hilog.info(DOMAIN, TAG, `[mirror] POST ok #${this.postedFrames}（${this.postedBytes} 字节累计）state=${tdMirrorState()}`);
        }
        return true;
      }
      hilog.warn(DOMAIN, TAG, `[mirror] POST 非 200: ${code}`);
      return false;
    } catch (e) {
      const err = e as Error;
      this.lastPostCode = -1; // 网络层异常（无响应码）：403 快路径不计数
      if (this.postFailStreak < 3) {
        hilog.warn(DOMAIN, TAG, `[mirror] POST 失败: ${err.message} (code=${(err as BusinessError).code ?? '-'})`);
      }
      return false;
    }
  }

  // 调试触发（tdAction=mirrorKill，2026-12-14）：破坏在跑管线的 key → PC 侧 live.get 必落空
  // → 403 → 验证「403 快路径 → giveUpAndHeal → PC 窗口/会话重建」全链路（真机可脚本化复现用户死循环）。
  debugKillKey(): void {
    if (!this.pipelineRunning) {
      hilog.warn(DOMAIN, TAG, '[mirror] debugKillKey: 管线未在跑，忽略');
      return;
    }
    this.mirrorKey = 'deadbeef00000000';
    hilog.warn(DOMAIN, TAG, '[mirror] debugKillKey: key 已破坏 → 期望 403×3 → 自愈重建');
  }

  // 自愈重建（2026-12-14 用户实撞死循环的修复）：
  //   故障链：PC 侧 NativeScreen 会话死亡（120s 超时 / 手机应用重启后旧会话残留）但镜像窗口不销毁
  //   （phoneview.js s.on('closed') 只发状态不关窗）→ 手机管线拿旧 key POST 被 403 → 放弃 →
  //   用户再点「显示窗口」→ phoneview.js openScreen():220-221 view 存在即提前返回（show+focus 僵尸窗）
  //   → 永不重建、永不发新 want → 「点了还是黑屏」。
  //   手机侧破环：open=false（PC 关闭所有镜像窗 → win.on('closed') → session.stop 清会话）
  //   → 1s → open=true（PC openScreen 无 view → 新建窗口+新会话+新 key → 新 want → 手机重启管线）。
  //   healCount 上限 2：PC 侧真坏（连重建都不回应）时不无限刷屏；流恢复（首帧 200）时清零。
  private giveUpAndHeal(deadKey: string, reason: string): void {
    this.stopPipeline(reason);
    this.sendState(false, deadKey, reason); // 带真实 key：桌面端按 key 路由（nativescreen.js:250）
    if (this.healCount >= 2) {
      hilog.error(DOMAIN, TAG, `[mirror] 自愈次数已达上限（${this.healCount}），不再重建——请用户重新触发镜像`);
      return;
    }
    this.healCount++;
    hilog.warn(DOMAIN, TAG, `[mirror] 自愈重建 #${this.healCount}：sendOpen(false) → 1s → sendOpen(true)`);
    this.sendOpen(false);
    setTimeout(() => {
      this.sendOpen(true);
    }, 1000);
  }

  // phone.mirror.state（手机→桌面）：{on, error, w, h, key}。桌面端据此显示镜像状态。
  // send（#30 修复）：缺省走 stateSend（最近一次 want 所在链路）→ sendFn（主链路）。
  private sendState(on: boolean, key: string, error?: string, send?: TdSendFn): void {
    const s: TdSendFn | null = send ?? this.stateSend ?? this.sendFn;
    if (!s) {
      return;
    }
    const state: Record<string, Object> = {
      't': MsgType.PHONE_MIRROR_STATE,
      'on': on,
      'error': error ?? '',
      // #43（2026-12-14 实撞）：系统「允许使用你的屏幕？」隐私弹窗在每次启动捕获时都弹
      //（HPR-W72/API 26 实测，与安卓 MediaProjection 同类的平台行为）。用户点 PC 侧
      //「显示手机屏幕」时盯着电脑，不会注意到手机上的弹窗 → 零帧 → PC 窗口纯黑。
      // waiting:true → 桌面端 nativescreen.js state() 发 'waiting' 事件 → phoneview.js:599
      // 在镜像窗显示「Tap Start on the phone to share its screen」横幅，引导用户看手机点
      //「允许」；首帧到达后横幅自动清除（phoneview-renderer.js:127）。
      'waiting': on ? true : false,
      'w': on ? this.outW : 0,
      'h': on ? this.outH : 0,
      // #32-#34 远控：本机屏幕尺寸（sw/sh）——PC 端 NativeScreen 据此建立 phone.in
      // 坐标空间（nativescreen.js:115 → _at 映射分母）。0 会让 PC 回退用画面尺寸。
      'sw': on ? this.dispW : 0,
      'sh': on ? this.dispH : 0,
      'key': key,
    };
    const ok: boolean = s(state);
    hilog.info(DOMAIN, TAG, `[phone] send t=phone.mirror.state: ok=${ok} on=${on} err=${error ?? ''}`);
  }

  // 连接关闭时复位（上游 PhoneMirror 同语义：断开即视为停止）。
  onClosed(): void {
    this.wantOn = false;
    this.lastInfo = '';
    this.stopPipeline('connection closed');
    if (this.stateCb) {
      this.stateCb();
    }
  }
}