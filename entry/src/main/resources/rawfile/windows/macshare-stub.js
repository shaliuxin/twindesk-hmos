// macshare-stub.js — ArkWeb 平台适配层（替代 Electron preload-app.js 的 contextBridge）。
// 桌面渲染层(ui-kit.js/app.js)在 ArkWeb 无原生主进程时运行：window.macshare 全部方法给桩。
// 仅原生功能(KVM/收屏/ADB/截屏等)为空操作；界面 1:1 渲染不受影响。
(function () {
  "use strict";
  // #50 诊断桥：渲染层 JS 运行时错误直接转 hilog（tag=twindesk，前缀 JSErr:/JSProm:），
  // 用于定位白屏/开关回弹类问题。本桩在 app.html 最先加载，监听器先于所有业务脚本注册。
  try {
    window.addEventListener('error', function (ev) {
      try {
        // ArkWeb 对 rawfile 脚本隐藏 filename/lineno（只报 "Script error."），
        // 真栈在 ev.error.stack 里，优先记栈。
        var detail = '';
        if (ev.error) {
          detail = String(ev.error.stack || ev.error.message || ev.error);
        } else {
          detail = (ev.message || '') + ' @' + (ev.filename || '') + ':' + (ev.lineno || '');
        }
        if (window.TDHmos && typeof window.TDHmos.tdhmosDiag === 'function') {
          window.TDHmos.tdhmosDiag('JSErr: ' + detail.slice(0, 600));
        }
      } catch (_) {}
    });
    window.addEventListener('unhandledrejection', function (ev) {
      try {
        if (window.TDHmos && typeof window.TDHmos.tdhmosDiag === 'function') {
          var rs = ev.reason;
          window.TDHmos.tdhmosDiag('JSProm: ' + String((rs && (rs.stack || rs.message)) || rs || '').slice(0, 600));
        }
      } catch (_) {}
    });
  } catch (_) {}
  var STATE = {"rev":12,"kvm":{"jumps":{},"mouse":false,"keyboard":false,"driveOther":true,"beDriven":true,"resistancePx":120,"crossingModifier":"","stayFullscreen":false,"portalsOn":false,"portalsByPeer":{},"pcSide":null,"along":null,"speed":1,"reverseScroll":false,"linked":true,"linkedBy":{},"gestures":true,"shakeHome":false,"syncPads":false,"ble":true,"hotkeySwitch":false},"keys":{"swapCtrlCmd":true,"hotkey":"AltRight","lockKeys":"Scrolllock","emergencyKeys":"Control+Alt+Command+Escape","modMap":{"on":false,"keys":{}}},"app":{"hud":true,"keepAwake":true,"keepAwakeAlways":false,"inputProtocol":"udp","keepPinging":false,"proximityLock":false,"localApi":false,"lockTogether":false},"updates":{},"clipboard":{"enabled":true,"send":true,"receive":true,"images":false,"mode":"instant","skipConcealed":true,"maxKB":256,"historySize":20,"queue":true,"queueLatest":false,"history":[]},"monitor":{"volume":1,"mute":false,"pacing":"fast","framegen":false},"remote":{"allow":false,"pad":false,"padKind":"xbox"},"web":{"cfg":{"on":false,"port":47870,"screen":true,"control":true,"camera":true,"mic":true,"pad":false,"airplay":false,"airplayMusic":true,"airplaySound":true,"airplayFull":false},"devices":[]},"rezume":{"on":false,"send":true,"receive":true,"web":true,"docs":true,"apps":true,"mirror":true,"push":true,"notify":false,"taskbar":true,"tray":true,"tab":true,"video":true,"windows":false,"newWindows":true,"newFiles":true,"live":false,"windowApps":{},"fileApps":{},"with":null},"camera":{"on":false},"audio":{"receive":false,"volume":1,"send":false,"muteLocal":false,"routes":{},"sync":false,"ownMode":"system","ownOuts":[],"phoneMedia":false,"phoneBt":false,"micSend":false,"micReceive":false,"micDevice":"","micOut":"","phoneBtDevice":""},"terminal":{"enabled":false,"allowMac":false,"installedKey":"","installedKeys":{},"server":{}},"files":{"dropToMac":false,"shelf":false,"clipReceived":false,"outboxHours":24,"shareOn":false,"shareFolder":"","mountMac":false,"mountFrom":"all","acceptFromMac":false,"edgeDrag":false,"shortcuts":false,"copyKeys":"Control+Alt+C","pasteKeys":"Control+Alt+V","plain":false,"receivedFolder":"","smb":{},"incoming":[],"drag":{},"clip":{}},"notifs":{"send":false,"receive":true,"hideText":false,"batteryAlerts":false,"muted":[],"style":"","look":"card","otpCopy":false,"takeAll":false,"quiet":{"on":false,"from":"22:00","to":"07:00"},"phoneApps":{},"fromApps":{},"history":[],"apps":[]},"pcScreen":{"monitor":"","mbps":30,"maxHeight":1080,"fps":0,"extendSize":"mac","sound":false,"input":true,"codec":"h264","capture":"chromium","remote":true,"virtuals":[],"mode":"off","monitors":[],"extendPx":[1920,1080],"mac":{"accept":false},"vdd":{"checked":true,"installed":true}},"pairSync":{},"drop":{"on":false,"blocked":{}},"fullkvm":{"unlock":false,"unlockAsk":false,"unlockPhones":true,"unlockComputers":false},"unlocker":{"on":false,"keys":{}},"wake":{"peers":{}},"pcApps":{},"phone":{"nearby":[],"assets":0,"settings":{"sound":false,"bitrateMbps":8,"maxSize":0,"wallpaper":true,"input":"adb","inputPicked":false,"mirror":"auto","soundVia":"auto","controls":"top","enterSends":true,"enterAll":false,"uhid":false,"arrowSwipe":false,"hover":true,"direct":false,"lowLatency":false}},"net":{"ble":true,"blePc":false,"bleWifiOff":true,"hotspots":{},"tailscale":true,"bleInput":false,"fallback":false,"relay":{"addr":"","key":""},"radio":"on"},"mount":{"on":false},"drive":{"on":false,"folder":"","devices":"all","folders":[],"declined":[]},"hub":{"calls":false,"messages":false,"media":false,"files":false,"callAudio":true,"btDevices":{},"callPause":false,"shareMount":false,"shareServe":false,"shareFolder":"","tether":false,"phoneNet":false,"connected":false},"macApps":{"on":false},"setup":{"missing":[],"show":false},"ui":{"tab":"overview","overview":{"media":true,"qs":true,"notifs":true,"apps":true,"clipboard":true,"files":true},"chats":false,"language":"en","style":"glass","theme":"system","accent":""},"windows":{},"modules":{"off":[],"was":[]},"deck":null,"deckObs":null,"device":{"id":"local","name":"This PC"},"peer":null,"link":{"state":"idle"},"paired":null,"guests":[],"found":[],"addresses":[],"discovery":{"on":true},"stream":{},"input":"home","kvmState":{"helper":""},"vcam":{},"apps":{"list":[]},"about":{"app":{"name":"TwinDesk","version":"3.3.5"},"pc":{}},"mesh":{},"peers":[]};
  var clone = function () { return JSON.parse(JSON.stringify(STATE)); };
  var listeners = { state: [], go: [], hub: [], update: [], cam: [] };
  // 主控链路桥接：把渲染层的 api.* 调用路由到 ArkTS（window.TDHmos.td*，javaScriptProxy 注入）。
  // TDHmos 不存在（如纯浏览器调试）时静默降级为空操作，界面行为与桩版一致。
  var callNative = function (name, args) {
    try {
      if (window.TDHmos && typeof window.TDHmos[name] === 'function') {
        window.TDHmos[name].apply(window.TDHmos, args || []);
      }
    } catch (e) {}
    return Promise.resolve(null);
  };
  var api = {
    getState: function () { return Promise.resolve(clone()); },
    setLanguage: function (v) {
      // ArkWeb 适配：模仿桌面版"保存设置后重启"的语言切换机制。
      // 写入 localStorage → 刷新页面 → pick.js / i18n.js 读到新语言 → 注入对应语言包重建 UI。
      try { if (v) localStorage.setItem('td.language', v); else localStorage.removeItem('td.language'); } catch (_) {}
      setTimeout(function () { try { location.reload(); } catch (_) {} }, 60);
      return Promise.resolve(null);
    },
    setLook: function () { return Promise.resolve(null); },
    onState: function (fn) { listeners.state.push(fn); },
    onShowUpdate: function (fn) { listeners.update.push(fn); },
    onGo: function (fn) { listeners.go.push(fn); },
    hub: function () { return Promise.resolve(null); },
    onHub: function (fn) { listeners.hub.push(fn); },
    onCamPreview: function (fn) { listeners.cam.push(fn); },
    pair: function () { return callNative('tdPair', arguments); },
    connectAddress: function () { return callNative('tdConnectAddress', arguments); },
    refreshFound: function () { return callNative('tdRefreshFound', arguments); },
    copyText: function () { return callNative('tdCopyText', arguments); },
    copyLiteral: function () { return Promise.resolve(null); },
    deviceDo: function () { return Promise.resolve(null); },
    iosSign: function () { return Promise.resolve(null); },
    setOverview: function () { return Promise.resolve(null); },
    setChats: function () { return Promise.resolve(null); },
    qrPair: function () { return Promise.resolve(null); },
    notifReply: function () { return Promise.resolve(null); },
    adbQr: function () { return Promise.resolve(null); },
    importCancel: function () { return Promise.resolve(null); },
    skipSetup: function () { return Promise.resolve(null); },
    confirmCode: function () { return callNative('tdConfirmCode', arguments); },
    cancelPair: function () { return callNative('tdCancelPair', arguments); },
    forget: function () { return callNative('tdForget', arguments); },
    disconnect: function () { return callNative('tdDisconnect', arguments); },
    connectAgain: function () { return callNative('tdConnectAgain', arguments); },
    setRoute: function () { return callNative('tdSetRoute', arguments); },
    connectGuest: function () { return Promise.resolve(null); },
    respondPair: function () { return Promise.resolve(null); },
    forgetGuest: function () { return Promise.resolve(null); },
    wakePeer: function () { return Promise.resolve(null); },
    setWake: function () { return Promise.resolve(null); },
    checkWake: function () { return Promise.resolve(null); },
    // 收屏观看已接线（任务 #14）：openMonitor = 打开收屏（screen.open(false)）；
    // remoteScreen = screen.control({share, mode})，发 screen.ctl。对象字面量统一序列化 JSON 串传 ArkTS。
    openMonitor: function () { return callNative('tdOpenMonitor', []); },
    remoteScreen: function (arg) { return callNative('tdRemoteScreen', [JSON.stringify(arg || {})]); },
    // #50 设置开关接通：KVM 节（鼠标标签「同步触控板」等）写入 tdSetKvm —— ArkTS 持久化('td_settings')
    // + buildState 全节回显。序列化 JSON 串传参（与 setMonitor/setClipboard 同口径）。
    setKvm: function (partial) { return callNative('tdSetKvm', [JSON.stringify(partial || {})]); },
    setPortals: function () { return Promise.resolve(null); },
    setLayout: function () { return Promise.resolve(null); },
    moveKvm: function () { return Promise.resolve(null); },
    identifyDisplays: function () { return Promise.resolve(null); },
    // #50 键盘标签设置节（swapCtrlCmd/hotkey/lockKeys/emergencyKeys）写入 tdSetKeys。
    setKeys: function (partial) { return callNative('tdSetKeys', [JSON.stringify(partial || {})]); },
    setApp: function () { return Promise.resolve(null); },
    setProximityLock: function () { return Promise.resolve(null); },
    setUpdates: function () { return Promise.resolve(null); },
    skipUpdate: function () { return Promise.resolve(null); },
    unskipUpdate: function () { return Promise.resolve(null); },
    checkUpdates: function () { return Promise.resolve(null); },
    openUpdate: function () { return Promise.resolve(null); },
    openLink: function () { return Promise.resolve(null); },
    // setMonitor = 收屏页的声音/播放设置（volume/mute/pacing/framegen），序列化 JSON 串传 ArkTS。
    setMonitor: function (partial) { return callNative('tdSetMonitor', [JSON.stringify(partial || {})]); },
    // 剪贴板同步已接线：setClipboard 的参数是部分设置对象，序列化成 JSON 串传给 ArkTS
    //（对象字面量经 javaScriptProxy 传参类型不可控，统一走 JSON 字符串）。
    setClipboard: function (partial) { return callNative('tdSetClipboard', [JSON.stringify(partial || {})]); },
    copyHistory: function () { return callNative('tdCopyHistory', arguments); },
    openClip: function () { return Promise.resolve(null); },
    clearHistory: function () { return callNative('tdClearHistory', arguments); },
    history: function () { return Promise.resolve([]); },
    setTab: function () { return Promise.resolve(null); },
    // 多设备开关（#25 M1）：桌面版 multi.js set() = store.write(multi.json) + app.relaunch() + app.quit()（真 Electron 重启，
    // main.js:104 启动时据此切渲染入口）。移植版无 Electron 主进程：桥到 ArkTS tdSetMulti —— 持久化 multi 标志
    //（preferences 'td_multi'）+ 切 Web 入口（windows/app.html ↔ mesh/app.html，ForEach 换键重建 = 等效 app.relaunch）。
    setMulti: function (on) { return callNative('tdSetMulti', [on === true]); },
    // #25 M2（mesh 多设备）：磁贴「使用此设备」/ meshRest 回调 selectPeer → tdSetActivePeer
    //（原版 ipc setActivePeer → hub.select，要求目标已连接）；磁贴 ×/右键 Forget → tdForgetPeer
    //（原版 ipc forgetPeer → hub.forgetPeer：删链路 + 删配对记录）。
    setActivePeer: function (id) { return callNative('tdSetActivePeer', [String(id || '')]); },
    selectPeer: function (id) { return callNative('tdSetActivePeer', [String(id || '')]); },
    forgetPeer: function (id) { return callNative('tdForgetPeer', [String(id || '')]); },
    setModules: function () { return Promise.resolve(null); },
    drop: function () { return Promise.resolve(null); },
    unlocker: function () { return Promise.resolve(null); },
    soundRoute: function () { return Promise.resolve(null); },
    deckSave: function () { return Promise.resolve(null); },
    relaunch: function () { return Promise.resolve(null); },
    setEncoder: function () { return Promise.resolve(null); },
    // #51 音频标签设置节（receive/send/volume/muteLocal 等）写入 tdSetAudio —— ArkTS 持久化('td_settings')
    // + buildState 全节回显（与 setKvm/setClipboard 同口径，JSON 串传参）。
    setAudio: function (partial) { return callNative('tdSetAudio', [JSON.stringify(partial || {})]); },
    camera: function () { return Promise.resolve(null); },
    setPads: function () { return Promise.resolve(null); },
    phoneMedia: function () { return Promise.resolve(null); },
    phoneBtPick: function () { return Promise.resolve(null); },
    setTerminal: function () { return Promise.resolve(null); },
    setRemote: function () { return Promise.resolve(null); },
    setReZume: function () { return Promise.resolve(null); },
    rezumeDo: function () { return Promise.resolve(null); },
    openTerminal: function () { return Promise.resolve(null); },
    setupSshd: function () { return Promise.resolve(null); },
    // #51 文件共享标签设置节（mountMac/dropToMac/acceptFromMac/shortcuts/edgeDrag/plain/clipReceived 等）
    // 写入 tdSetFiles —— ArkTS 持久化('td_settings') + buildState 全节回显。
    setFiles: function (partial) { return callNative('tdSetFiles', [JSON.stringify(partial || {})]); },
    setDrive: function () { return Promise.resolve(null); },
    pickDriveFolder: function () { return Promise.resolve(null); },
    resetDriveFolder: function () { return Promise.resolve(null); },
    openDriveFolder: function () { return Promise.resolve(null); },
    folderShare: function () { return Promise.resolve(null); },
    folderDevices: function () { return Promise.resolve(null); },
    cancelDrop: function () { return Promise.resolve(null); },
    pauseSend: function () { return Promise.resolve(null); },
    resumeSend: function () { return Promise.resolve(null); },
    forgetSend: function () { return Promise.resolve(null); },
    clearFiles: function () { return Promise.resolve(null); },
    showFileShelf: function () { return Promise.resolve(null); },
    revealDrop: function () { return Promise.resolve(null); },
    // #51 文件共享「共享此设备文件夹」= files.shareOn（原版 ipc.js:328 smb.setShareOn），
    // 与 setFiles 同节，序列化 JSON 串传 ArkTS。
    setShareOn: function (on) { return callNative('tdSetFiles', [JSON.stringify({ shareOn: on === true })]); },
    chooseReceivedFolder: function () { return Promise.resolve(null); },
    resetReceivedFolder: function () { return Promise.resolve(null); },
    openReceivedFolder: function () { return Promise.resolve(null); },
    chooseShareFolder: function () { return Promise.resolve(null); },
    removeShare: function () { return Promise.resolve(null); },
    openMacDrive: function () { return Promise.resolve(null); },
    listApps: function () { return Promise.resolve(null); },
    launchApp: function () { return Promise.resolve(null); },
    pinApp: function () { return Promise.resolve(null); },
    // #52 hmos 形态无 pcScreen RTC 共享路径（多显示器/vdd），共享屏幕页的主开关/分段/目标行
    // 在此映射到本机真实存在的 phone.mirror 管线（#22/#30）：开=发 phone.mirror {open:true}，关=停止。
    // 页内编码器相关设置（maxHeight/mbps/fps）持久化 localStorage 并经 tdPcScreenCfg 桥给 ArkTS，
    // PhoneShare.startPipeline 以它与 viewer 请求取 min 作上限（关联页内设置）。
    setPcScreen: function (partial) {
      try {
        var cur = JSON.parse(localStorage.getItem('td.pcScreenCfg') || '{}');
        var merged = Object.assign(cur, partial || {});
        localStorage.setItem('td.pcScreenCfg', JSON.stringify(merged));
      } catch (e) {}
      return callNative('tdPcScreenCfg', [JSON.stringify(partial || {})]);
    },
    setPcScreenMode: function (mode) {
      var open = !(mode === 'off' || mode === false);
      // 乐观回显：先翻本地 STATE 的主开关，ArkTS 往返推送后再以权威值校正。
      try { window.__tdPushState({ pcScreen: Object.assign({}, STATE.pcScreen, { mode: open ? 'mirror' : 'off' }) }); } catch (e) {}
      return callNative('tdPhoneScreen', [open]);
    },
    setPcScreenTarget: function (id, choice) {
      return api.setPcScreenMode(choice && choice.mode);
    },
    connectPhone: function () { return Promise.resolve(null); },
    disconnectPhone: function () { return Promise.resolve(null); },
    // #50 手机节（input/inputPicked）写入 tdSetPhone。
    setPhone: function (partial) { return callNative('tdSetPhone', [JSON.stringify(partial || {})]); },
    setMount: function () { return Promise.resolve(null); },
    phoneMount: function () { return Promise.resolve(null); },
    phoneUnmount: function () { return Promise.resolve(null); },
    phonePair: function () { return Promise.resolve(null); },
    // 手机镜像触发（#22）：渲染层 api.phoneScreen(open) → ArkTS 发 phone.mirror {open}（手机→GT37），
    // 请 GT37 开/关镜像窗口。open 归一化为布尔再传，TDHmos 缺失时 callNative 静默降级。
    phoneScreen: function (open) { return callNative('tdPhoneScreen', [open === true]); },
    phoneCamera: function () { return Promise.resolve(null); },
    takePhoto: function () { return Promise.resolve(null); },
    scanDocument: function () { return Promise.resolve(null); },
    phoneListCameras: function () { return Promise.resolve(null); },
    phoneOpenApp: function () { return Promise.resolve(null); },
    phoneCloseView: function () { return Promise.resolve(null); },
    phoneRetry: function () { return Promise.resolve(null); },
    phoneScreenAct: function () { return Promise.resolve(null); },
    phoneAppMenu: function () { return Promise.resolve(null); },
    phoneInstallFull: function () { return Promise.resolve(null); },
    phoneInstallApps: function () { return Promise.resolve(null); },
    phoneAssets: function () { return Promise.resolve({ wallpaper: "", apps: [] }); },
    setPcApps: function () { return Promise.resolve(null); },
    setMacApps: function () { return Promise.resolve(null); },
    installVdd: function () { return Promise.resolve(null); },
    removeVdd: function () { return Promise.resolve(null); },
    checkFirewall: function () { return Promise.resolve(null); },
    fixFirewall: function () { return Promise.resolve(null); },
    setStartup: function () { return Promise.resolve(null); },
    // #50 网络节（bleInput）写入 tdSetNet。
    setNet: function (partial) { return callNative('tdSetNet', [JSON.stringify(partial || {})]); },
    netCancel: function () { return Promise.resolve(null); },
    netLocation: function () { return Promise.resolve(null); },
    openBluetoothSettings: function () { return Promise.resolve(null); },
    netWifi: function () { return Promise.resolve(null); },
    netJoinHotspot: function () { return Promise.resolve(null); },
    sendFiles: function () { return Promise.resolve(null); },
    // #42 手机→电脑发送文件（#42 接线）：桥到 ArkTS tdPickSendFiles —— 原生 DocumentViewPicker
    // 选文件（URI）→ Index.pickSendFiles → core.filesSend（file.offer→accept→chunk→end→done，主链路）。
    // 原版 Electron 路径（mesh/ipc.js:268 dialog.showOpenDialog → sendFiles 按 win32 绝对路径过滤
    // → fileDrop）在 ArkWeb 不适用：picker 返回的是文档 URI 而非绝对路径，会被 path.win32.isAbsolute
    // 过滤干净，故直接绕开 ipc.js 的路径处理，发送逻辑全部在原生 Files.ets。
    chooseSendFiles: function () { return callNative('tdPickSendFiles', []); },
    pathsOf: function () { return []; },
    // #51 通知标签设置节（send/receive/hideText/batteryAlerts 等）写入 tdSetNotifs ——
    // ArkTS 持久化('td_settings') + buildState 全节回显（与 setKvm/setClipboard 同口径）。
    setNotifs: function (partial) { return callNative('tdSetNotifs', [JSON.stringify(partial || {})]); },
    muteNotifApp: function () { return Promise.resolve(null); },
    clearNotifHistory: function () { return Promise.resolve(null); },
    openNotifiedApp: function () { return Promise.resolve(null); },
    webSet: function () { return Promise.resolve(null); },
    webNewCode: function () { return Promise.resolve(null); },
    webAllow: function () { return Promise.resolve(null); },
    webChooseFolder: function () { return Promise.resolve(null); },
    webForget: function () { return Promise.resolve(null); },
    webDisconnect: function () { return Promise.resolve(null); },
    webRename: function () { return Promise.resolve(null); },
    webSendText: function () { return Promise.resolve(null); },
    webSendFiles: function () { return Promise.resolve(null); },
    webChooseFiles: function () { return Promise.resolve(null); },
    webDeleteItem: function () { return Promise.resolve(null); },
    webClearChat: function () { return Promise.resolve(null); },
    webStopScreen: function () { return Promise.resolve(null); },
    webStopCam: function () { return Promise.resolve(null); },
    webShowScr: function () { return Promise.resolve(null); },
    webAudio: function () { return Promise.resolve(null); },
    webRemotePad: function () { return Promise.resolve(null); },
    webOpenItem: function () { return Promise.resolve(null); },
    webSaveItem: function () { return Promise.resolve(null); },
    webCopy: function () { return Promise.resolve(null); },
    webShareSet: function () { return Promise.resolve(null); },
    webShareFolder: function () { return Promise.resolve(null); },
    webAirplaySet: function () { return Promise.resolve(null); },
    webAirplayStop: function () { return Promise.resolve(null); },
    webAirplayOpt: function () { return Promise.resolve(null); },
    webAirplayCtl: function () { return Promise.resolve(null); },
    padState: function () { /* no-op: controller sharing */ },
    // #25 M2.5（mesh 设置页，用户报「自动连接所有设备无法打开」）：mesh 设置节三开关
    // autoJoin/shareLogs/collectLogs（mesh/ui-multi.js:80-84）与 KVM 图跳过开关（:33）。
    // 原版 ipc setMesh → change('mesh', …) = 设置持久化 + push（开关据 s.mesh 回显）；
    // setMapSkip → layoutSync.setSkip（消费方 M3 KVM，此处先持久化 + 回显）。对象统一走 JSON 字符串。
    setMesh: function (partial) { return callNative('tdSetMesh', [JSON.stringify(partial || {})]); },
    setMapSkip: function (on) { return callNative('tdSetMapSkip', [on === true]); },
  };
  // mesh 多设备模式 API 面兜底（#25 M1）：mesh 渲染层（mesh/app.js、mesh/ui-multi.js 等）用到的 API 面
  // 比一对一版宽（selectPeer/setActivePeer/moveOnMap/resetMap/setMapSkip/setMapWhole/setMesh/forgetPeer/
  // iosScreen/netWifi…）。Proxy 兜底：未知方法返回 resolve(null) 的空操作，并各记一次日志
  //（hilog tag=twindesk，前缀 DIAG: MESH-UNSTUBBED:）—— M1 日志即 M2（ArkTS 多链路）的真实 API 面清单。
  var seenUnknown = {};
  window.macshare = new Proxy(api, {
    get: function (target, prop) {
      if (typeof prop === 'symbol') { return target[prop]; }
      if (prop === 'then') { return undefined; } // 防 Promise.resolve(proxy) 把它当 thenable 而挂起
      var v = target[prop];
      if (v !== undefined) { return v; }
      var key = String(prop);
      if (!seenUnknown[key]) {
        seenUnknown[key] = 1;
        try {
          if (window.TDHmos && typeof window.TDHmos.tdhmosDiag === 'function') {
            window.TDHmos.tdhmosDiag('MESH-UNSTUBBED: ' + key);
          }
        } catch (e) {}
      }
      return function () { return Promise.resolve(null); };
    },
  });
  // #50 诊断：window.onerror 在 ArkWeb 拿不到栈（只报 Script error.）。
  // 轮询等 UI.tab 出现后包一层 try/catch：每个标签页 build/render 抛错时把真栈记 hilog（TABERR[页id]:）。
  (function hookTab() {
    if (!window.UI || typeof window.UI.tab !== 'function') { setTimeout(hookTab, 50); return; }
    if (window.__tdTabHooked) { return; }
    window.__tdTabHooked = true;
    var orig = UI.tab;
    UI.tab = function (def) {
      var b = def && def.build;
      if (typeof b === 'function') {
        // 注意：必须 apply(arguments) 全参透传（build(body, page)），只传 body 会丢 page 造成假错。
        def.build = function () {
          var r;
          try {
            r = b.apply(this, arguments);
          } catch (e) {
            try {
              if (window.TDHmos && typeof window.TDHmos.tdhmosDiag === 'function') {
                window.TDHmos.tdhmosDiag('TABERR[' + (def.id || '?') + ']: ' + String((e && e.stack) || e).slice(0, 800));
              }
            } catch (_) {}
            throw e;
          }
          if (typeof r === 'function') {
            return function (s) {
              try {
                return r(s);
              } catch (e) {
                try {
                  if (window.TDHmos && typeof window.TDHmos.tdhmosDiag === 'function') {
                    window.TDHmos.tdhmosDiag('TABRENDER[' + (def.id || '?') + ']: ' + String((e && e.stack) || e).slice(0, 800));
                  }
                } catch (_) {}
                throw e;
              }
            };
          }
          return r;
        };
      }
      return orig.call(UI, def);
    };
  })();
  // 供 ArkWeb 侧通过 runJavaScript 推送 state（主控链路已接线：TwinDeskCore.buildState → 此处）。
  // 合并语义：ArkTS 只推主控链路子集（link/pairing/paired/found/discovery/device/addresses/peer），
  // 静态 STATE 里的设置字段（kvm/clipboard/app 等）原样保留；监听者收到合并结果的深拷贝。
  window.__tdPushState = function (s) {
    if (s && typeof s === 'object') {
      // pcScreen 需嵌套合并：ArkTS buildState 只推 {mode,targets,monitors,vdd} 子集，
      // 顶层浅合并会把桩静态默认里 web 层要读的 extendPx/extendSize/mbps… 整对象顶掉，
      // 致 pc-mac 标签 render 每次状态推送都抛 reading '0'（ui-share.js:220 customSize.set(p.extendPx)）。
      var oldPC = STATE.pcScreen;
      STATE = Object.assign({}, STATE, s);
      if (s.pcScreen) { STATE.pcScreen = Object.assign({}, oldPC || {}, s.pcScreen); }
    }
    var cur = clone();
    for (var i = 0; i < listeners.state.length; i++) { try { listeners.state[i](cur); } catch (e) {} }
  };
  // 收屏信令推送缝（任务 #14）：ArkTS（ScreenSync.ets）经 runJavaScript 把 screen.*/rtc2.* 信令
  // 与 stream.info/screen.state 推给 screen-viewer.js 的 window.__tdScreen.onRtc。
  // screen-viewer.js 未加载时静默丢弃（纯浏览器调试等场景），不抛错。
  window.__tdPushScreen = function (msgJson) {
    try {
      if (window.__tdScreen && typeof window.__tdScreen.onRtc === 'function') {
        window.__tdScreen.onRtc(JSON.parse(msgJson));
      }
    } catch (e) {}
  };
})();

// ── 镜像探针 P3（#21）：ArkWeb 渲染层平台能力检测（只读，不改任何既有行为）──
// 探测 getDisplayMedia（抓屏源）与 VideoEncoder avc1（H.264 编码）是否可用。
// 结果经 tdScreenLog 桥进 hilog（过滤 cn.shaliuxin.twindesk/twindesk 可见）。
(function () {
  function log(msg) {
    try {
      if (window.TDHmos && typeof window.TDHmos.tdScreenLog === 'function') {
        window.TDHmos.tdScreenLog('[probe] P3 ' + msg);
      }
    } catch (e) {}
  }
  function run() {
    var md = navigator.mediaDevices;
    log('getDisplayMedia: ' + ((md && typeof md.getDisplayMedia === 'function') ? 'available' : 'MISSING'));
    if (typeof window.VideoEncoder === 'undefined') {
      log('VideoEncoder: MISSING');
      return;
    }
    var cfgs = ['avc1.42E01E', 'avc1.4D001E', 'avc1.64001E'];
    var i = 0;
    (function next() {
      if (i >= cfgs.length) { return; }
      var cfg = cfgs[i++];
      try {
        window.VideoEncoder.isConfigSupported({ codec: cfg, width: 720, height: 1280, bitrate: 2000000, framerate: 30 })
          .then(function (s) { log('VideoEncoder ' + cfg + ': supported=' + (s && s.supported)); next(); })
          .catch(function (e) { log('VideoEncoder ' + cfg + ': error=' + (e && e.message)); next(); });
      } catch (e) { log('VideoEncoder ' + cfg + ': throw=' + e); next(); }
    })();
  }
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', run);
  } else { run(); }
})();

// #52：原浮动按钮「手机镜像到电脑」已移除——其功能归位到共享屏幕页的主开关
//（见上方 setPcScreenMode 映射：开=phone.mirror {open:true}）。页内设置经
// tdPcScreenCfg 桥接关联编码器上限；启动时从 localStorage 恢复回显并桥给 ArkTS。
(function () {
  function boot() {
    try {
      var saved = JSON.parse(localStorage.getItem('td.pcScreenCfg') || '{}');
      STATE.pcScreen = Object.assign({}, STATE.pcScreen, saved);
      if (window.TDHmos && typeof window.TDHmos.tdPcScreenCfg === 'function') {
        window.TDHmos.tdPcScreenCfg(JSON.stringify(saved));
      }
    } catch (e) {}
  }
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot);
  } else { boot(); }
})();