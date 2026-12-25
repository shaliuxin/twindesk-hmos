// TwinDesk 协议栈 —— 编排层。
// 对应原版 windows/main.js 的角色：装载身份 → 起发现层与链路 → 把状态推给渲染层
// （原版 buildState() + pushState()，此处推主控链路子集：device/found/discovery/link/pairing/paired/peer/addresses）。
// 桥接方法（pair/connectAddress/…）对应 windows/ipc.js 的同名 handler。
// 出处（MLA）：InukaAsith. "windows/main.js / windows/ipc.js". TwinDesk 源码仓库, github.com/InukaAsith/TwinDesk.

import { Context } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { connection } from '@kit.NetworkKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { TD_PORT, MsgType } from './Protocol';
import { TdDevice, tdLoadIdentity } from './Identity';
import { Discovery, TdFound, TdDiscoveryEvents } from './Discovery';
import { Link, TdPairOpts, TdSeen, TdPairing } from './Link';
import { LinkManager, TdManagerEvents } from './LinkManager';
import { TdClipSync } from './ClipSync';
import { TdScreenSync } from './ScreenSync';
import { MirrorProbe } from './MirrorProbe';
import { PhoneShare } from './PhoneShare';
import { RemoteInput } from './RemoteInput';
import { TdFiles } from './Files';
import { KvmInput } from './KvmInput';

const DOMAIN: number = 0xFF00;

export class TwinDeskCore {
  private ctx: Context | null = null;
  private device: TdDevice = new TdDevice();
  private discovery: Discovery = new Discovery();
  // #25 M2：多链路管理器（原版 windows/mesh/links.js LinkManager 的 ArkTS 移植）。
  private manager: LinkManager = new LinkManager();
  // 主链路（可变字段）：每次管理器事件刷新（this.link = manager.primaryLink()）。
  // 所有业务闭包经 this.link 读取，调用时求值 → 自动跟随选择变化。
  private link: Link = new Link();
  private clip: TdClipSync = new TdClipSync();
  private phone: PhoneShare = new PhoneShare();
  // #52 共享屏幕页页内设置（maxHeight/mbps/fps 等）：渲染层 setPcScreen 序列化传入，
  // 合并保存并作为 phone.mirror 管线编码器上限（PhoneShare.startPipeline 取 min）。
  private pcScreenCfg: Record<string, Object> = {};
  // #32-#34 远控输入：电脑侧镜像窗鼠标事件（phone.in）→ 本机 OH_Input 注入。
  private remote: RemoteInput = new RemoteInput();
  // #37-P2 文件接收（PC→手机）：file.offer/accept/chunk/end 闭环，落盘沙箱 Download/TwinDesk。
  private files: TdFiles = new TdFiles();
  // #48 M3 KVM 被驱动状态机：桌面鼠标移入本机区域 → kvm.take/accept → k.* 注入（KvmInput.ets）。
  private kvm: KvmInput = new KvmInput();
  // #30 修复：正在跑镜像的链路 id——只有这条链路断开才停管线（其它链路抖动不影响镜像）。
  private mirrorLinkId: string | null = null;
  private screen: TdScreenSync = new TdScreenSync();
  private onPushState: ((stateJson: string) => void) | null = null;
  // 收屏信令推送回调（Index.ets 注入：runJavaScript → __tdPushScreen）。null 时信令只记日志不推。
  private onPushScreen: ((msgJson: string) => void) | null = null;
  private pushTimerId: number = -1;
  private started: boolean = false;
  // #25 M2.5（mesh 设置页）：mesh 设置节（原版 settings.js:76 multi.mesh；mesh/ui-multi.js:80-84
  // 三开关据 s.mesh 回显）。默认值从原版：mesh 开启时 autoJoin/shareLogs/collectLogs 均 true。
  private meshOpts: Record<string, Object> = { 'autoJoin': true, 'shareLogs': true, 'collectLogs': true };
  // KVM 图跳过开关（原版 ipc.js:157 setMapSkip → layoutSync.setSkip；消费方为 M3 KVM，此处仅持久化+回显）。
  private mapSkipFlag: boolean = true;
  // #50 渲染层设置开关写入链路：桩 macshare-stub.js 的 setKvm/setKeys/setNet/setPhone 原为 no-op，
  // 鼠标/键盘标签所有开关「打不开」（点击后被心跳状态推回）。此处持有各设置节（默认值镜像桩 STATE），
  // 合并渲染层 partial → 持久化（preferences 'td_settings'）→ buildState 回显。
  // 键集镜像桩 macshare-stub.js 的 STATE（kvm/keys 全键）：__tdPushState 是整节替换，
  // 缺键会让渲染层读到 undefined（如 s.kvm.jumps / s.keys.modMap），故全键齐备。
  // 嵌套节（jumps/portalsByPeer/linkedBy/modMap）用 JSON.parse 构造：ArkTS 禁无类型对象字面量。
  private webKvm: Record<string, Object> = {
    'jumps': JSON.parse('{}') as Record<string, Object>, 'mouse': false, 'keyboard': false,
    'driveOther': true, 'beDriven': true, 'resistancePx': 120,
    'crossingModifier': '', 'stayFullscreen': false, 'portalsOn': false,
    'portalsByPeer': JSON.parse('{}') as Record<string, Object>, 'pcSide': '', 'along': '',
    'speed': 1, 'reverseScroll': false, 'linked': true,
    'linkedBy': JSON.parse('{}') as Record<string, Object>, 'gestures': true, 'shakeHome': false,
    'syncPads': false, 'ble': true, 'hotkeySwitch': false, 'shakeLevel': 'normal',
  };
  private webKeys: Record<string, Object> = {
    'swapCtrlCmd': true, 'hotkey': 'AltRight', 'lockKeys': 'Scrolllock',
    'emergencyKeys': 'Control+Alt+Command+Escape',
    'modMap': JSON.parse('{"on":false,"keys":{}}') as Record<string, Object>,
  };
  // net/phone 同样全键镜像桩 STATE：phone 节的 nearby 被渲染层 renderSidebar 直接 .map
  //（mesh/app.js:298），缺键即白屏；phone 的设置在 settings 子节（渲染层 setPhone 传平铺 partial，
  // 状态读 phone.settings.*，故合并写入 settings）。
  private webNet: Record<string, Object> = {
    'ble': true, 'blePc': false, 'bleWifiOff': true,
    'hotspots': JSON.parse('{}') as Record<string, Object>, 'tailscale': true, 'bleInput': false,
    'fallback': false, 'relay': JSON.parse('{"addr":"","key":""}') as Record<string, Object>, 'radio': 'on',
  };
  private webPhone: Record<string, Object> = {
    'nearby': JSON.parse('[]') as Array<Object>, 'assets': 0,
    'settings': JSON.parse('{"sound":false,"bitrateMbps":8,"maxSize":0,"wallpaper":true,"input":"adb","inputPicked":false,"mirror":"auto","soundVia":"auto","controls":"top","enterSends":true,"enterAll":false,"uhid":false,"arrowSwipe":false,"hover":true,"direct":false,"lowLatency":false}') as Record<string, Object>,
  };
  // #51 通知/音频/文件共享三节同样全键镜像桩 STATE：此前 setNotifs/setAudio/setFiles 为 no-op，
  // 三标签的开关「打不开」（点击无写入、无回显）。键集镜像 macshare-stub.js STATE 的
  // notifs/audio/files 节；__tdPushState 整节替换语义，缺键即渲染层读 undefined。
  // 注意 files 节：buildState 里与 Files.ets 运行时 view() 合并（设置键在前、运行时键覆盖同名）。
  private webNotifs: Record<string, Object> = {
    'send': false, 'receive': true, 'hideText': false, 'batteryAlerts': false,
    'muted': JSON.parse('[]') as Array<Object>, 'style': '', 'look': 'card', 'otpCopy': false,
    'takeAll': false,
    'quiet': JSON.parse('{"on":false,"from":"22:00","to":"07:00"}') as Record<string, Object>,
    'phoneApps': JSON.parse('{}') as Record<string, Object>,
    'fromApps': JSON.parse('{}') as Record<string, Object>,
    'history': JSON.parse('[]') as Array<Object>, 'apps': JSON.parse('[]') as Array<Object>,
  };
  private webAudio: Record<string, Object> = {
    'receive': false, 'volume': 1, 'send': false, 'muteLocal': false,
    'routes': JSON.parse('{}') as Record<string, Object>, 'sync': false, 'ownMode': 'system',
    'ownOuts': JSON.parse('[]') as Array<Object>, 'phoneMedia': false, 'phoneBt': false,
    'micSend': false, 'micReceive': false, 'micDevice': '', 'micOut': '', 'phoneBtDevice': '',
  };
  private webFiles: Record<string, Object> = {
    'dropToMac': false, 'shelf': false, 'clipReceived': false, 'outboxHours': 24, 'shareOn': false,
    'shareFolder': '', 'mountMac': false, 'mountFrom': 'all', 'acceptFromMac': false, 'edgeDrag': false,
    'shortcuts': false, 'copyKeys': 'Control+Alt+C', 'pasteKeys': 'Control+Alt+V', 'plain': false,
    'receivedFolder': '',
    'smb': JSON.parse('{}') as Record<string, Object>, 'incoming': JSON.parse('[]') as Array<Object>,
    'drag': JSON.parse('{}') as Record<string, Object>, 'clip': JSON.parse('{}') as Record<string, Object>,
  };

  // 初始化：加载身份、装载已存配对、起发现与链路。pushState 回调由 Index.ets 注入（runJavaScript）。
  async init(ctx: Context, pushState: ((stateJson: string) => void) | null): Promise<void> {
    this.ctx = ctx;
    this.onPushState = pushState;
    this.device = await tdLoadIdentity(ctx);
    this._loadMeshOpts();
    this._loadWebSettings();
    const discEvents: TdDiscoveryEvents = new TdDiscoveryEvents();
    discEvents.onChange = () => this.push();
    discEvents.onStatus = (on: boolean, err: string) => {
      hilog.info(DOMAIN, 'twindesk', `[core] discovery status: on=${on} err=${err}`);
      this.syncDiscoveryState(on, err);
    };
    discEvents.onInvite = (d: TdFound) => {
      hilog.info(DOMAIN, 'twindesk', `[core] invite from ${d.name} (${d.address})`);
      this.push();
    };
    // 剪贴板同步：发送经 Link 已认证路径；连接状态查 Link；变化触发状态重推。
    this.clip.init(ctx, this.device.id,
      (msg: Record<string, Object>): boolean => this.link.sendBusiness(msg),
      (): boolean => this.link.getStatus() === 'connected',
      (): void => this.push());
    // 手机分享侧（#22 控制面 / #30 视频管线）：phone.info 上报、phone.mirror.want 接收；
    // endpointFn 提供镜像 POST 目标（主链路对端地址/端口，与 MirrorProbe 同源）。
    this.phone.init((msg: Record<string, Object>): boolean => this.link.sendBusiness(msg),
      (): void => this.push(),
      (): TdPairing | null => this.link.pairedEndpoint());
    // 收屏信令路由（任务 #14）：sendFn 经 Link 已认证路径；pushRtc 把信令序列化后推给 web 渲染层
    //（Index.ets 注入 runJavaScript → __tdPushScreen → screen-viewer.js）。
    this.screen.init(
      (msg: Record<string, Object>): boolean => this.link.sendBusiness(msg),
      (): boolean => this.link.getStatus() === 'connected',
      (): void => this.push(),
      (msgJson: string): void => {
        if (this.onPushScreen) {
          // 契约：onPushScreen 收「完整 JS 语句」。裸 JSON 不是合法语句（{ 会被当块起始），
          // 用 JSON.stringify 把它转义成 JS 字符串字面量再包一层 __tdPushScreen 调用。
          this.onPushScreen('window.__tdPushScreen(' + JSON.stringify(msgJson) + ')');
        } else {
          hilog.debug(DOMAIN, 'twindesk', `[core] screen rtc (no push yet): ${msgJson.slice(0, 80)}`);
        }
      });
    // #37-P2 文件接收（PC→手机）：落盘根目录 = 应用沙箱 filesDir/Download/TwinDesk
    //（平台偏差：鸿蒙无 MediaStore.Downloads，见 Files.ets 头注释偏差 1）。
    this.files.init(
      (msg: Record<string, Object>): boolean => this.link.sendBusiness(msg),
      (): boolean => this.link.getStatus() === 'connected',
      (): void => this.push(),
      ctx.filesDir);
    // #25 M2：多链路管理器（原版 windows/mesh/links.js LinkManager 的 ArkTS 移植）。
    // 管理器事件 → 主链路刷新 + 状态推送；业务消息仅主链路路由（见 onMessage）。
    const mEvents: TdManagerEvents = new TdManagerEvents();
    mEvents.onChange = (): void => {
      this.link = this.manager.primaryLink();
      this.push();
    };
    mEvents.onWelcome = (id: string): void => {
      this.link = this.manager.primaryLink();
      hilog.info(DOMAIN, 'twindesk', `[core] session welcome (${id})`);
      this.clip.onWelcome(); // 原版 link.on('welcome') → clip.applySettings（发 clip.policy）
      this.screen.onWelcome(); // 收屏：重置 sentAccept/remote，重发 screen.policy（screen.js:47-54）
      this.files.onWelcome(); // #37-P2 文件：发 drag.policy {accept:true}（同上游 Files.kt:302-306）
      // #30 修复：身份按「刚 welcome 的这条链路」回送——只走主链路会让非主链路的电脑
      // 收不到 caps，「显示屏幕」按钮永远灰（2026-12-11 实撞：手机主链路是 GT37 时本机收不到）。
      const wl: Link | null = this.manager.get(id);
      this.phone.sendInfo(wl ? (m: Record<string, Object>): boolean => wl.sendBusiness(m) : undefined);
      // #37-P2 文件修复：声明 Files 能力（hub.set {what:'files', on:true}）。
      // 上游安卓 filesOn 默认 false，用户在手机 UI 打开开关才发 hub.set（Hub.kt:42,173）；
      // 电脑端 PhoneHub.upload() 门控 !settings.hub.files 时静默 return（phonehub.js:394），
      // 表现即「选完文件没然后」。鸿蒙版无手机侧开关 UI，连接即声明（等价于开关已打开）。
      if (wl) {
        const hubOk: boolean = wl.sendBusiness({ 't': MsgType.HUB_SET, 'what': 'files', 'on': true } as Record<string, Object>);
        hilog.info(DOMAIN, 'twindesk', `[core] hub.set files=true -> ${id} ok=${hubOk}`);
        // #48 M3 KVM 握手：声明本机可自行应用 phone.in（激活桌面路径 A——PhoneBridge
        // phone-bridge.js:91-93：收到 phone.input{on:true} 才置 phoneInput=true，
        // drives() 才为真，Kvm._drive 才走本地转译）。桌面若拒绝会回 phone.input.ask，
        // 本机在 onMessage 特判里幂等重发。
        const piOk: boolean = wl.sendBusiness({ 't': MsgType.PHONE_INPUT, 'on': true, 'via': 'phone' } as Record<string, Object>);
        hilog.info(DOMAIN, 'twindesk', `[core] phone.input{on:true} -> ${id} ok=${piOk}（KVM 路径 A 握手）`);
      }
      // 镜像探针 P2（#21）：welcome 后配对记录已就绪，用其地址/端口测 HTTPS POST 通道。
      // P4（#22 传输层）：TLSSocket + ca 证书固定测同端口（GT37 自签名证书已内嵌 MirrorProbe）。
      const pe = this.link.pairedEndpoint();
      if (pe) {
        MirrorProbe.probePost(pe.address, pe.port);
        MirrorProbe.probeTls(pe.address, pe.port);
      }
      this.push();
    };
    mEvents.onClosed = (id: string): void => {
      this.link = this.manager.primaryLink();
      hilog.info(DOMAIN, 'twindesk', `[core] link closed (${id})`);
      this.clip.onClosed();
      this.screen.onClosed(); // 收屏：停流、清 remote（screen.js:55-65）
      this.files.onClosed(); // #37-P2 文件：在收文件全部中止（删半截文件，同 Files.kt:309-318）
      this.kvm.onClosed(id); // #48 M3 KVM：驱动方链路断开 → 全释放回 home（等价上游 _onPeerDown→_linkLost，kvm.js:319-325）
      // #30 修复：手机分享按链路停——只有「跑镜像的那条链路」断开才停管线，
      // 其它链路抖动不影响正在运行的镜像（上游 PhoneMirror 同语义，但多链路下需区分）。
      if (this.mirrorLinkId === id) {
        this.mirrorLinkId = null;
        this.phone.onClosed();
      }
      this.push();
    };
    mEvents.onMessage = (id: string, msg: Record<string, Object>): void => {
      // #30 修复：镜像控制面按链路路由——want 可能来自任何已配对电脑（主链路可能是别的），
      // state 必须回在原链路上，否则桌面端 start() 超时（2026-12-11 实撞）。
      if (String(msg['t'] || '') === MsgType.PHONE_MIRROR_WANT) {
        const on: boolean = msg['on'] === true;
        if (on) {
          this.mirrorLinkId = id; // 记住镜像所在链路：只有它断开才停管线
        } else if (this.mirrorLinkId === id) {
          this.mirrorLinkId = null; // 本链路主动停止，清空记录
        }
        const wl: Link | null = this.manager.get(id);
        this.phone.onMirrorWant(msg, wl ? (m: Record<string, Object>): boolean => wl.sendBusiness(m) : undefined);
        return;
      }
      // #32-#34 远控：phone.in 输入注入是本机行为（OH_Input 作用于本地输入系统），
      // 与消息来自哪条链路无关——与 PHONE_MIRROR_WANT 同样在业务主链路门控**之前**
      // 特判（任何已配对电脑的镜像窗口都能控制本机，多链路下语义一致）。
      if (String(msg['t'] || '') === MsgType.PHONE_IN) {
        this.remote.handle(msg);
        return;
      }
      // #48 M3 KVM（被驱动侧）：kvm.* 握手与 k.* 输入族是本机行为（OH_Input 作用于本地
      // 输入系统），与消息来自哪条链路无关——同 PHONE_IN/PHONE_MIRROR_WANT 一样在业务
      // 主链路门控**之前**特判；应答必须回在来源链路上（kvm.accept/refuse 经来源链路）。
      // kvm.accept/refuse/next 是桌面→本机的下行回执/导航指令，本机不产生也不消费，
      // 不入清单（落默认日志）。
      const tk: string = String(msg['t'] || '');
      if (this._isKvmType(tk)) {
        const wl2: Link | null = this.manager.get(id);
        this.kvm.handle(tk, msg, id, wl2 ? (m: Record<string, Object>): boolean => wl2.sendBusiness(m) : null);
        return;
      }
      // #48 握手补充：桌面拒绝本机 phone.input 声明时发 phone.input.ask（phone-bridge.js:739）
      // ——本机重新声明一次（幂等）；phone.input.via 仅记录；phone.pointer 是电脑侧要求
      // 手机画虚拟指针/移动指针（protocol.js:264-265）——鸿蒙无虚拟指针渲染，直接注入
      // 真实指针（偏差记录于 RemoteInput.onPointer）。
      if (tk === MsgType.PHONE_INPUT_ASK) {
        const wl3: Link | null = this.manager.get(id);
        if (wl3) {
          const ok: boolean = wl3.sendBusiness({ 't': MsgType.PHONE_INPUT, 'on': true, 'via': 'phone' } as Record<string, Object>);
          hilog.info(DOMAIN, 'twindesk', `[core] phone.input.ask -> 重发 phone.input{on:true} ok=${ok}`);
        }
        return;
      }
      if (tk === MsgType.PHONE_POINTER) {
        this.remote.onPointer(msg);
        return;
      }
      // #37-P2 文件（2026-12-13 修复）：file.* 族按「任意已配对链路」路由——上游安卓 Core.kt:530-548
      // 把任意链路的 file.* 都交 Files，无「仅主链路」门控。移植版曾把非主链路电脑发来的
      // file.offer 全部丢弃（多设备配对下发送端常非主链路 → 双向无反应）；应答也必须回在
      // 来源链路上（Files.ets _sendVia），发送端才收得到 file.accept/file.done。
      const t0: string = String(msg['t'] || '');
      // 2026-12-14 修复（#42 实撞）：路由清单补 FILE_ACCEPT/FILE_DONE/FILE_REFUSE——这三个是
      // 发送方向的应答（PC 对手机 file.offer 的回执），原清单只有接收方向 7 种，file.accept
      // 落到业务主链路门控被丢，Files.onAccept 永不触发 → 泵不起、传输卡死。
      if (t0 === MsgType.FILE_OFFER || t0 === MsgType.FILE_CHUNK || t0 === MsgType.FILE_END ||
        t0 === MsgType.FILE_CANCEL || t0 === MsgType.FILE_PULL ||
        t0 === MsgType.FILE_ACCEPT || t0 === MsgType.FILE_DONE || t0 === MsgType.FILE_REFUSE ||
        t0 === MsgType.DRAG_START || t0 === MsgType.DRAG_CANCEL) {
        const wl: Link | null = this.manager.get(id);
        this.files.onMessage(t0, msg, wl ? (m: Record<string, Object>): boolean => wl.sendBusiness(m) : null);
        return;
      }
      // M2 范围决策：业务消息（clip/screen）仅经主（selected）链路路由；
      // 非主链路消息只记日志（每链路独立业务路由不在本期范围）。
      const pe: TdPairing | null = this.link.pairedEndpoint();
      if (!pe || pe.macId !== id) {
        hilog.debug(DOMAIN, 'twindesk', `[core] msg from non-primary ${id} t=${String(msg['t'] || '')} (logged)`);
        return;
      }
      // 已认证业务消息：按 t 分发（原版 link.on(T.CLIP, …) 的对应物）。
      const t: string = String(msg['t'] || '');
      if (t === MsgType.CLIP) {
        this.clip.onClip(msg);
      } else if (t === MsgType.CLIP_POLICY) {
        this.clip.onPolicy(msg);
      } else if (t === MsgType.CLIP_REQUEST) {
        this.clip.onRequest();
      } else if (t === MsgType.CLIP_QUEUE) {
        this.clip.onQueue(msg);
      } else if (t === MsgType.SCREEN_STATE) {
        this.screen.onState(msg);
      } else if (t === MsgType.STREAM_INFO || t === MsgType.STREAM_STOP) {
        this.screen.onStream(msg);
      } else if (t === MsgType.RTC_OFFER || t === MsgType.RTC_ICE || t === MsgType.RTC2_OFFER || t === MsgType.RTC2_ICE || t === MsgType.RTC2_STOP) {
        // WebRTC 信令：转发 web 渲染层播放。
        // 线上族随对端角色而变：GT37 是 host、对双向消息做 swapRole（peer.js:7,122），内部 rtc2.* 被转成
        // 线上 rtc.*，故手机（guest）实际收到 rtc.offer/rtc.ice；若对端是 Mac host（不做 swap）则是 rtc2.*。
        // 两族都收，渲染层按收到的 offer 族同族回送应答。
        this.screen.onRtc(msg);
      } else {
        hilog.debug(DOMAIN, 'twindesk', `[core] msg t=${t}`);
      }
    };
    // #25 M2：管理器 init —— 加载 pairings 列表（含旧单键迁移），每条目一 Link；
    // resolveAddress 回调全链路共用（按 macId 查发现层）。
    await this.manager.init(ctx, this.device, mEvents, (macId: string): TdSeen | null => {
      const d: TdFound | null = this.discovery.get(macId);
      if (!d) {
        return null;
      }
      const seen: TdSeen = new TdSeen();
      seen.address = d.address;
      seen.port = d.port;
      return seen;
    });
    this.link = this.manager.primaryLink();
    this.discovery.start(this.device.id, this.device.name, discEvents);
    this.started = true;
    hilog.info(DOMAIN, 'twindesk', `[core] ready: id=${this.device.id} name=${this.device.name}`);
    // 镜像探针 P1（#21）：只记录错误码，不真正录制，不打扰用户。
    MirrorProbe.probeCapture();
    // 镜像探针 P1b（#22）：startRecording 实测（录 2 秒看产帧）；若弹系统授权框，用户点允许即可。
    MirrorProbe.probeStart();
    this.push();
  }

  // 页面就绪后调用：全部链路按已存配对自动连（原版 LinkManager.start()：for each link.start()）。
  start(): void {
    if (!this.started) {
      return;
    }
    this.manager.start();
    this.link = this.manager.primaryLink();
    this.push();
  }

  // 页面销毁时收敛：停发现层、断全部链路、退订剪贴板监听、清推送定时器。
  stop(): void {
    this.started = false;
    this.discovery.stop();
    this.manager.close(); // #25 M2：全部链路断开（stoppedWhy='local'，不再重连）；存储保留
    this.link = this.manager.primaryLink();
    this.clip.stop();
    this.screen.stop();
    this.files.stop(); // #37-P2 文件：页面销毁时中止在收文件（同 Files.kt:309-318 断线语义）
    if (this.pushTimerId >= 0) {
      clearTimeout(this.pushTimerId);
      this.pushTimerId = -1;
    }
    this.onPushState = null;
    this.onPushScreen = null;
  }

  // #48 M3 KVM：onMessage 门控前特判的「KVM 族」清单（17 种）。
  // 类型字符串权威出处 = twindesk-src/shared/protocol.js:113-143；语义出处 =
  // windows/mesh/kvm.js（被驱动状态机）。kvm.accept / kvm.refuse / kvm.next 不入清单：
  // 它们是桌面侧的回执/导航指令，本机不产生也不消费（落默认日志）。
  private _isKvmType(t: string): boolean {
    return t === MsgType.KVM_LAYOUT || t === MsgType.KVM_TAKE || t === MsgType.KVM_RELEASE ||
      t === MsgType.KVM_HOME || t === MsgType.KVM_LINK || t === MsgType.KVM_LOCK ||
      t === MsgType.KVM_DISPLAYS || t === MsgType.KVM_IDENTIFY || t === MsgType.KVM_CAPS ||
      t === MsgType.K_MOVE || t === MsgType.K_CROSSING_MODIFIERS ||
      t === MsgType.K_DOWN || t === MsgType.K_UP || t === MsgType.K_WHEEL ||
      t === MsgType.K_KEY_DOWN || t === MsgType.K_KEY_UP || t === MsgType.K_GESTURE;
  }

  // ---- 桥接方法（对应 ipc.js handler）----

  // api.pair(target, via)：target = 发现层设备 id，或 "地址[:端口]"（同 ipc.js:51）。
  pair(target: string, via: string): void {
    const id: string = String(target || '').trim();
    if (!id) {
      return;
    }
    const found: TdFound | null = this.discovery.get(id);
    if (found) {
      this.discovery.clearInvite(found.id);
      if (found.os === 'android' || found.os === 'ios') {
        // 手机配对（connectPhoneDev）不在主控链路移植范围，如实不响应。
        hilog.info(DOMAIN, 'twindesk', '[core] pair: phone os, not in scope');
        return;
      }
      const opts: TdPairOpts = new TdPairOpts();
      opts.address = found.address;
      opts.port = found.port;
      opts.macName = found.name;
      opts.id = found.id;
      opts.route = (via && via === found.address) ? via : '';
      opts.fp = found.fp; // 信标指纹 = 主机证书指纹（同源同值，见 Link.ets 偏差 1）
      this.manager.startPairing(opts);
      return;
    }
    // 不是已知设备：按 "地址[:端口]" 处理。鸿蒙读不到 TLS 证书指纹，先单播探测学信标 fp。
    const m: RegExpExecArray | null = /^\s*([^\s:]+)(?::(\d{1,5}))?\s*$/.exec(id);
    if (!m) {
      return;
    }
    const addr: string = m[1];
    const port: number = m[2] ? Number(m[2]) : TD_PORT;
    if (port < 1 || port > 65535) {
      return;
    }
    if (m[2]) {
      this._pairByAddress(addr, port, '');
      return;
    }
    this.discovery.ask(addr).then((d: TdFound | null) => {
      if (d) {
        this._pairByAddress(d.address, d.port, d.fp);
      } else {
        this._pairByAddress(addr, TD_PORT, '');
      }
    }).catch(() => {
      this._pairByAddress(addr, TD_PORT, '');
    });
  }

  private _pairByAddress(address: string, port: number, fp: string): void {
    const opts: TdPairOpts = new TdPairOpts();
    opts.address = address;
    opts.port = port;
    opts.macName = address;
    opts.fp = fp;
    this.manager.startPairing(opts);
  }

  // api.connectAddress(text)（同 ipc.js:63）：先问谁在那（单播探测），有应答按其信标配对，
  // 无应答直接试 WSS——鸿蒙拿不到 TLS 指纹，无应答时无法算 SAS 码，Link 会如实失败。
  connectAddress(text: string): void {
    const m: RegExpExecArray | null = /^\s*([^\s:]+)(?::(\d{1,5}))?\s*$/.exec(String(text || ''));
    if (!m) {
      return;
    }
    const addr: string = m[1];
    if (m[2]) {
      this._pairByAddress(addr, Number(m[2]), '');
      return;
    }
    this.discovery.ask(addr).then((d: TdFound | null) => {
      if (d) {
        this._pairByAddress(d.address, d.port, d.fp);
      } else {
        this._pairByAddress(addr, TD_PORT, '');
      }
    }).catch(() => {
      this._pairByAddress(addr, TD_PORT, '');
    });
  }

  refreshFound(): void {
    this.discovery.refresh();
  }

  confirmCode(): void {
    this.manager.confirmCode();
  }

  cancelPair(): void {
    this.manager.cancelPair();
  }

  // 重连/Take over（原版 ipc connectAgain：对选中设备重拨）。
  connectAgain(): void {
    this.manager.primaryLink().connect(false);
  }

  // 主动断开（原版 ipc disconnect：断选中链路）。
  disconnect(): void {
    this.manager.primaryLink().disconnect();
  }

  // 忘记当前配对（windows 入口 Forget 按钮：忘记主链路对端）。
  forget(): void {
    const pe: TdPairing | null = this.manager.primaryLink().pairedEndpoint();
    if (pe) {
      this.manager.forget(pe.macId);
    }
  }

  // #25 M2（mesh 入口）：磁贴「使用此设备」= 原版 ipc setActivePeer → hub.select。
  setActivePeer(id: string): void {
    const ok: boolean = this.manager.select(String(id || '').slice(0, 64));
    hilog.info(DOMAIN, 'twindesk', `[core] setActivePeer ${id}: ${ok}`);
    this.push();
  }

  // #25 M2（mesh 入口）：磁贴 ×/右键 Forget = 原版 ipc forgetPeer → hub.forgetPeer。
  forgetPeer(id: string): void {
    this.manager.forget(String(id || '').slice(0, 64));
    this.push();
  }

  setRoute(address: string): void {
    this.manager.primaryLink().setRoute(address);
  }

  // ---- #25 M2.5（mesh 设置页，用户报「自动连接所有设备无法打开」）----

  // 加载 mesh 设置节（preferences 'td_mesh'；缺省用默认值，幂等）。
  private _loadMeshOpts(): void {
    if (!this.ctx) {
      return;
    }
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: 'td_mesh' });
      const raw: string = store.getSync('mesh', '') as string;
      if (raw) {
        const m: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
        if (typeof m['autoJoin'] === 'boolean') {
          this.meshOpts['autoJoin'] = m['autoJoin'];
        }
        if (typeof m['shareLogs'] === 'boolean') {
          this.meshOpts['shareLogs'] = m['shareLogs'];
        }
        if (typeof m['collectLogs'] === 'boolean') {
          this.meshOpts['collectLogs'] = m['collectLogs'];
        }
      }
      this.mapSkipFlag = store.getSync('mapSkip', true) as boolean;
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_loadMeshOpts: ${(e as Error).message}`);
    }
  }

  // api.setMesh(partial)（原版 ipc.js:491 setMesh → change('mesh', partial, applyMesh)）：
  // 合并已知键 → 持久化 → 推送（渲染层开关据 s.mesh 回显，即「自动连接所有设备」能打开的关键）。
  setMeshOpts(json: string): void {
    try {
      const m: Record<string, Object> = JSON.parse(String(json || '{}')) as Record<string, Object>;
      let changed = false;
      if (typeof m['autoJoin'] === 'boolean') {
        this.meshOpts['autoJoin'] = m['autoJoin'];
        changed = true;
      }
      if (typeof m['shareLogs'] === 'boolean') {
        this.meshOpts['shareLogs'] = m['shareLogs'];
        changed = true;
      }
      if (typeof m['collectLogs'] === 'boolean') {
        this.meshOpts['collectLogs'] = m['collectLogs'];
        changed = true;
      }
      if (this.ctx) {
        const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: 'td_mesh' });
        store.putSync('mesh', JSON.stringify(this.meshOpts));
        store.flush();
      }
      hilog.info(DOMAIN, 'twindesk', `[core] setMesh changed=${changed} autoJoin=${this.meshOpts['autoJoin']}`);
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `setMeshOpts: ${(e as Error).message}`);
    }
    this.push();
  }

  // api.setMapSkip(on)（原版 ipc.js:157 setMapSkip → layoutSync.setSkip）：持久化开关 + 推送；
  // 消费方（KVM 图边缘穿越）为 M3，此处如实持久化并经 layout.map.skip 回显。
  setMapSkipFlag(on: boolean): void {
    this.mapSkipFlag = on;
    try {
      if (this.ctx) {
        const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: 'td_mesh' });
        store.putSync('mapSkip', on);
        store.flush();
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `setMapSkipFlag: ${(e as Error).message}`);
    }
    hilog.info(DOMAIN, 'twindesk', `[core] setMapSkip ${on}`);
    this.push();
  }

  // ---- #50 渲染层设置开关写入链路（鼠标/键盘标签「打不开」的修复）----

  // 加载已存设置节（preferences 'td_settings'；幂等，缺省用字段默认值）。
  private _loadWebSettings(): void {
    if (!this.ctx) {
      return;
    }
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: 'td_settings' });
      this._mergeSection(this.webKvm, store.getSync('kvm', '') as string);
      this._mergeSection(this.webKeys, store.getSync('keys', '') as string);
      this._mergeSection(this.webNet, store.getSync('net', '') as string);
      this._mergeSection(this.webPhone, store.getSync('phone', '') as string);
      this._mergeSection(this.webNotifs, store.getSync('notifs', '') as string);
      this._mergeSection(this.webAudio, store.getSync('audio', '') as string);
      this._mergeSection(this.webFiles, store.getSync('files', '') as string);
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_loadWebSettings: ${(e as Error).message}`);
    }
  }

  // 把 JSON partial 的标量/嵌套值合并进节对象（渲染层只传它改过的键）。
  private _mergeSection(cur: Record<string, Object>, json: string): void {
    if (!json) {
      return;
    }
    try {
      const m: Record<string, Object> = JSON.parse(json) as Record<string, Object>;
      for (const k of Object.keys(m)) {
        const v: Object | null = m[k];
        if (v !== undefined && v !== null) {
          cur[k] = v;
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_mergeSection: ${(e as Error).message}`);
    }
  }

  private _persistSection(name: string, section: Record<string, Object>): void {
    try {
      if (this.ctx) {
        const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: 'td_settings' });
        store.putSync(name, JSON.stringify(section));
        store.flush();
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_persistSection ${name}: ${(e as Error).message}`);
    }
  }

  // 渲染层 api.setKvm(partial)（原版 ipc.js change('kvm',…)）：合并 → 持久化 → 推送回显。
  setKvmOpts(json: string): void {
    this._mergeSection(this.webKvm, json);
    this._persistSection('kvm', this.webKvm);
    hilog.info(DOMAIN, 'twindesk', `[core] setKvm ${json}`);
    this.push();
  }

  // 渲染层 api.setKeys(partial)（hotkey / swapCtrlCmd 等）。
  setKeysOpts(json: string): void {
    this._mergeSection(this.webKeys, json);
    this._persistSection('keys', this.webKeys);
    hilog.info(DOMAIN, 'twindesk', `[core] setKeys ${json}`);
    this.push();
  }

  // 渲染层 api.setNet(partial)（bleInput）。
  setNetOpts(json: string): void {
    this._mergeSection(this.webNet, json);
    this._persistSection('net', this.webNet);
    hilog.info(DOMAIN, 'twindesk', `[core] setNet ${json}`);
    this.push();
  }

  // #51 渲染层 api.setNotifs(partial)（通知标签：send/receive/hideText/batteryAlerts 等）。
  setNotifsOpts(json: string): void {
    this._mergeSection(this.webNotifs, json);
    this._persistSection('notifs', this.webNotifs);
    hilog.info(DOMAIN, 'twindesk', `[core] setNotifs ${json}`);
    this.push();
  }

  // #51 渲染层 api.setAudio(partial)（音频标签：receive/send/volume/muteLocal 等）。
  setAudioOpts(json: string): void {
    this._mergeSection(this.webAudio, json);
    this._persistSection('audio', this.webAudio);
    hilog.info(DOMAIN, 'twindesk', `[core] setAudio ${json}`);
    this.push();
  }

  // #51 渲染层 api.setFiles(partial) / api.setShareOn(on)（文件共享标签）。
  // setShareOn 在桩里归一化为 {shareOn:bool} 走同一入口（原版 ipc.js:328 smb.setShareOn）。
  setFilesOpts(json: string): void {
    this._mergeSection(this.webFiles, json);
    this._persistSection('files', this.webFiles);
    hilog.info(DOMAIN, 'twindesk', `[core] setFiles ${json}`);
    this.push();
  }

  // 渲染层 api.setPhone(partial)（手机输入方式 input 等）。渲染层传平铺 partial
  //（{input, inputPicked} 等），状态读 phone.settings.*，故同名键写入 settings 子节，
  // settings 没有的键（如 bridge）才落顶层。
  setPhoneOpts(json: string): void {
    try {
      const m: Record<string, Object> = JSON.parse(json || '{}') as Record<string, Object>;
      const st = this.webPhone['settings'] as Record<string, Object>;
      const stKeys: string[] = Object.keys(st);
      for (const k of Object.keys(m)) {
        const v: Object | null = m[k];
        if (v === null || v === undefined) {
          continue;
        }
        if (stKeys.includes(k)) {
          st[k] = v;
        } else {
          this.webPhone[k] = v;
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `setPhoneOpts parse: ${(e as Error).message}`);
    }
    this._persistSection('phone', this.webPhone);
    hilog.info(DOMAIN, 'twindesk', `[core] setPhone ${json}`);
    this.push();
  }

  // api.setClipboard(partial)（同 ipc.js:159）：更新剪贴板同步设置并应用。
  // 渲染层传 JSON 字符串（对象字面量经 javaScriptProxy 传参类型不可控，统一走 JSON）。
  setClipboard(json: string): void {
    let partial: Record<string, Object> = {};
    try {
      const m: Object = JSON.parse(json || '{}') as Object;
      if (m && typeof m === 'object') {
        partial = m as Record<string, Object>;
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `setClipboard parse: ${(e as Error).message}`);
    }
    this.clip.applySettings(partial);
  }

  // api.copyHistory(index)（同 ipc.js:160）/ api.clearHistory()（ipc.js:166）。
  copyHistory(index: number): void {
    this.clip.copyHistory(Number(index));
  }

  clearHistory(): void {
    this.clip.clearHistory();
  }

  // 'switch' 模式：页面显示/隐藏时发送/索取（ClipSync 偏差 4）。
  syncClipboardOnShow(): void {
    this.clip.syncOnShow();
  }

  syncClipboardOnHide(): void {
    this.clip.syncOnHide();
  }

  // ---- PasteButton 兜底（偏差 2：不声明 READ_PASTEBOARD，发送方向靠安全控件）----

  // 是否需要亮出 PasteButton（Index.ets 条件渲染判据）：
  // 读取被权限管控 + 同步开启 + 链路已连接，三者同时成立才有意义。
  clipNeedsPasteButton(): boolean {
    return this.clip.isReadPermBlocked() && this.clip.isEnabled()
      && this.link.getStatus() === 'connected';
  }

  // PasteButton 点击授权成功（PasteButtonOnClickResult.SUCCESS）后由 Index.ets 调用：
  // 在临时免权窗口内读剪贴板并按正常规则发送。
  pasteClipboardButton(): void {
    this.clip.pasteButtonRead();
  }

  // ---------- 任务 #14：WebRTC 收屏（观看侧） ----------
  // web 侧（screen-viewer.js / macshare-stub.js）经 javaScriptProxy 调到这里。
  // openMonitor（=screen.js 的 watching 意图）：请求观看对端屏幕 → screen.open()
  openMonitor(): void {
    this.screen.open();
  }

  // remoteScreen（=monitor.js 工具条 {share,mode}）：回传控制意图 → screen.control()
  remoteScreen(json: string): void {
    try {
      const o = JSON.parse(json) as Record<string, Object>;
      const share = o['share'] === true;
      const mode = (typeof o['mode'] === 'string') ? (o['mode'] as string) : 'auto';
      this.screen.control(share, mode);
    } catch (e) {
      hilog.error(0x1402, 'TwinDesk', 'remoteScreen 解析失败: %{public}s', String(e));
    }
  }

  // setMonitor（=monitor.js 的音量/暂停等局部更新）：按字段路由到 web 收屏层
  // （screen-viewer.js 暴露的是 setAudio / setPacing，没有 setMonitor，这里做分发）。
  setMonitor(json: string): void {
    try {
      const o = JSON.parse(json) as Record<string, Object>;
      let audioJs: string | null = null;
      let pacingJs: string | null = null;
      const has = (k: string): boolean => o[k] !== undefined;
      if (has('volume') || has('mute') || has('on')) {
        const a: string[] = [];
        if (has('on')) { a.push('on: ' + String(o['on'])); }
        if (has('volume')) { a.push('volume: ' + Number(o['volume'])); }
        if (has('mute')) { a.push('on: ' + (o['mute'] === true ? 'false' : 'true')); }
        audioJs = '{' + a.join(', ') + '}';
      }
      if (has('pacing') || has('framegen')) {
        const p: string[] = [];
        if (has('pacing')) { p.push('pacing: ' + String(o['pacing'])); }
        if (has('framegen')) { p.push('framegen: ' + (o['framegen'] === true)); }
        pacingJs = '{' + p.join(', ') + '}';
      }
      if (audioJs !== null) {
        this.pushToWeb('window.__tdScreen && window.__tdScreen.setAudio && window.__tdScreen.setAudio(' + audioJs + ')');
      }
      if (pacingJs !== null) {
        this.pushToWeb('window.__tdScreen && window.__tdScreen.setPacing && window.__tdScreen.setPacing(' + pacingJs + ')');
      }
    } catch (e) {
      hilog.error(0x1402, 'TwinDesk', 'setMonitor 解析失败: %{public}s', String(e));
    }
  }

  // screenRtc（=screen-viewer.js 工具条动作 / 本地 RTCPeerConnection 事件回传）
  screenRtc(json: string): void {
    this.screen.onViewerRtc(json);
  }

  // 远控输入（screen-viewer.js 输入捕获层）：in.* 白名单校验后经主链路发往被控端。
  // 被控端桌面版 pcscreen.js 订阅 RemoteInput.TYPES 并经 helper 注入 OS 输入（上游 remote-input.js）。
  // #53 诊断：统计各类型收发，1s 节流日志（定位「只能看不能控」断点）。
  private inStats: Map<string, number> = new Map();
  private inLastLogMs: number = 0;
  remoteInput(json: string): void {
    const IN_TYPES: string[] = ['in.mm', 'in.md', 'in.mu', 'in.wh', 'in.kd', 'in.ku', 'in.tc'];
    let t: string = '';
    try {
      const o = JSON.parse(json) as Record<string, Object>;
      const tv = o['t'];
      t = (typeof tv === 'string') ? (tv as string) : '';
    } catch (e) {
      hilog.warn(0xFF00, 'twindesk', '[#53] remoteInput 解析失败: %{public}s', String(e));
      return;
    }
    if (IN_TYPES.indexOf(t) < 0) {
      hilog.debug(0xFF00, 'twindesk', '[#53] remoteInput 非白名单类型丢弃: %{public}s', t);
      return;
    }
    const o2 = JSON.parse(json) as Record<string, Object>;
    // #53 诊断（对端实锤）：in.* 的去向 = primaryLink 的配对记录。「看屏幕」与「发输入」
    // 共用同一条主链路（screen.init 的 sendFn 与 remoteInput 都走 this.link），所以
    // 「能看到这台电脑的画面」本身就蕴含「in.* 发往同一对端」。这里把对端 macId/名称打
    // 出来直接验证：peer=本机(31b1c067…) → 鸿蒙端无误、断点在桌面门控；peer=别的对端 → 才是鸿蒙 bug。
    const pe: TdPairing | null = this.link.pairedEndpoint();
    const peerId: string = pe ? pe.macId : '(兜底链路/无配对)';
    const peerName: string = pe ? pe.macName : '';
    const ok: boolean = this.link.sendBusiness(o2);
    const n: number = (this.inStats.get(t) || 0) + 1;
    this.inStats.set(t, n);
    const now: number = Date.now();
    if (now - this.inLastLogMs >= 1000) {
      this.inLastLogMs = now;
      const parts: string[] = [];
      this.inStats.forEach((v: number, k: string) => { parts.push(k + '=' + v); });
      hilog.info(0xFF00, 'twindesk',
        '[#53] in.* → peer=%{public}s(%{public}s) 统计: %{public}s lastOk=%{public}s',
        peerId, peerName, parts.join(' '), String(ok));
    }
  }

  // api.phoneScreen(open)（#22 手机镜像触发）：本机作为手机侧主动发 phone.mirror {open}，
  // 请 GT37 开/关镜像窗口（上游 PhoneInfo.kt:439；GT37 端 phoneview.js:69-72）。
  // 与桌面版「Show Phone Screen」按钮语义对应，但走手机→对端的消息而非本机 IPC。
  phoneScreen(open: boolean): void {
    this.phone.sendOpen(open === true);
  }

  // #52 共享屏幕页页内设置：渲染层 macshare-stub setPcScreen(partial) 序列化传入，
  // 合并进 pcScreenCfg 并关联 phone.mirror 管线（编码器上限见 PhoneShare.startPipeline）。
  // 持久化由渲染层 localStorage 承担（启动时恢复并回桥 tdPcScreenCfg）。
  setPcScreenCfg(json: string): void {
    let partial: Record<string, Object> = {};
    try {
      partial = JSON.parse(json) as Record<string, Object>;
    } catch (e) {
      return;
    }
    for (const k of Object.keys(partial)) {
      this.pcScreenCfg[k] = partial[k];
    }
    this.phone.cfg = this.pcScreenCfg;
  }

  // 调试触发（tdAction=mirrorKill）：破坏镜像 key 制造 403，真机验证自愈路径。
  debugKillMirrorKey(): void {
    this.phone.debugKillKey();
  }

  // setScreenPush：Index.ets 注入「向 web 推任意 JS」的回调（runJavaScript 封装）
  setScreenPush(cb: ((js: string) => void) | null): void {
    this.onPushScreen = cb;
  }

  // 向 web 执行一段 JS（注入式推送的统一出口）
  private pushToWeb(js: string): void {
    if (this.onPushScreen !== null) {
      this.onPushScreen(js);
    }
  }

  // api.copyText(text)（同 ipc.js:83）：写系统剪贴板。
  copyText(text: string): void {
    try {
      const s: string = String(text || '');
      if (s && s.length < 1000) {
        pasteboard.getSystemPasteboard().setData(pasteboard.createPlainTextData(s));
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `copyText: ${(e as Error).message}`);
    }
  }

  // 文件发送（手机→PC，2026-12-13）：UI 经 DocumentViewPicker 选中文件后把 URI 交这里。
  // 发送方向走主链路（sendFn = this.link.sendBusiness），file.offer→accept→chunk→end→done。
  filesSend(uris: string[]): void {
    const ok: boolean = this.files.pickAndSend(uris || []);
    hilog.info(DOMAIN, 'twindesk', `[core] filesSend: ${uris ? uris.length : 0} uri -> ${ok}`);
    this.push();
  }

  // 已收列表第 index 项的沙箱路径（「导出/另存为」用；越界返回 ''）。
  receivedFilePathAt(index: number): string {
    return this.files.receivedPathAt(index);
  }

  // ---- 状态推送 ----

  // 本机链路地址（原版 main.js ownAddresses 的对应物）。权限 ohos.permission.GET_NETWORK_INFO
  // 已声明（module.json5:43）。IPv4 优先排前；查询失败如实返回空数组（UI 显示「无网络」）。
  private localAddresses(): string[] {
    try {
      const net: connection.NetHandle = connection.getDefaultNetSync();
      const props: connection.ConnectionProperties = connection.getConnectionPropertiesSync(net);
      const addrs: string[] = [];
      const links: connection.LinkAddress[] = (props && props.linkAddresses) || [];
      for (const la of links) {
        const na: connection.NetAddress | null = la ? la.address : null;
        if (na && typeof na.address === 'string' && na.address) {
          addrs.push(na.address);
        }
      }
      // IPv4（含 '.'）排前；对端多为 IPv4 LAN，原版首条即它。
      addrs.sort((a: string, b: string): number => (b.indexOf('.') >= 0 ? 1 : 0) - (a.indexOf('.') >= 0 ? 1 : 0));
      hilog.info(DOMAIN, 'twindesk', `[core] localAddresses: ${addrs.join(', ') || '(none)'}`);
      return addrs;
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `localAddresses: ${(e as Error).message}`);
      return [];
    }
  }

  // 状态推送给渲染层（30ms 合并，避免信标tick风暴）。原版每次 change 都 push，此处仅做节流。
  push(): void {
    if (!this.onPushState) {
      return;
    }
    if (this.pushTimerId >= 0) {
      return; // 已有待发的推送
    }
    this.pushTimerId = setTimeout(() => {
      this.pushTimerId = -1;
      try {
        const json: string = JSON.stringify(this.buildState());
        this.onPushState!(json);
      } catch (e) {
        hilog.warn(DOMAIN, 'twindesk', `push: ${(e as Error).message}`);
      }
    }, 30);
  }

  // 状态对象（原版 buildState 的主控链路子集；字段名与渲染层读取处逐一对应）。
  // 值类型用 Object | null：peer 未配对时要如实为 null（渲染层 s.peer && 判空）。
  buildState(): Record<string, Object | null> {
    const out: Record<string, Object | null> = this.link.snapshot();
    const foundList: TdFound[] = this.discovery.list();
    const foundRecs: Object[] = [];
    for (const d of foundList) {
      const rec: Record<string, Object> = {
        'id': d.id, 'name': d.name, 'os': d.os, 'address': d.address,
        'port': d.port, 'fp': d.fp, 'invited': d.invited,
      };
      foundRecs.push(rec);
    }
    out['found'] = foundRecs;
    // 剪贴板节（原版 main.js:1477：{...settings.clipboard, ...clip.view}；渲染层 ui-clipboard.js
    // 读 enabled/send/receive/mode/maxKB/historySize/queue/queueLatest/peerAccepts/lastSkip/queued/history）。
    out['clipboard'] = this.clip.view();
    // 手机镜像节（#22）：{want} —— 渲染层 FAB 触发入口据此显示开/关语义（stub macshare-stub.js 尾部）。
    out['phoneMirror'] = this.phone.view();
    // 收屏节（原版 main.js:1469：stream: {...screen.state, remote, watching}；渲染层 ui-receive.js
    // 读 state/remote/watching/name/width/height）。
    out['stream'] = this.screen.view();
    // 文件节（#37-P2）：{receivedList:[{name,size,path,at,ok}], active:[{name,size,got}], dir,
    // offers, chunks, received:<文件夹路径>}。手机界面「文件」页据此渲染在收进度与已收列表；
    // 协议出处 shared/protocol.js:161-167 + android/Files.kt:263-440。
    // #51：渲染层文件共享标签还读 s.files 的**设置键**（dropToMac/acceptFromMac/mountMac/shareOn/
    // shortcuts/edgeDrag/plain/clipReceived，ui-files.js:16/35/40/44/76/83/86/88），原 view() 只有
    // 运行时键 → 开关回显全 undefined（「打不开」同类）。此处设置键在前、运行时 view() 覆盖同名
    // （incoming/drag/smb/clip 以运行时为准），整节齐备。
    // 键名冲突修复（2026-12-25）：上游 main.js:1697 的 files.received 是**当前生效的接收文件夹
    // 路径字符串**（shared/received.js:24 receivedDir()），渲染层 ui-general.js:241-243（通用→启动
    // 「接收的文件」行）与 ui-hub.js:33,48 直接当路径显示；此前 view() 把已收文件数组放在同名键，
    // String(数组) → 该行显示「[object Object]」。数组改名 receivedList（PhoneHome.ets 改读），
    // received 在此按 receivedDir 语义注入：用户选的 receivedFolder 是非空绝对路径且目录现存
    // → 用之；否则兜底 rootDir（= 上游 app.getPath('downloads') 的鸿蒙对应物，沙箱
    // Download/TwinDesk）。「更改…」按钮（chooseReceivedFolder）目前是桩（macshare-stub.js:168），
    // receivedFolder 实际恒空 → 显示 rootDir，与上游「未另选文件夹时显示下载目录」一致。
    const filesView: Record<string, Object> = this.files.view();
    const filesMerged: Record<string, Object> = JSON.parse('{}') as Record<string, Object>;
    for (const fk of Object.keys(this.webFiles)) {
      filesMerged[fk] = this.webFiles[fk];
    }
    for (const vk of Object.keys(filesView)) {
      filesMerged[vk] = filesView[vk];
    }
    const chosenFolder: string = typeof this.webFiles['receivedFolder'] === 'string'
      ? (this.webFiles['receivedFolder'] as string) : '';
    filesMerged['received'] = (chosenFolder && chosenFolder.startsWith('/') && this.files.isDirPath(chosenFolder))
      ? chosenFolder : this.files.receivedRootDir();
    out['files'] = filesMerged;
    const discRec: Record<string, Object> = {
      'on': this.discoveryIsOn(),
      'error': this.discoveryError(),
    };
    out['discovery'] = discRec;
    const devRec: Record<string, Object> = { 'id': this.device.id, 'name': this.device.name };
    out['device'] = devRec;
    // 本机地址（原版 ownAddresses 列各网卡地址；连接页/概览页 self 行显示 addresses[0]，
    // 空则「无网络」——ui-overview.js:281。用户报「本机显示无网络」即此处空数组所致）：
    // 鸿蒙经 net.connection 取默认网络的 linkAddresses，IPv4 优先。
    out['addresses'] = this.localAddresses();
    // peer（原版 peerView 的主控子集）：已配对即对端是主机。
    const paired: Object | null | undefined = out['paired'];
    if (paired) {
      const pr: Record<string, Object> = paired as Record<string, Object>;
      const peerRec: Record<string, Object> = {
        'os': pr['os'], 'name': pr['macName'], 'id': pr['macId'], 'role': 'host',
      };
      out['peer'] = peerRec;
    } else {
      out['peer'] = null;
    }
    // #52 共享屏幕页主开关/目标行回显：本形态下「共享本机屏幕」== phone.mirror 管线。
    // mode 为权威值（开=mirror）；targets 单行镜像对端；vdd 未装 → Extend 灰（形态限制，如实）。
    const pmView: Record<string, Object> = this.phone.view();
    const mirrorOn: boolean = pmView['want'] === true;
    const pcv: Record<string, Object> = {};
    for (const pk of Object.keys(this.pcScreenCfg)) {
      pcv[pk] = this.pcScreenCfg[pk];
    }
    pcv['mode'] = mirrorOn ? 'mirror' : 'off';
    const peerNow: Object | null | undefined = out['peer'];
    const trow: Record<string, Object> = {
      'id': peerNow ? (peerNow as Record<string, Object>)['id'] : '',
      'name': peerNow ? (peerNow as Record<string, Object>)['name'] : '',
      'mode': 'mirror', 'monitor': '', 'busy': false, 'error': '',
    };
    const tlist: Object[] = [];
    if (mirrorOn) { tlist.push(trow); }
    pcv['targets'] = tlist;
    const mrow: Record<string, Object> = { 'id': this.device.id, 'label': this.device.name + ' (main)', 'primary': true };
    pcv['monitors'] = [mrow];
    const vddRec: Record<string, Object> = { 'checked': true, 'installed': false };
    pcv['vdd'] = vddRec;
    out['pcScreen'] = pcv;
    // #25 M2：配对进行中取管理器的 pairLink（多链路时配对链路与主链路可能不同；
    // snapshot 的 pairing 恒 null——桩 __tdPushState 是 Object.assign 合并语义，必须显式覆盖）。
    out['pairing'] = this.manager.pairState();
    // peers 列表（恒为数组，可能为空；mesh 入口 sidebar-model.buildTiles 消费）。
    out['peers'] = this.manager.peers() as Object[];
    // session（原版 hub 语义：选中设备 {role,id,name,os}，无选中为 null；mesh/app.js:152 判空）。
    out['session'] = this._selectedSession(out['peers'] as Object[]);
    // #25 M2.5：mesh 设置节（mesh/ui-multi.js:80-84 三开关据此回显；原版 settings.js:76 multi.mesh）。
    out['mesh'] = this.meshOpts;
    // #50：设置节进状态推送，渲染层开关/滑块据 s.kvm/s.keys/s.net/s.phone 回显（打不开的修复）。
    // 桩 __tdPushState 是 Object.assign 整节合并，故此处必须给全节而非增量。
    out['kvm'] = this.webKvm;
    out['keys'] = this.webKeys;
    out['net'] = this.webNet;
    out['phone'] = this.webPhone;
    // #51：通知/音频节进状态推送（ui-notifs.js 读 s.notifs.*，ui-audio.js 读 s.audio.*）。
    out['notifs'] = this.webNotifs;
    out['audio'] = this.webAudio;
    // #50：kvmState 运行时节——渲染层 ui-kit cursorLock/inputStatus 读 s.kvmState.locked/mode/linked
    // （光标锁定开关的回显源）。KvmInput.view() 给运行时状态；本地锁定意图（setKvm {locked}）
    // 覆盖 locked 使开关回显跟随；helper 兜底（桩原节仅 {helper:''}，整节替换需补齐）。
    const kvState: Record<string, Object> = this.kvm.view();
    kvState['helper'] = '';
    if (this.webKvm['locked'] !== undefined) {
      kvState['locked'] = this.webKvm['locked'];
    }
    out['kvmState'] = kvState;
    // #25 M2.5：最小 layout 节——KVM 显示器图属 M3 范围，monitors 暂为空数组（如实不造坐标）；
    // 提供 skip（跳过未连接开关经 ui-monitor-map drawLayout 回显）与 arranged=false（隐藏「重新排列」），
    // 使 mesh/ui-multi.js drawLayout 不早退、设置页 Layout 卡片正常渲染。
    const worldRec: Record<string, Object> = {};
    const reachRec: Record<string, Object> = {};
    const mapRec: Record<string, Object> = {
      'monitors': [] as Object[], 'world': worldRec, 'skip': this.mapSkipFlag, 'arranged': false,
    };
    const layoutRec: Record<string, Object> = { 'map': mapRec, 'reach': reachRec };
    out['layout'] = layoutRec;
    return out;
  }

  // session 节：peers 里 selected && connected 的那条 → {role,id,name,os}；无 → null。
  private _selectedSession(peers: Object[]): Record<string, Object | null> | null {
    for (const p of peers) {
      if (p && typeof p === 'object') {
        const rec: Record<string, Object> = p as Record<string, Object>;
        if (rec['selected'] === true && rec['connected'] === true) {
          const s: Record<string, Object> = {
            'role': rec['role'], 'id': rec['id'], 'name': rec['name'], 'os': rec['os'],
          };
          return s;
        }
      }
    }
    return null;
  }

  private discOn: boolean = false;
  private discErr: string = '';

  // 发现层状态读取（Discovery 内部字段私有，此处经事件同步；简单起见直接查询）。
  private discoveryIsOn(): boolean {
    return this.discOn;
  }

  private discoveryError(): string {
    return this.discErr;
  }

  // Discovery 状态变化时由 core 同步（见 init 中 onStatus）。状态进了 buildState，需重推。
  syncDiscoveryState(on: boolean, error: string): void {
    this.discOn = on;
    this.discErr = error;
    this.push();
  }
}