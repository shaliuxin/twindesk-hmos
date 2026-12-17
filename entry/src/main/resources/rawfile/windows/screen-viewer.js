// TwinDesk — Copyright (C) 2026 inukaasith. GPL-3.0, see LICENSE.
// ArkWeb 平台适配：收屏观看层（任务 #14）。原版由 windows/monitor.js（Monitor 2 渲染层）承担，
// 那里 RTCPeerConnection 跑在独立 Electron 窗口、信令经 preload-monitor.js 的 ipc 桥进出。
// ArkWeb 无独立窗口与 ipc，故把「接收并播放」这一半内联进主页面：
//   · 信令消息（rtc2.offer / rtc2.ice / rtc2.stop / stream.info / screen.state）由 ArkTS
//     （ScreenSync.ets）经 window.__tdScreen 推送进来——对应原版 screen.js 的中继职责；
//   · 应答（rtc2.answer / rtc2.ice）经 window.TDHmos.tdScreenRtc 发回 ArkTS——对应 preload 的 send；
//   · 工具条动作（Extend/Mirror/Stop/FrameGen/FullScreen）同样经 tdScreenRtc 回 ArkTS。
// 信令族用 rtc2.*：GT37（Windows 分享侧）经 windows/sender.js + sender-renderer.js 发出的是
// rtc2.offer/rtc2.ice/rtc2.stop、收 rtc2.answer/rtc2.ice（sender.js:44,140；sender-renderer.js:135,182）。
// 原版 monitor.js 监听 rtc.*/stream.info 是 Mac 角色路径（screen.js 头注释 "answers the Mac's offer"），
// 同是 Windows 角色时 protocol.js 的 ROLE_SWAP 不做名称转换（仅 Mac↔PC 角色互换才换），故此处用 rtc2.*。
// 出处（MLA）：InukaAsith. "windows/monitor.js / windows/sender-renderer.js / windows/screen.js".
// TwinDesk 源码仓库, github.com/InukaAsith/TwinDesk.
(function () {
  'use strict';

  // #14 断点定位：记录加载期错误（经 ArkTS diagWebState 读回，不依赖 TDHmos 通道）。
  window.__svErr = 'none';
  window.__svLoaded = false;
  try {
    window.addEventListener('error', function (ev) {
      try { window.__svErr = (ev.message || 'err') + '@' + (ev.lineno || '?'); } catch (_) {}
    });
  } catch (_) {}

  var T = window.MacShareProtocol.T;
  var host = null;          // 收屏覆盖层根节点（惰性创建）
  var video = null;
  var overlay = null;
  var statsBox = null;
  var audioEl = null;
  var bar = null;
  var btns = null;          // 工具条按钮闭包引用（{id: el}），见 ensureHost 注释
  var streamName = '';
  var streamAudio = false;
  var audioCfg = { on: true, volume: 1 };
  var pacing = 'fast';
  var pc = null;
  var session = null;
  var pending = null;       // 远端 candidate 排队，直到 setRemoteDescription 完成
  var i18n = null;
  // 诊断缝（任务 #14 排障）：关键动作经 tdScreenLog 进 hilog（Index.ets 的 [viewer] 行）。
  function log(msg) {
    try {
      if (window.TDHmos && typeof window.TDHmos.tdScreenLog === 'function') window.TDHmos.tdScreenLog(String(msg));
    } catch (e) {}
  }
  // 应答/ICE 回送用的信令名，跟随收到的 offer 族（swapRole 对称：收 rtc.offer 就回 rtc.answer，
  // 收 rtc2.offer 就回 rtc2.answer）。GT37 是 host、对双向消息做 swapRole，故手机（guest）线上看到的是
  // rtc.* 族而非内部 rtc2.*；手机回送同族，GT37 的 swapIn 再转回 rtc2.* 给 sender.js。
  var sigAnswer = 'rtc.answer';
  var sigIce = 'rtc.ice';

  function t(key, vars) {
    if (!i18n) {
      try { i18n = window.TwinDeskI18n.create(window.TwinDeskI18n.resolveLanguage(localStorage.getItem('td.language'), navigator.language)); }
      catch (e) { i18n = { t: function (k) { return k; } }; }
    }
    return i18n.t(key, vars);
  }

  // ---- pacing（monitor.js:31-36）：fast 零缓冲最低延迟；smooth 约一帧缓冲画面更匀 ----
  function pace(receiver) {
    var fast = pacing === 'fast';
    if ('jitterBufferTarget' in receiver) receiver.jitterBufferTarget = fast ? 0 : 16;
    if ('playoutDelayHint' in receiver) receiver.playoutDelayHint = fast ? 0 : null;
  }

  function setOverlay(key, vars) {
    if (!overlay) return;
    overlay.textContent = key ? t(key, vars) : '';
    overlay.classList.toggle('hidden', !key);
  }

  function closePc() {
    if (pc) { try { pc.close(); } catch (e) {} }
    pc = null;
    session = null;
    pending = null;
    if (video) video.srcObject = null;
    if (audioEl) audioEl.srcObject = null;
  }

  function applyAudio() {
    if (!audioEl) return;
    audioEl.muted = !audioCfg.on || !streamAudio;
    audioEl.volume = audioCfg.volume;
    if (audioEl.srcObject && audioCfg.on) { try { audioEl.play().catch(function () {}); } catch (e) {} }
  }

  // ---- 收流（monitor.js:100-147 的 onOffer，信令换 rtc2 名）----
  function onOffer(msg) {
    closePc();
    var my = (pc = new RTCPeerConnection({ iceServers: [] }));
    session = msg.session;
    var queue = (pending = []);
    // 应答/ICE 回送族 = 收到的 offer 族（swapRole 对称）。'rtc.offer'→'rtc.answer'/'rtc.ice'。
    var offerT = String(msg.t || '');
    sigAnswer = offerT.replace(/\.offer$/, '.answer');
    sigIce = offerT.replace(/\.offer$/, '.ice');
    setOverlay(streamName ? 'Connecting to {name}…' : 'Connecting to the other computer…', { name: streamName });

    my.ontrack = function (e) {
      if (my !== pc) return;
      log('ontrack kind=' + e.track.kind);
      if (e.track.kind === 'video') pace(e.receiver);
      else if ('jitterBufferTarget' in e.receiver) e.receiver.jitterBufferTarget = 0;
      if (e.track.kind === 'audio') {
        audioEl.srcObject = new MediaStream([e.track]);
        applyAudio();
        return;
      }
      video.srcObject = new MediaStream([e.track]);
      try { video.play().catch(function () {}); } catch (e2) {}
    };
    my.onicecandidate = function (e) {
      if (e.candidate && my === pc) sendRtc({ t: sigIce, session: msg.session, candidate: e.candidate.toJSON() });
    };
    my.onconnectionstatechange = function () {
      if (my !== pc) return;
      log('connectionState=' + my.connectionState);
      if (my.connectionState === 'failed') setOverlay('Reconnecting…');
      else if (my.connectionState === 'disconnected') setOverlay('The video connection was interrupted…');
      else if (my.connectionState === 'connected' && video.readyState >= 2) setOverlay('');
    };

    my.setRemoteDescription({ type: 'offer', sdp: msg.sdp }).then(function () {
      if (my !== pc) return;
      pending = null;
      var chain = Promise.resolve();
      queue.forEach(function (c) {
        chain = chain.then(function () {
          if (my !== pc) return;
          return my.addIceCandidate(c).catch(function (err) { console.warn('ice', err.message); });
        });
      });
      return chain;
    }).then(function () {
      if (my !== pc) return;
      return my.createAnswer();
    }).then(function (answer) {
      if (my !== pc || !answer) return;
      return my.setLocalDescription(answer).then(function () {
        if (my !== pc) return;
        sendRtc({ t: sigAnswer, session: msg.session, sdp: my.localDescription.sdp });
      });
    }).catch(function (err) {
      log('offer failed: ' + (err && err.message ? err.message : String(err)));
      console.error('[screen] offer failed', err);
      if (my === pc) setOverlay('Could not start the video: {error}', { error: err.message });
    });
  }

  function onIce(msg) {
    if (!pc || msg.session !== session || !msg.candidate) return;
    if (pending) pending.push(msg.candidate);
    else pc.addIceCandidate(msg.candidate).catch(function (err) { console.warn('ice', err.message); });
  }

  // 应答/候选/工具条动作 → ArkTS（tdScreenRtc），对应原版 preload 的 api.send。
  function sendRtc(m) {
    try {
      if (window.TDHmos && typeof window.TDHmos.tdScreenRtc === 'function') {
        window.TDHmos.tdScreenRtc(JSON.stringify(m));
      }
    } catch (e) {}
  }

  // ---- 覆盖层 DOM（惰性创建；app.css 无这些 id，样式内联注入）----
  // 幂等判据用 isConnected 而非 host 非空：首条信令可能早于 DOMContentLoaded 到达，
  // 那时 document.body 尚不存在，appendChild(body) 会抛异常——若以 host 非空早退，
  // 节点将永远脱离文档（实测 computed display=''、rect 0×0，即「点显示没反应」的根因）。
  function ensureHost() {
    if (host && host.isConnected) return;
    var style = document.createElement('style');
    style.textContent = [
      '#td-screen{position:fixed;inset:0;z-index:9999;background:#000;display:none;}',
      '#td-screen.show{display:block;}',
      '#td-screen video{position:absolute;inset:0;width:100%;height:100%;object-fit:contain;background:#000;}',
      '#td-screen .td-ov{position:absolute;inset:0;display:flex;align-items:center;justify-content:center;color:#9a9fa8;font:16px/1.4 "Segoe UI",system-ui,sans-serif;pointer-events:none;user-select:none;text-align:center;padding:24px;}',
      '#td-screen .td-ov.hidden{display:none;}',
      '#td-screen .td-stats{position:absolute;top:8px;left:8px;margin:0;padding:6px 10px;background:rgba(0,0,0,.7);color:#d8f0d8;font:12px/1.4 Consolas,monospace;pointer-events:none;user-select:none;white-space:pre;display:none;}',
      '#td-screen .td-stats.show{display:block;}',
      '#td-screen .td-bar{position:absolute;top:8px;left:50%;transform:translate(-50%,-64px);transition:transform .18s ease;display:flex;gap:4px;align-items:center;padding:4px;border-radius:8px;background:rgba(32,32,32,.85);backdrop-filter:blur(20px);box-shadow:0 6px 24px rgba(0,0,0,.35),inset 0 0 0 1px rgba(255,255,255,.08);font:12px/1 "Segoe UI",system-ui,sans-serif;color:#f3f3f3;user-select:none;z-index:2;}',
      '#td-screen .td-bar.show{transform:translate(-50%,0);}',
      '#td-screen .td-bar button{all:unset;padding:6px 10px;border-radius:4px;white-space:nowrap;cursor:pointer;}',
      '#td-screen .td-bar button:hover{background:rgba(255,255,255,.1);}',
      '#td-screen .td-bar button.on{background:#0067c0;}',
      '#td-screen .td-bar button[disabled]{opacity:.4;cursor:default;}',
      '#td-screen .td-close{position:absolute;top:8px;right:8px;z-index:3;padding:6px 12px;border:none;border-radius:6px;background:rgba(32,32,32,.85);color:#f3f3f3;font:13px "Segoe UI",system-ui,sans-serif;cursor:pointer;}',
    ].join('\n');
    (document.head || document.documentElement).appendChild(style);

    host = document.createElement('div');
    host.id = 'td-screen';

    video = document.createElement('video');
    video.autoplay = true;
    video.muted = true;
    video.playsInline = true;
    video.setAttribute('playsinline', '');
    video.setAttribute('disablepictureinpicture', '');
    host.appendChild(video);

    audioEl = document.createElement('audio');
    audioEl.autoplay = true;
    host.appendChild(audioEl);

    overlay = document.createElement('div');
    overlay.className = 'td-ov';
    host.appendChild(overlay);

    statsBox = document.createElement('pre');
    statsBox.className = 'td-stats';
    host.appendChild(statsBox);

    bar = document.createElement('div');
    bar.className = 'td-bar';
    // 用闭包引用保存按钮（btns），不用 getElementById：节点尚未入文档树时
    // getElementById 返回 null（null.onclick 抛异常会使 ensureHost 中断，
    // host 永远脱离文档——「点显示没反应」的根因）。
    btns = {};
    ['b-extend|Extend', 'b-mirror|Mirror', 'b-stop|Stop', 'b-fg|Frame generation', 'b-full|Full screen'].forEach(function (spec) {
      var parts = spec.split('|');
      var b = document.createElement('button');
      b.id = parts[0];
      b.textContent = t(parts[1]);
      btns[parts[0]] = b;
      bar.appendChild(b);
    });
    host.appendChild(bar);

    var closeBtn = document.createElement('button');
    closeBtn.className = 'td-close';
    closeBtn.textContent = t('Close');
    closeBtn.onclick = function () { hide(); sendRtc({ t: T.SCREEN_CTL, share: false }); };
    host.appendChild(closeBtn);

    // 原版 monitor.js:155 的兜底：视频真正开始播放即清除覆盖层。
    // 移植版此前缺这一行——connectionState=connected 时 video.readyState 常仍 <2，
    // 且之后状态不再变化，「正在连接 {name}…」会常驻窗口正中。
    // 出处（MLA）：InukaAsith. "windows/monitor.js". TwinDesk 源码仓库, github.com/InukaAsith/TwinDesk.
    video.addEventListener('playing', function () { setOverlay(''); log('video playing: overlay cleared'); });

    btns['b-extend'].onclick = function () { sendRtc({ t: T.SCREEN_CTL, mode: 'extend' }); };
    btns['b-mirror'].onclick = function () { sendRtc({ t: T.SCREEN_CTL, mode: 'mirror' }); };
    btns['b-stop'].onclick = function () { sendRtc({ t: T.SCREEN_CTL, share: false }); };
    btns['b-fg'].onclick = function () {
      var on = !btns['b-fg'].classList.contains('on');
      btns['b-fg'].classList.toggle('on', on);
      sendRtc({ t: 'monitor-ctl', framegen: on });
    };
    btns['b-full'].onclick = function () { sendRtc({ fullScreen: true }); };

    // 工具条：指针到顶边滑入（monitor-bar.js:44-48）。
    var timer = null;
    function later() {
      clearTimeout(timer);
      timer = setTimeout(function () {
        if (!bar.matches(':hover')) bar.classList.remove('show');
      }, 2000);
    }
    host.addEventListener('mousemove', function (e) {
      if (e.buttons || e.clientY > 48) return;
      bar.classList.add('show');
      later();
    });
    bar.addEventListener('mouseleave', later);

    (document.body || document.documentElement).appendChild(host);
    log('ensureHost: connected=' + host.isConnected + ' parent=' + (host.parentNode ? host.parentNode.tagName : 'null') + ' sheets=' + document.styleSheets.length + ' body=' + (document.body ? 'yes' : 'no'));
  }

  function show() {
    ensureHost();
    host.classList.add('show');
    try {
      var cs = getComputedStyle(host);
      log('show: display=' + cs.display + ' pos=' + cs.position + ' conn=' + host.isConnected + ' rect=' + JSON.stringify(host.getBoundingClientRect()) + ' vid=' + (video ? video.readyState + '/' + video.videoWidth : 'null'));
    } catch (e) { log('show: rect err'); }
  }

  function hide() {
    if (host) host.classList.remove('show');
    inReleaseAll(); // 关闭覆盖层时释放仍按住的键/按钮，防被控端按键卡死
    closePc();
    streamName = '';
    setOverlay('');
  }

  // ---- 远控输入捕获（对应上游 monitor-input.js：指针/滚轮/键盘 → in.*，坐标归一化 0–1）----
  // 被控端（桌面版 pcscreen.js:51/63）订阅 RemoteInput.TYPES 并经 helper 注入 OS 级输入，
  // 故鸿蒙侧只需把 in.* 经 TDHmos.tdRemoteInput 送 ArkTS 再发主链路，无需自造协议。
  // 出处（MLA）：InukaAsith. "windows/monitor-input.js / windows/remote-input.js".
  // TwinDesk 源码仓库, github.com/InukaAsith/TwinDesk.
  var inHeldKeys = [];
  var inHeldBtns = {};
  var inPendingMove = null;
  var inRafQueued = false;
  var inLastPos = { x: 0.5, y: 0.5 };
  // DOM MouseEvent/PointerEvent.button → P.BUTTON（protocol.js:471 LEFT:0 RIGHT:1 MIDDLE:2 BACK:3 FORWARD:4）
  var IN_BUTTONS = { 0: 0, 1: 2, 2: 1, 3: 3, 4: 4 };

  function inEnabled() {
    return !!(host && host.classList.contains('show') && video && pc);
  }

  function inSend(m) {
    try {
      if (window.TDHmos && typeof window.TDHmos.tdRemoteInput === 'function') {
        window.TDHmos.tdRemoteInput(JSON.stringify(m));
      }
    } catch (e) { /* 桥不可用时静默：观看端不应因此中断 */ }
  }

  // 视频实际绘制矩形（object-fit: contain 有黑边 letterbox），同 monitor-input.js:28-35。
  function inDrawnRect() {
    var r = video.getBoundingClientRect();
    var vw = video.videoWidth, vh = video.videoHeight;
    if (!vw || !vh || !r.width || !r.height) return null;
    var scale = Math.min(r.width / vw, r.height / vh);
    var w = vw * scale, h = vh * scale;
    return { x: r.left + (r.width - w) / 2, y: r.top + (r.height - h) / 2, w: w, h: h };
  }

  function inNorm(e, clamp) {
    var r = inDrawnRect();
    if (!r) return null;
    var x = (e.clientX - r.x) / r.w;
    var y = (e.clientY - r.y) / r.h;
    var inside = x >= 0 && x <= 1 && y >= 0 && y <= 1;
    if (!inside && !clamp) return null;
    return { x: Math.min(1, Math.max(0, x)), y: Math.min(1, Math.max(0, y)) };
  }

  function inFlushMove() {
    inRafQueued = false;
    if (!inPendingMove || !inEnabled()) { inPendingMove = null; return; }
    inSend({ t: T.IN_MOVE, x: inPendingMove.x, y: inPendingMove.y });
    inLastPos = inPendingMove;
    inPendingMove = null;
  }

  window.addEventListener('pointermove', function (e) {
    if (!inEnabled()) return;
    var p = inNorm(e, Object.keys(inHeldBtns).length > 0);
    if (!p) return;
    inPendingMove = p;
    if (!inRafQueued) { inRafQueued = true; requestAnimationFrame(inFlushMove); }
  });

  window.addEventListener('pointerdown', function (e) {
    if (!inEnabled()) return;
    var b = IN_BUTTONS[e.button];
    var p = inNorm(e, false);
    if (b === undefined || !p) return;
    e.preventDefault();
    inFlushMove();
    inHeldBtns[b] = true;
    inLastPos = p;
    inSend({ t: T.IN_DOWN, x: p.x, y: p.y, b: b });
  });

  window.addEventListener('pointerup', function (e) {
    if (!inEnabled()) return;
    var b = IN_BUTTONS[e.button];
    if (b === undefined || !inHeldBtns[b]) return;
    e.preventDefault();
    var p = inNorm(e, true) || inLastPos;
    inFlushMove();
    delete inHeldBtns[b];
    inLastPos = p;
    inSend({ t: T.IN_UP, x: p.x, y: p.y, b: b });
  });

  window.addEventListener('pointercancel', function (e) {
    if (!inEnabled()) return;
    var b = IN_BUTTONS[e.button];
    if (b === undefined || !inHeldBtns[b]) return;
    delete inHeldBtns[b];
    inSend({ t: T.IN_UP, x: inLastPos.x, y: inLastPos.y, b: b });
  });

  window.addEventListener('wheel', function (e) {
    if (!inEnabled() || !inNorm(e, false)) return;
    e.preventDefault();
    var k = e.deltaMode === 1 ? 40 : e.deltaMode === 2 ? window.innerHeight : 1;
    var dx = e.deltaX * k, dy = e.deltaY * k;
    if (dx || dy) inSend({ t: T.IN_WHEEL, dx: dx, dy: dy });
  }, { passive: false });

  window.addEventListener('keydown', function (e) {
    if (!inEnabled()) return;
    e.preventDefault(); // 拦住 Ctrl+W/Tab 等，别让 ArkWeb 页面自己消费
    if (!e.code) return;
    if (inHeldKeys.indexOf(e.code) < 0) inHeldKeys.push(e.code);
    inSend({ t: T.IN_KEY_DOWN, code: e.code });
  });

  window.addEventListener('keyup', function (e) {
    if (!inEnabled()) return;
    e.preventDefault();
    if (!e.code) return;
    var i = inHeldKeys.indexOf(e.code);
    if (i >= 0) inHeldKeys.splice(i, 1);
    inSend({ t: T.IN_KEY_UP, code: e.code });
  });

  // 失焦/关闭时释放仍按住的键与按钮（同 monitor-input.js:126-134）。
  window.addEventListener('blur', inReleaseAll);
  function inReleaseAll() {
    inPendingMove = null;
    inRafQueued = false;
    var i;
    for (i = 0; i < inHeldKeys.length; i++) inSend({ t: T.IN_KEY_UP, code: inHeldKeys[i] });
    inHeldKeys = [];
    for (var b in inHeldBtns) { inSend({ t: T.IN_UP, x: inLastPos.x, y: inLastPos.y, b: parseInt(b, 10) }); }
    inHeldBtns = {};
  }
  // hide() 时释放远控残留（在 hide 内调用 inReleaseAll，见下）。

  // ---- stats 面板（F9 / monitor.js:159-219）----
  var statsTimer = null;
  var lastIn = null;
  function toggleStats() {
    var on = statsBox.classList.toggle('show') === false ? false : true;
    clearInterval(statsTimer);
    statsTimer = null;
    lastIn = null;
    if (on) {
      updateStats();
      statsTimer = setInterval(function () { updateStats().catch(function () {}); }, 1000);
    }
  }
  function updateStats() {
    if (!pc) { statsBox.textContent = 'no video session'; return Promise.resolve(); }
    var my = pc;
    return my.getStats().then(function (rep) {
      if (my !== pc) return;
      var inb = null, pair = null;
      var byId = new Map();
      rep.forEach(function (r) {
        byId.set(r.id, r);
        if (r.type === 'inbound-rtp' && r.kind === 'video') inb = r;
        if (r.type === 'candidate-pair' && r.nominated && r.state === 'succeeded') pair = r;
      });
      if (!inb) { statsBox.textContent = 'waiting for video…'; return; }
      var now = performance.now();
      var d = function (k) { return lastIn ? (inb[k] || 0) - (lastIn[k] || 0) : 0; };
      var per = function (num, den) { var n = d(num), dn = d(den); return dn > 0 ? (n / dn) * 1000 : 0; };
      var codec = byId.get(inb.codecId);
      var mbps = lastIn ? (d('bytesReceived') * 8) / ((now - lastIn.at) * 1000) : 0;
      statsBox.textContent = [
        (inb.frameWidth || 0) + '×' + (inb.frameHeight || 0) + '  ' + Math.round(inb.framesPerSecond || 0) + ' fps  ' + mbps.toFixed(1) + ' Mbps',
        (codec ? codec.mimeType.replace('video/', '') : '?') + '  decoder ' + (inb.decoderImplementation || '?'),
        'jitter buffer ' + per('jitterBufferDelay', 'jitterBufferEmittedCount').toFixed(0) + ' ms  decode ' + per('totalDecodeTime', 'framesDecoded').toFixed(1) + ' ms',
        'network RTT ' + (pair && pair.currentRoundTripTime != null ? (pair.currentRoundTripTime * 1000).toFixed(0) : '?') + ' ms  lost ' + (inb.packetsLost || 0),
        'dropped ' + (inb.framesDropped || 0) + '  freezes ' + (inb.freezeCount || 0),
      ].join('\n');
      lastIn = Object.assign({ at: now }, inb);
    });
  }

  // ---- 对外入口（ArkTS 经 window.__tdScreen 调用）----
  window.__tdScreen = {
    // 信令消息：{t, ...}。t ∈ stream.info / rtc2.offer / rtc2.ice / rtc2.stop / screen.state。
    onRtc: function (m) {
      if (!m || typeof m.t !== 'string') return;
      log('onRtc t=' + m.t);
      ensureHost();
      switch (m.t) {
        case T.STREAM_INFO:
          streamName = typeof m.name === 'string' ? m.name : '';
          streamAudio = m.audio === true;
          applyAudio();
          if (!pc) setOverlay(streamName ? 'Waiting for {name}…' : 'Waiting for the other computer…', { name: streamName });
          show();
          break;
        case T.RTC2_OFFER:
        case T.RTC_OFFER:
          onOffer(m);
          show();
          break;
        case T.RTC2_ICE:
        case T.RTC_ICE:
          onIce(m);
          break;
        case T.STREAM_STOP:
        case T.RTC2_STOP:
          closePc();
          setOverlay(streamName ? '{name} stopped sharing' : 'The other computer stopped sharing', { name: streamName });
          break;
        case T.SCREEN_STATE:
          // 对端分享状态变化：更新工具条可用性（monitor-bar.js:13-26）。
          applyRemote(m);
          break;
      }
    },
    // 对端 screen.state（{on, mode, remote, modes}）：决定工具条按钮可用性与模式高亮。
    applyRemote: function (r) {
      ensureHost();
      var can = !!(r && r.remote && r.on);
      var modes = (r && r.modes) || [];
      var bExt = document.getElementById('b-extend');
      var bMir = document.getElementById('b-mirror');
      if (bExt) { bExt.hidden = !(modes.indexOf('extend') >= 0); bExt.disabled = !can; bExt.classList.toggle('on', !!(r && r.on && r.mode === 'extend')); }
      if (bMir) { bMir.hidden = !(modes.indexOf('mirror') >= 0); bMir.disabled = !can; bMir.classList.toggle('on', !!(r && r.on && r.mode === 'mirror')); }
      var bStop = document.getElementById('b-stop');
      if (bStop) { bStop.hidden = !(r && r.on); bStop.disabled = !can; }
      if (r && r.on && !pc && !statsTimer) {
        // 对端在分享但还没有流：提示等待。
        setOverlay(r.remote ? 'Starting the screen over there…' : 'Not sharing. Turn on sharing over there.');
      }
    },
    // 音频设置（{on, volume}）与 pacing（{pacing, framegen}）。
    setAudio: function (a) { audioCfg = a || audioCfg; applyAudio(); },
    setPacing: function (p) {
      var was = pacing;
      pacing = p && ['smooth', 'steady'].indexOf(p.pacing) >= 0 ? p.pacing : 'fast';
      if (pacing !== was && pc) {
        pc.getReceivers().forEach(function (r) { if (r.track && r.track.kind === 'video') pace(r); });
      }
      var bFg = document.getElementById('b-fg');
      if (bFg) bFg.classList.toggle('on', !!(p && p.framegen));
    },
    show: show,
    hide: hide,
    toggleStats: toggleStats,
    // 是否正在显示（ArkTS 查询）。
    isVisible: function () { return !!(host && host.classList.contains('show')); },
  };
  window.__svLoaded = true;
})();