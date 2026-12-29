import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { emitter } from '@kit.BasicServicesKit';
import { TD_DEBUG_EVENT } from '../twdesk/DebugAction';
import { promptAction } from '@kit.ArkUI';
import { window } from '@kit.ArkUI';
import { preferences } from '@kit.ArkData';
import { TwinDeskCore } from '../twdesk/TwinDeskCore';
// #37-P0：设备形态检测（craft form_factor.rs 规则）+ 手机端界面骨架。
import { WidthClass, widthClassOf } from '../twdesk/FormFactor';
import { PhoneHome, PhoneActions } from '../twdesk/PhoneHome';
// #37-P2 文件方向（手机→PC 发送 + 已收导出）：DocumentViewPicker 选文件 / 另存为，fileIo 复制字节。
import { picker, fileIo } from '@kit.CoreFileKit';

const DOMAIN: number = 0xFF00;

// 默认加载打包进 rawfile 的原版 TwinDesk 桌面客户端渲染层（windows/app.html，即用户指定的
// 电脑端完整界面）。官方要求：本地资源用 $rawfile protocol（见 web.d.ts WebOptions.src 注释
// "use the $rawfile or resource protocol"），让 ArkWeb 自己解析成合法内部 URL；直接传
// 'rawfile://...' 字符串会被判为无效 URL(-302)。
// 桌面渲染层依赖 Electron 原生桥 window.macshare（preload-app.js 注入）。ArkWeb 无主进程，
// 由 windows/macshare-stub.js 提供全部方法的桩：界面 1:1 渲染，原生功能（KVM/收屏/ADB 等）为空操作。
//
// 多设备模式入口（#25 M1）：桌面版 main.js:104 `if (require('./multi').on()) return void require('./mesh/main.js');`
// = 启动时读 multi.json 决定渲染入口；multi.js set() = store.write + app.relaunch + app.quit。
// 移植版对应：preferences('td_multi').on 决定 Web 入口（windows/app.html ↔ mesh/app.html），
// tdSetMulti 持久化 + 切入口，ForEach 换键重建 Web 组件（= 等效 app.relaunch）。

@Entry
@Component
struct Index {
  private controller: webview.WebviewController = new webview.WebviewController();
  private core: TwinDeskCore = new TwinDeskCore();
  @State ready: boolean = false;
  // 剪贴板读取被权限管控时（module.json5 不声明 READ_PASTEBOARD，见 ClipSync 偏差 2）
  // 亮出 PasteButton 安全控件兜底发送方向；状态随每次 push 刷新。
  @State clipFallback: boolean = false;
  // 多设备模式入口（#25 M1）：启动时从 preferences('td_multi') 读取，决定 Web 装载哪个 HTML。
  // webSeq 与 entryHtml 一起构成 ForEach 键：每次 tdSetMulti 递增，强制 Web 组件销毁重建。
  @State entryHtml: string = 'windows/app.html';
  @State webSeq: number = 0;
  // #37-P0 形态路由：Compact（phone 恒 Compact；2in1 窗口 <600vp）→ 手机端界面 PhoneHome；
  // 其余（Medium/Expanded）→ 现有桌面 Web 界面。规则出处：FormFactor.ets 头注释。
  @State compact: boolean = false;
  @State formWidthVp: number = 0;
  @State formClass: string = '';
  // 手机端界面的状态 JSON（TwinDeskCore.buildState 序列化；桌面分支不用，走 runJavaScript）。
  @State coreState: string = '';
  private formWatcher: window.Window | null = null;
  // #37-P1：手机端界面的动作集（绑定 TwinDeskCore 桥接方法，见 bindPhoneActions）。
  private phoneActions: PhoneActions = new PhoneActions();
  // #37-P2 收屏观看：手机形态下点「收屏观看」→ 临时切桌面 UI（forceDesktop）播放
  // 对端分享（screen-viewer.js WebRTC）；覆盖层关闭（stream.watching true→false）
  // 自动切回手机界面。2in1 宽窗口形态本来就走桌面 UI，不受影响。
  @State forceDesktop: boolean = false;
  private pendingWatchScreen: boolean = false;  // 等 Web 页加载完（onPageEnd）再开收屏覆盖层
  private watchReturnArmed: boolean = false;    // 已武装「覆盖层关闭即返回手机界面」
  private watchWasWatching: boolean = false;    // 对端已开始分享（stream.state=on）
  private watchFallbackTimer: number = -1;      // 对端迟迟不分享时的回退定时器

  aboutToAppear(): void {
    // 多设备入口（#25 M1）：启动时读持久化标志选 Web 入口（对应桌面版 main.js:104 multi.on() 分支）。
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(getContext(this), { name: 'td_multi' });
      this.entryHtml = store.getSync('on', false) === true ? 'windows/mesh/app.html' : 'windows/app.html';
      hilog.info(DOMAIN, 'twindesk', `entry at boot: ${this.entryHtml}`);
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `td_multi read: ${(e as Error).message}`);
    }
    // #37-P0 形态检测 + 窗口尺寸监听（「PC/手机界面自由切换」：2in1 窗口拖到 <600vp →
    // Compact → 手机界面；拖宽 → 桌面界面。phone 设备类型恒 Compact，不看宽度）。
    try {
      window.getLastWindow(getContext(this)).then((w: window.Window) => {
        this.formWatcher = w;
        this.refreshFormFactor(w.getWindowProperties().windowRect.width);
        w.on('windowSizeChange', (size: window.Size) => {
          this.refreshFormFactor(size.width);
        });
      }).catch((e: Error) => {
        hilog.warn(DOMAIN, 'twindesk', `getLastWindow: ${e.message}`);
      });
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `formFactor watch: ${(e as Error).message}`);
    }
    // 协议栈初始化：身份 → 发现层（UDP 47801）→ 链路（WSS 47800）。
    // 状态推送回调把 buildState 的 JSON 经 runJavaScript 交给桩的 __tdPushState（合并进渲染层状态）。
    try {
      const ctx = getContext(this);
      this.core.init(ctx, (json: string) => {
        try {
          this.coreState = json;
          this.trackWatchState(json); // #37-P2：收屏观看的返回追踪（watching true→false 回手机界面）
          if (!this.compact || this.forceDesktop) {
            this.clipFallback = this.core.clipNeedsPasteButton();
            this.controller.runJavaScript('window.__tdPushState && window.__tdPushState(' + json + ')')
              .catch(() => {});
          }
        } catch (e) {
          hilog.warn(DOMAIN, 'twindesk', `pushState: ${(e as Error).message}`);
        }
      }).catch((e: Error) => {
        hilog.warn(DOMAIN, 'twindesk', `core.init: ${e.message}`);
      });
      // 任务 #14：收屏信令推送缝——ScreenSync._relay/_pushRemote 产出的消息经此注入 web
      // （screen-viewer.js 的 window.__tdScreen.onRtc）。
      this.core.setScreenPush((js: string) => {
        this.controller.runJavaScript(js)
          .then(() => { hilog.info(DOMAIN, 'twindesk', '[diag] screen push runJavaScript ok'); })
          .catch((e: Error) => { hilog.warn(DOMAIN, 'twindesk', `[diag] screen push runJavaScript err: ${e.message}`); });
      });
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `aboutToAppear: ${(e as Error).message}`);
    }
    // #37-P1：手机端界面动作集绑定（先于首帧渲染，按钮点击即有真实协议栈动作）。
    this.bindPhoneActions();
    this.wireDebugAction();
  }

  // 调试触发通道（#30）：hdc aa start --ps tdAction mirrorOpen|mirrorClose →
  // EntryAbility（AppStorage 冷启动 / emitter 热启动）→ 此处消费 → core.phoneScreen。
  // 让手机镜像的真机验证可脚本化，不依赖 ArkWeb 内 UI 事件（程序化点击穿透不了 Web DOM）。
  private wireDebugAction(): void {
    try {
      emitter.on(TD_DEBUG_EVENT, (data: emitter.EventData) => {
        this.consumeDebugAction(String((data.data as Record<string, string>)['action'] || ''));
      });
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `emitter.on debug: ${(e as Error).message}`);
    }
    const pending = AppStorage.get<string>('tdDebugAction');
    if (pending) {
      AppStorage.setOrCreate('tdDebugAction', '');
      this.consumeDebugAction(pending);
    }
  }

  private consumeDebugAction(action: string): void {
    hilog.info(DOMAIN, 'twindesk', `[debug] action=${action}`);
    if (action === 'mirrorOpen') {
      this.core.phoneScreen(true);
    } else if (action === 'mirrorClose') {
      this.core.phoneScreen(false);
    } else if (action === 'mirrorKill') {
      this.core.debugKillMirrorKey();
    }
  }

  aboutToDisappear(): void {
    // 页面销毁即停协议栈（原版是常驻进程；鸿蒙按页面生命周期收敛，避免后台空转）。
    this.core.stop();
    // #37-P2：清理收屏观看兜底定时器。
    if (this.watchFallbackTimer >= 0) {
      clearTimeout(this.watchFallbackTimer);
      this.watchFallbackTimer = -1;
    }
    // #37-P0：注销窗口尺寸监听（页面销毁后不再需要形态切换）。
    if (this.formWatcher) {
      try {
        this.formWatcher.off('windowSizeChange');
      } catch (e) {
        hilog.warn(DOMAIN, 'twindesk', `off windowSizeChange: ${(e as Error).message}`);
      }
      this.formWatcher = null;
    }
  }

  // #37-P1：手机端界面动作集 → TwinDeskCore 桥接方法（与 windows/ipc.js handler 同源语义）。
  private bindPhoneActions(): void {
    this.phoneActions.pair = (target: string): void => { this.core.pair(target, ''); };
    this.phoneActions.connectAddress = (text: string): void => { this.core.connectAddress(text); };
    this.phoneActions.refreshFound = (): void => { this.core.refreshFound(); };
    this.phoneActions.confirmCode = (): void => { this.core.confirmCode(); };
    this.phoneActions.cancelPair = (): void => { this.core.cancelPair(); };
    this.phoneActions.connectAgain = (): void => { this.core.connectAgain(); };
    this.phoneActions.disconnect = (): void => { this.core.disconnect(); };
    this.phoneActions.forget = (): void => { this.core.forget(); };
    this.phoneActions.setActivePeer = (id: string): void => { this.core.setActivePeer(id); };
    this.phoneActions.forgetPeer = (id: string): void => { this.core.forgetPeer(id); };
    this.phoneActions.copyHistory = (index: number): void => { this.core.copyHistory(index); };
    this.phoneActions.clearHistory = (): void => { this.core.clearHistory(); };
    this.phoneActions.copyText = (text: string): void => { this.core.copyText(text); };
    this.phoneActions.phoneScreen = (open: boolean): void => { this.core.phoneScreen(open); };
    this.phoneActions.watchScreen = (): void => { this.enterWatchMode(); };
    // #37-P2：发送文件（手机→PC）与导出已收文件——DocumentViewPicker 选/存，core.filesSend 上链。
    this.phoneActions.sendFiles = (): void => { this.pickSendFiles(); };
    this.phoneActions.exportReceived = (index: number): void => { this.exportReceivedFile(index); };
  }

  // #37-P2 发送文件入口：DocumentViewPicker 多选（上限 9，对齐上游一次批量选文件的体验）→
  // core.filesSend(uris)。选中 URI 的读权限随本进程生命周期，Files.pickAndSend 会先复制进沙箱
  // outbox（staging）再上链，故此处无需持有 URI。未连接时 core.filesSend 内部返回 false 并提示。
  private pickSendFiles(): void {
    try {
      const dp: picker.DocumentViewPicker = new picker.DocumentViewPicker(getContext(this));
      const opt: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 9;
      dp.select(opt).then((uris: string[]) => {
        if (uris && uris.length > 0) {
          hilog.info(DOMAIN, 'twindesk', `[files] pickSendFiles: ${uris.length} uri`);
          this.core.filesSend(uris);
        }
      }).catch((e: Error) => {
        hilog.warn(DOMAIN, 'twindesk', `[files] select: ${e.message}`);
        promptAction.showToast({ message: '选择文件失败，请重试' });
      });
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `[files] pickSendFiles: ${(e as Error).message}`);
    }
  }

  // #42 手机→电脑发送文件（桌面 Web UI 入口）：mesh Web UI「文件共享」页的「Choose…」按钮
  // （mesh/ui-files.js:52 → macshare-stub.js chooseSendFiles → TDHmos.tdPickSendFiles）桥到这里，
  // 与 PhoneHome「选择文件发送」共用同一实现（pickSendFiles → DocumentViewPicker → core.filesSend）。
  // 发送方向走主链路（TwinDeskCore.ets:99 sendFn = link.sendBusiness）；Web UI 的「Send to」
  // 多选目标语义在移植版收敛为「当前选中（主）链路」，与上游安卓 Core.kt 单链路发送一致。
  tdPickSendFiles(): void {
    this.pickSendFiles();
  }

  // #37-P2 导出已收文件：DocumentViewPicker.save 弹「另存为」→ 拿目标 URI → 把沙箱文件字节复制过去。
  // 沙箱路径经 core.receivedFilePathAt(index) 取得（越界返回 ''）。save 默认 autoCreateEmptyFile=true，
  // 预创建空文件并返回其 URI，故以 READ_WRITE 打开截断后写入即可。
  private exportReceivedFile(index: number): void {
    const srcPath: string = this.core.receivedFilePathAt(index);
    if (!srcPath) {
      hilog.warn(DOMAIN, 'twindesk', `[files] export: no path at index ${index}`);
      promptAction.showToast({ message: '未找到该文件，可能已被清理' });
      return;
    }
    let baseName: string = srcPath.substring(srcPath.lastIndexOf('/') + 1);
    try {
      const dp: picker.DocumentViewPicker = new picker.DocumentViewPicker(getContext(this));
      const opt: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      opt.newFileNames = [baseName];
      dp.save(opt).then(async (uris: string[]): Promise<void> => {
        if (!uris || uris.length === 0) {
          hilog.info(DOMAIN, 'twindesk', '[files] export: user cancelled save');
          return;
        }
        try {
          await this.copyFileToUri(srcPath, uris[0]);
          hilog.info(DOMAIN, 'twindesk', `[files] export ok: ${baseName} -> ${uris[0]}`);
          promptAction.showToast({ message: '已导出到所选位置' });
        } catch (e) {
          hilog.warn(DOMAIN, 'twindesk', `[files] export copy: ${(e as Error).message}`);
          promptAction.showToast({ message: '导出复制失败' });
        }
      }).catch((e: Error) => {
        hilog.warn(DOMAIN, 'twindesk', `[files] save: ${e.message}`);
        promptAction.showToast({ message: '另存为失败，请重试' });
      });
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `[files] exportReceivedFile: ${(e as Error).message}`);
    }
  }

  // 沙箱文件 → picker URI，异步分块读写，复用 256KB 缓冲区。
  private async copyFileToUri(srcPath: string, dstUri: string): Promise<void> {
    const src: fileIo.File = await fileIo.open(srcPath, fileIo.OpenMode.READ_ONLY);
    try {
      // 兼容 save 返回的 URI 尚未落盘的情况，TRUNC 清残留。
      const dst: fileIo.File = await fileIo.open(dstUri,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        const st: fileIo.Stat = await fileIo.stat(src.fd);
        const CHUNK: number = 256 * 1024;
        const buf: ArrayBuffer = new ArrayBuffer(CHUNK);
        let pos: number = 0;
        while (pos < st.size) {
          const len: number = Math.min(CHUNK, st.size - pos);
          const n: number = await fileIo.read(src.fd, buf, { offset: pos, length: len });
          if (n <= 0) {
            throw new Error(`short copy: ${pos}/${st.size}`);
          }
          const written: number = await fileIo.write(dst.fd, buf, { length: n });
          if (written <= 0) {
            throw new Error(`short write: ${pos}/${st.size}`);
          }
          // 短写时从实际写入位置继续读取。
          pos += written;
        }
      } finally {
        await fileIo.close(dst.fd);
      }
    } finally {
      await fileIo.close(src.fd);
    }
  }

  // #37-P2 收屏观看入口：切临时桌面形态 → 等 Web 页加载 → 发 screen.ctl 请对端分享。
  // 兜底：10s 内对端未开始分享（stream.state 未变 on）则自动切回手机界面并提示。
  private enterWatchMode(): void {
    hilog.info(DOMAIN, 'twindesk', '[watch] enter watch mode (force desktop)');
    this.forceDesktop = true;
    this.watchReturnArmed = true;
    this.watchWasWatching = false;
    this.pendingWatchScreen = true;
    if (this.watchFallbackTimer >= 0) {
      clearTimeout(this.watchFallbackTimer);
    }
    this.watchFallbackTimer = setTimeout(() => {
      this.watchFallbackTimer = -1;
      if (this.forceDesktop && this.watchReturnArmed && !this.watchWasWatching) {
        hilog.info(DOMAIN, 'twindesk', '[watch] peer not sharing, back to phone');
        this.forceDesktop = false;
        this.watchReturnArmed = false;
        promptAction.showToast({ message: '对端未开始分享屏幕' });
      }
    }, 10000);
  }

  // 追踪 buildState 的 stream 节（pushState 回调里调用）：
  //   state=on → 对端已开始分享（清兜底定时器）；
  //   watching true→false → 用户关闭了收屏覆盖层 → 切回手机界面。
  private trackWatchState(json: string): void {
    if (!this.watchReturnArmed) {
      return;
    }
    try {
      const st: Record<string, Object> = JSON.parse(json) as Record<string, Object>;
      const sv: Object | undefined = st['stream'];
      let watching: boolean = false;
      let state: string = '';
      if (sv && typeof sv === 'object') {
        const stream: Record<string, Object> = sv as Record<string, Object>;
        watching = stream['watching'] === true;
        state = String(stream['state'] || '');
      }
      if (state === 'on' && !this.watchWasWatching) {
        this.watchWasWatching = true;
        if (this.watchFallbackTimer >= 0) {
          clearTimeout(this.watchFallbackTimer);
          this.watchFallbackTimer = -1;
        }
        hilog.info(DOMAIN, 'twindesk', '[watch] peer sharing started');
      }
      if (this.watchWasWatching && !watching) {
        hilog.info(DOMAIN, 'twindesk', '[watch] overlay closed -> back to phone');
        this.watchWasWatching = false;
        this.watchReturnArmed = false;
        this.forceDesktop = false;
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `[watch] track: ${(e as Error).message}`);
    }
  }

  // #37-P0：窗口宽度(px) → vp → 形态分级（craft form_factor.rs 规则，FormFactor.ets）。
  // phone 设备类型恒 Compact；2in1/平板按 600/840vp 断点，窗口缩放即「自由切换」。
  private refreshFormFactor(widthPx: number): void {
    const widthVp: number = this.getUIContext().px2vp(widthPx);
    const cls: WidthClass = widthClassOf(deviceInfo.deviceType, widthVp);
    const wasCompact: boolean = this.compact;
    this.formWidthVp = widthVp;
    this.compact = cls === WidthClass.Compact;
    this.formClass = cls === WidthClass.Compact ? 'Compact' : (cls === WidthClass.Medium ? 'Medium' : 'Expanded');
    if (wasCompact !== this.compact) {
      hilog.info(DOMAIN, 'twindesk',
        `form factor: ${deviceInfo.deviceType} ${Math.round(widthVp)}vp → ${this.formClass} (compact=${this.compact})`);
    }
  }

  // 'switch' 模式剪贴板同步的页面级映射（ClipSync 偏差 4）：
  // 原版绑 Monitor 窗口 focus/blur（screen.js:390-391）；此处显示时发送、隐藏时向对端索取。
  onPageShow(): void {
    try {
      this.core.syncClipboardOnShow();
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `onPageShow clip: ${(e as Error).message}`);
    }
  }

  onPageHide(): void {
    try {
      this.core.syncClipboardOnHide();
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `onPageHide clip: ${(e as Error).message}`);
    }
  }

  // ===== 主控链路桥接方法（macshare-stub.js 路由到 window.TDHmos.td*）=====

  tdPair(target: string, via: string): void {
    this.core.pair(String(target || ''), String(via || ''));
  }

  tdConnectAddress(text: string): void {
    this.core.connectAddress(String(text || ''));
  }

  tdRefreshFound(): void {
    this.core.refreshFound();
  }

  tdConfirmCode(): void {
    this.core.confirmCode();
  }

  tdCancelPair(): void {
    this.core.cancelPair();
  }

  tdConnectAgain(): void {
    this.core.connectAgain();
  }

  tdDisconnect(): void {
    this.core.disconnect();
  }

  tdForget(): void {
    this.core.forget();
  }

  tdSetRoute(address: string): void {
    this.core.setRoute(String(address || ''));
  }

  // #25 M2（mesh 入口）：磁贴「使用此设备」→ core.setActivePeer（= 原版 hub.select，要求已连接）。
  tdSetActivePeer(id: string): void {
    this.core.setActivePeer(String(id || ''));
  }

  // #25 M2（mesh 入口）：磁贴 ×/右键 Forget → core.forgetPeer（删链路 + 删配对记录）。
  tdForgetPeer(id: string): void {
    this.core.forgetPeer(String(id || ''));
  }

  // #25 M2.5（mesh 设置页）：api.setMesh(partial) → core.setMeshOpts（持久化 + 推送，
  // 「自动连接所有设备」等三开关据此回显；原版 ipc.js:491 change('mesh', …)）。
  tdSetMesh(json: string): void {
    this.core.setMeshOpts(String(json || '{}'));
  }

  // #25 M2.5：api.setMapSkip(on) → core.setMapSkipFlag（KVM 图跳过开关持久化；消费方 M3）。
  tdSetMapSkip(on: boolean): void {
    this.core.setMapSkipFlag(on === true);
  }

  // #50：渲染层设置开关写入链路（鼠标/键盘标签「打不开」的修复）：
  // 桩 macshare-stub.js 的 setKvm/setKeys/setNet/setPhone 由 no-op 改为路由到此处 → core 持久化 + 回显。
  tdSetKvm(json: string): void {
    this.core.setKvmOpts(String(json || '{}'));
  }

  tdSetKeys(json: string): void {
    this.core.setKeysOpts(String(json || '{}'));
  }

  tdSetNet(json: string): void {
    this.core.setNetOpts(String(json || '{}'));
  }

  tdSetPhone(json: string): void {
    this.core.setPhoneOpts(String(json || '{}'));
  }

  // #51：通知/音频/文件共享标签的开关写入链路（与 #50 同模式）：
  // 桩 setNotifs/setAudio/setFiles（含 setShareOn 归一化为 {shareOn}）路由到此处 → core 持久化 + 回显。
  tdSetNotifs(json: string): void {
    this.core.setNotifsOpts(String(json || '{}'));
  }

  tdSetAudio(json: string): void {
    this.core.setAudioOpts(String(json || '{}'));
  }

  tdSetFiles(json: string): void {
    this.core.setFilesOpts(String(json || '{}'));
  }

  tdCopyText(value: string): void {
    this.core.copyText(String(value || ''));
  }

  // 剪贴板同步设置（渲染层 api.setClipboard(partial) → 桩路由 JSON 字符串到此处）。
  tdSetClipboard(json: string): void {
    this.core.setClipboard(String(json || '{}'));
  }

  // Recent 历史：放回某项 / 清空（渲染层 api.copyHistory(index) / api.clearHistory()）。
  tdCopyHistory(index: number): void {
    this.core.copyHistory(Number(index));
  }

  tdClearHistory(): void {
    this.core.clearHistory();
  }

  // ===== 任务 #14：WebRTC 收屏（观看侧）桥接（macshare-stub.js 路由到此处）=====

  // 打开收屏（web 侧 api.openMonitor → tdOpenMonitor）：请求观看对端屏幕。
  tdOpenMonitor(): void {
    this.core.openMonitor();
  }

  // 收屏工具条动作（{share, mode}）：回传控制意图。
  tdRemoteScreen(json: string): void {
    this.core.remoteScreen(String(json || '{}'));
  }

  // 收屏局部设置（{volume, mute, pacing, framegen}）。
  tdSetMonitor(json: string): void {
    this.core.setMonitor(String(json || '{}'));
  }

  // web 渲染层（screen-viewer.js）的 RTCPeerConnection 应答/动作回传。
  tdScreenRtc(json: string): void {
    this.core.screenRtc(String(json || '{}'));
  }

  // 远控输入（screen-viewer.js 输入捕获层 → in.*）：转发主链路发往被控端。
  tdRemoteInput(json: string): void {
    this.core.remoteInput(String(json || '{}'));
  }

  // 诊断缝（任务 #14 排障）：web 收屏层的关键动作日志直接进 hilog，
  // 用于定位「信令通但覆盖层不出画」类问题。仅日志，无副作用。
  tdScreenLog(msg: string): void {
    hilog.info(DOMAIN, 'twindesk', `[viewer] ${msg}`);
  }

  // 手机镜像触发（#22）：web 层 api.phoneScreen(open) → 桩路由到此处 → core.phoneScreen，
  // 本机作为手机侧发 phone.mirror {open}，请 GT37 开/关镜像窗口。
  tdPhoneScreen(open: boolean): void {
    this.core.phoneScreen(open === true);
  }

  // #52 共享屏幕页页内设置（#52 归位）：渲染层 macshare-stub setPcScreen(partial) 序列化传入，
  // core 持久化并作为编码器上限关联 phone.mirror 管线（maxHeight/mbps/fps 取 min）。
  tdPcScreenCfg(json: string): void {
    this.core.setPcScreenCfg(json);
  }

  // 多设备开关（#25 M1）：桌面版 multi.js set() = store.write(multi.json) + app.relaunch() + app.quit()
  //（真 Electron 重启，main.js:104 启动时据此切渲染入口）。移植版对应：持久化标志（preferences
  // 'td_multi'）+ 切 Web 入口（windows/app.html ↔ mesh/app.html）。ForEach 换键重建 Web 组件
  //（webSeq 递增）= 等效 app.relaunch；协议栈（TwinDeskCore）独立于入口，切换不掉链路。
  tdSetMulti(on: boolean): void {
    const want = on === true;
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(getContext(this), { name: 'td_multi' });
      store.putSync('on', want);
      store.flush().catch(() => {});
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `tdSetMulti persist: ${(e as Error).message}`);
    }
    this.entryHtml = want ? 'windows/mesh/app.html' : 'windows/app.html';
    this.webSeq++;
    hilog.info(DOMAIN, 'twindesk', `tdSetMulti: on=${want} entry=${this.entryHtml}`);
  }

  // ===== JavaScirptProxy：暴露给 web 页面的原生能力（object: this 必须持有同名方法） =====
  // web 前端优先走浏览器 API；这里只补齐受沙箱限制的原生能力，web 侧调用失败会自动降级。
  tdhmosClipboard(value: string): void {
    try {
      if (value) {
        pasteboard.getSystemPasteboard().setData(pasteboard.createPlainTextData(value));
        hilog.info(DOMAIN, 'twindesk', 'clipboard set ok');
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `tdhmosClipboard: ${(e as Error).message}`);
    }
  }

  // 诊断回传：把页面运行时的关键状态打到 hilog（tag=twindesk，前缀 DIAG:）。
  tdhmosDiag(s: string): void {
    hilog.info(DOMAIN, 'twindesk', 'DIAG: ' + s);
  }

  private injectBridge(): void {
    try {
      this.controller.runJavaScript(
        `(function(){try{
          window.__errs = window.__errs || [];
          window.addEventListener('error', function(ev){ try{ window.__errs.push((ev.message||'')+' @'+(ev.filename||'')+':'+(ev.lineno||'')); }catch(_){} });
          window.addEventListener('unhandledrejection', function(ev){ try{ window.__errs.push('UNHANDLED:'+(ev.reason&&ev.reason.message||ev.reason||'')); }catch(_){} });
          setTimeout(function(){
            try{
              var navTxt = Array.prototype.slice.call(document.querySelectorAll('#nav .nav-item')).slice(0,30).map(function(b){ return (b.textContent||'').trim().slice(0,14); }).join(',');
              var activePage = document.querySelector('#pages .page:not([hidden])');
              var info = [
                'LOC='+location.href,
                'MACSHARE='+(typeof window.macshare),
                'UI='+(typeof window.UI),
                'I18N='+(window.I18n?window.I18n.locale:'none'),
                'STATE='+(window.UI&&window.UI.state?'yes':'no'),
                'TABS='+(window.UI&&window.UI.tabs?window.UI.tabs.length:'?'),
                'NAV='+document.querySelectorAll('#nav .nav-item').length,
                'NAVLAB='+navTxt,
                'PAGES='+document.querySelectorAll('#pages .page').length,
                'ACTIVE='+(activePage?activePage.id:'none'),
                'LINK='+(window.UI&&window.UI.state&&window.UI.state.link?window.UI.state.link.state:'?'),
                'ERRS='+ (window.__errs && window.__errs.length ? window.__errs.slice(0,5).join(' || ') : 'none'),
                'LS='+(function(){try{localStorage.setItem('__tdprobe','1');var v=localStorage.getItem('__tdprobe');localStorage.removeItem('__tdprobe');return v==='1'?'ok':'mismatch';}catch(e){return 'NO:'+((e&&e.name)||e);}})(),
                'LANG='+(function(){try{return String(localStorage.getItem('td.language'));}catch(_){return '?';}})()+';I18NLOCALE='+(window.I18n?window.I18n.locale:'none')+';NAVLANG='+String(navigator.language),
                'EXTRA='+(function(){try{var probes=['Volume mixer','Dark','Saved','Waiting','this device','Page {n}'];var out=[];for(var i=0;i<probes.length;i++){var k=probes[i];out.push(k+'='+(window.I18n?window.I18n.t(k):'?'));}return out.join(' | ');}catch(e){return 'ERR:'+((e&&e.message)||e);}})(),
                'VTEXT='+JSON.stringify(document.body?document.body.innerText.slice(0,200):'')
              ].join(' ; ');
              if (window.TDHmos && window.TDHmos.tdhmosDiag) { window.TDHmos.tdhmosDiag(info); }
            }catch(e){ try{ window.TDHmos && window.TDHmos.tdhmosDiag && window.TDHmos.tdhmosDiag('DIAG-ERR:'+(e.message||e)); }catch(_){} }
          }, 2500);
        }catch(e){}})();`
      ).catch(() => {});
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `injectBridge: ${(e as Error).message}`);
    }
  }

  // 诊断（#14 收屏断点定位）：读取 web 渲染层关键全局对象存在性。用 runJavaScript 的返回值
  // 在 ArkTS 侧直接 hilog（不依赖 TDHmos web→ArkTS 通道），以判定 screen-viewer.js 是否
  // 成功设置 window.__tdScreen、protocol.js 是否设置 window.MacShareProtocol。
  private diagWebState(): void {
    try {
      this.controller.runJavaScript(
        'JSON.stringify({msp:typeof window.MacShareProtocol,mod:(typeof module!=="undefined"),' +
        'tdPush:typeof window.__tdPushScreen,tdPushState:typeof window.__tdPushState,' +
        'tdScreen:typeof window.__tdScreen,' +
        'svLoaded:window.__svLoaded,svErr:window.__svErr,' +
        'svScript:(function(){var s=document.querySelectorAll("script");for(var i=0;i<s.length;i++){if((s[i].src||"").indexOf("screen-viewer")>=0)return s[i].src;}return "MISSING";})(),' +
        'errs:(window.__errs||[]).slice(0,3)})'
      ).then((r: string) => {
        hilog.info(DOMAIN, 'twindesk', `[diag] web globals: ${r}`);
      }).catch((e: Error) => {
        hilog.warn(DOMAIN, 'twindesk', `[diag] web globals err: ${e.message}`);
      });
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `diagWebState: ${(e as Error).message}`);
    }
  }

  onBackPress(): boolean {
    try {
      if (this.controller.accessBackward()) {
        this.controller.backward();
        return true;
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `backPress: ${(e as Error).message}`);
    }
    return false;
  }

  // 页面加载完成 1.5s 后：链路按已存配对自动连 + 主动重推一次状态。
  // 重推是必要的：aboutToAppear 时 init 完成的第一次 push 可能早于桩脚本加载，
  // 那次 runJavaScript 会落空；此处补一次保证渲染层拿到真实状态。
  private scheduleCoreStart(): void {
    setTimeout(() => {
      try {
        this.core.start();
        this.core.push();
      } catch (e) {
        hilog.warn(DOMAIN, 'twindesk', `core.start: ${(e as Error).message}`);
      }
    }, 1500);
  }

  build() {
    Stack() {
      // #37-P0 形态路由：Compact（phone 恒 Compact；2in1 窗口 <600vp）→ 手机端界面
      // PhoneHome（移植自上游 android/ Compose UI）；其余 → 现有桌面 Web 界面。
      // #37-P2：forceDesktop（收屏观看临时桌面形态）时即使 Compact 也走 Web 界面。
      if (this.compact && !this.forceDesktop) {
        PhoneHome({
          stateJson: this.coreState,
          deviceType: deviceInfo.deviceType,
          widthVp: this.formWidthVp,
          widthClass: this.formClass,
          actions: this.phoneActions
        })
      }
      // Web 入口按 ForEach 键（entryHtml#webSeq）变化重建：tdSetMulti 在 windows/app.html ↔
      // mesh/app.html 间切换，旧组件销毁、新组件创建 = 等效桌面版 app.relaunch()（multi.js set()）。
      if (!this.compact || this.forceDesktop) {
      ForEach([this.entryHtml + '#' + this.webSeq], (entry: string) => {
        Web({ src: $rawfile(this.entryHtml), controller: this.controller })
          .width('100%')
          .height('100%')
          // 边缘到边缘：铺满到状态栏/导航栏之下，消除顶部/底部留白带，呈现原生 App 观感。
          .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT])
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .fileAccess(true)
          .allowWindowOpenMethod(true)
          .multiWindowAccess(true)
          .zoomAccess(false)
          .mixedMode(MixedMode.All)
          .javaScriptProxy({
            object: this,
            name: 'TDHmos',
            controller: this.controller,
            methodList: [
              'tdhmosClipboard', 'tdhmosDiag',
              'tdPair', 'tdConnectAddress', 'tdRefreshFound', 'tdConfirmCode', 'tdCancelPair',
              'tdConnectAgain', 'tdDisconnect', 'tdForget', 'tdSetRoute', 'tdCopyText',
              'tdSetActivePeer', 'tdForgetPeer', 'tdSetMesh', 'tdSetMapSkip',
              'tdSetClipboard', 'tdCopyHistory', 'tdClearHistory',
              'tdOpenMonitor', 'tdRemoteScreen', 'tdSetMonitor', 'tdScreenRtc', 'tdScreenLog', 'tdRemoteInput',
              'tdPhoneScreen', 'tdPcScreenCfg', 'tdSetMulti', 'tdPickSendFiles',
              'tdSetKvm', 'tdSetKeys', 'tdSetNet', 'tdSetPhone',
              'tdSetNotifs', 'tdSetAudio', 'tdSetFiles'
            ]
          })
          .onPageBegin((event) => {
            this.ready = false;
            if (event && event.url) {
              hilog.info(DOMAIN, 'twindesk', `page begin: ${event.url}`);
            }
          })
          .onPageEnd((event) => {
            this.ready = true;
            if (event && event.url) {
              hilog.info(DOMAIN, 'twindesk', `page end: ${event.url}`);
            }
            this.injectBridge();
            // #14 断点定位：页面加载完成后读取 web 全局对象存在性（延迟 1.5s 等脚本初始化）。
            setTimeout(() => { this.diagWebState(); }, 1500);
            this.scheduleCoreStart();
            // #37-P2 收屏观看：Web 页（含 screen-viewer.js）加载完成 → 发 screen.ctl
            // 请对端分享。延后 300ms 等渲染层脚本初始化完毕。
            if (this.pendingWatchScreen) {
              this.pendingWatchScreen = false;
              setTimeout(() => {
                hilog.info(DOMAIN, 'twindesk', '[watch] page ready -> openMonitor');
                this.core.openMonitor();
              }, 300);
            }
          })
          .onErrorReceive((event) => {
            if (event && event.request) {
              hilog.warn(DOMAIN, 'twindesk', `web error: ${event.request.getRequestUrl()} code=${event.error.getErrorCode()}`);
            }
          })
          .onConsole((event) => {
            if (event && event.message) {
              hilog.debug(DOMAIN, 'twindesk', `console: ${event.message.getMessage()}`);
            }
            return false;
          })
          // web 前端跳另一台电脑（http(s)://host:port）时保持在本 Web 组件内加载，
          // 维持“桌面版一体”体验，而不是弹系统浏览器。
          .onOverrideUrlLoading((request) => {
            if (request) {
              hilog.info(DOMAIN, 'twindesk', `override: ${request.getRequestUrl()}`);
            }
            return false;
          })
      }, (entry: string) => entry)

      // 剪贴板读取被权限管控时的兜底：PasteButton 安全控件（API 10+，全局组件无需 import）。
      // 不声明 ohos.permission.READ_PASTEBOARD（调试签名 Profile 无 ACL，声明即 9568289），
      // 点击安全控件后系统授予临时免权读取窗口，窗口内读取本机剪贴板并发送到对端。
      // 后置于 Web 子组件 → Stack 上层；Web 100% 填充不受 Stack 对齐影响。
      if (this.clipFallback) {
        PasteButton()
          // PasteButtonAttribute 仅支持 SecurityComponentMethod 声明的属性
          // （position/markAnchor/offset/fontSize/layoutDirection，实测 SDK d.ts），无 margin/width。
          .position({ x: 16, y: '85%' })
          .onClick((event: ClickEvent, result: PasteButtonOnClickResult) => {
            if (result === PasteButtonOnClickResult.SUCCESS) {
              hilog.info(DOMAIN, 'twindesk', 'PasteButton SUCCESS: read clipboard via temp window');
              this.core.pasteClipboardButton();
            } else {
              hilog.warn(DOMAIN, 'twindesk', `PasteButton result=${result}`);
              promptAction.showToast({ message: '安全控件点击无效，请重试' });
            }
          })
      }
      } // end if (!this.compact || this.forceDesktop)
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.BottomStart)
  }
}