// TwinDesk 协议栈 —— 剪贴板同步（1:1 主控 → 主机，文本）。
// 移植自原版 windows/clip.js（1:1 路径）与 shared/clipqueue.js（离线队列）。
// 出处（MLA）：InukaAsith. "windows/clip.js / shared/clipqueue.js". TwinDesk 源码仓库, github.com/InukaAsith/TwinDesk.
//
// 线格式（逐字段核对 windows/clip.js）：
//   发送   {t:'clip', text}                              clip.js:211
//          （1:1 不带 ts/o——混合逻辑时钟仅 mesh 变体 windows/mesh/clip.js 使用，此处不移植）
//   策略   {t:'clip.policy', accept, images, queue}        clip.js:109（queue 恒 true：对端理解 clip.queue）
//   索取   {t:'clip.request'}                               clip.js:232（对端仅在内容变化时回 clip）
//   离线   {t:'clip.queue', items:[{text,at}]}              clipqueue.js:38
//
// 语义（与原版一致）：
//   · 「最后复制获胜」：收端只应用比已知最新复制更新的条目（1:1 靠 lastSent/lastReceived +
//     ECHO_MS=3s 回声/重复抑制实现；混合逻辑时钟是 mesh 的事）。
//   · 默认关闭（opt-in）：settings.js:115 enabled 默认 false；send/receive 默认 true，
//     mode 默认 'instant'，skipConcealed 默认 true，maxKB 默认 256，historySize 默认 20，
//     queue 默认 true，queueLatest 默认 false（settings.js:114-127）。
//   · 发送门槛（clip.js:186-218）：enabled && send && 已连接 && peerAccepts && 大小 ≤ maxKB*1024
//     && clipAllowed（256KB UTF-8）；与 lastSent/lastReceived 相同则不发。
//   · 接收门槛（clip.js:165-182）：enabled && receive && clipAllowed；3s 内同文回声/重复只写一次。
//
// 平台偏差（如实记录）：
// 1. 本地剪贴板监听：原版 Windows 用原生 helper 事件 / 500ms 轮询；鸿蒙用
//    pasteboard.on('update')（API 7+，@ohos.pasteboard.d.ts:1107）事件订阅，比轮询省电。
// 2. 读取本地剪贴板需 ohos.permission.READ_PASTEBOARD（system_basic 级受限权限，
//    user_grant，API 11+，@ohos.pasteboard.d.ts / PermissionDefinitions.json 实测）。
//    DevEco/AGC 自动签名的调试 Profile 不含该权限 ACL（p7b 实测 acls.allowed-acls=[]），
//    声明它装机即 9568289（GridCraft/RustDesk 前作同结论）。故 module.json5 不声明：
//    · 无权限时 getDataSync().getPrimaryText() 实测不抛 201 而返回空串（RustDesk 前作
//      真机实测，SessionPage.ets:431-433 注释），两种失败形态（201 异常 / 空读）都检测；
//    · 检测到读取被管控即置 readPermDenied，Index.ets 亮出 PasteButton 安全控件兜底
//      （点击授予临时免权读取窗口，窗口到灭屏/切后台为止——RustDesk 前作同机制）；
//    · 写入（接收方向）setData 不需要任何权限，不受影响。
// 3. skipConcealed（密码管理器隐藏项）与 otp.isQuiet（一次性验证码过滤）是 Electron/Windows
//    侧概念，鸿蒙无对应 API：设置项保留，行为等同关闭（clip.js:194,199 的跳过逻辑不适用）。
// 4. 'switch' 模式（切换电脑时发送）：原版绑 Monitor 窗口 focus/blur（screen.js:390-391）；
//    此处映射为页面显示/隐藏（Index.onPageShow → syncOnShow，onPageHide → request）。
// 5. 图片同步（clip.image，10MB PNG）不在本任务范围：clip.policy 如实报 images:false，
//    UI 的图片行因 imageSupport:false 自动隐藏。
// 6. clipqueue.js 的 _flushQueue 上游门槛有笔误（clip.js:278 `!state === 'connected'` 恒 false）；
//    本移植按意图实现（要求已连接），不复制笔误。

import { pasteboard, BusinessError } from '@kit.BasicServicesKit';
import { abilityAccessCtrl, Permissions, PermissionRequestResult } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  TD_CLIP_MAX_BYTES, TD_CLIP_QUEUE_MAX, TD_CLIP_QUEUE_MAX_BYTES, MsgType,
  tdClipAllowed, tdUtf8Bytes,
} from './Protocol';

const DOMAIN: number = 0xFF00;
const STORE_NAME: string = 'td_clip';
const KEY_SETTINGS: string = 'settings';
const ECHO_MS: number = 3000;      // clip.js:13：3s 内同文回声/重复抑制
const PREVIEW: number = 300;       // clip.js:16：历史项预览截断
const PERM_READ: Permissions = 'ohos.permission.READ_PASTEBOARD';

// 剪贴板设置（原版 settings.js:114-127 的 clipboard 节）。
export class TdClipSettings {
  enabled: boolean = false;
  send: boolean = true;
  receive: boolean = true;
  images: boolean = false;          // 图片同步未移植，恒 false（偏差 5）
  mode: string = 'instant';         // 'instant' | 'switch'
  skipConcealed: boolean = true;    // 未移植（偏差 3），仅保存偏好
  maxKB: number = 256;
  historySize: number = 20;
  queue: boolean = true;
  queueLatest: boolean = false;
}

// 历史项（文本）：原版 clip.js:160 {dir, at, text, size}；UI 经 itemView 读 {dir, at, size, text}。
export class TdClipItem {
  dir: string = '';                // 'out' | 'in'
  at: number = 0;
  size: number = 0;
  text: string = '';
}

// 离线队列项（clipqueue.js:17 {text, at}）。
export class TdClipQItem {
  text: string = '';
  at: number = 0;
}

export class TdClipSync {
  private ctx: Context | null = null;
  private selfId: string = '';
  private sendFn: ((msg: Record<string, Object>) => boolean) | null = null;
  private connectedFn: (() => boolean) | null = null;
  private changedFn: (() => void) | null = null;

  private settings: TdClipSettings = new TdClipSettings();
  private lastSent: string = '';          // clip.js lastSync.sent
  private sentAt: number = 0;
  private lastReceived: string = '';      // clip.js lastSync.received
  private receivedAt: number = 0;
  private peerAccepts: boolean = true;    // 对端最后一个 clip.policy 的 accept
  private lastSkip: string = '';
  private history: TdClipItem[] = [];     // 新在前（clip.js:160 unshift）
  private queueItems: TdClipQItem[] = []; // 离线队列，旧在前（clipqueue.js:16）
  private generation: number = 0;
  private readSequence: number = 0;
  private watching: boolean = false;
  private readPermDenied: boolean = false; // 读取被权限管控（201 或空读）后置位，亮 PasteButton 兜底
  private lastChangeCount: number = -1;    // pasteboard 变更计数：变了却读不到内容 = 被管控
  private updateCb: (() => void) | null = null;

  // ---- 生命周期 ----

  // selfId = 本机设备 id（历史项归属）；sendFn 经 Link 已认证路径发送；
  // connectedFn 报会话是否 connected；changedFn 触发状态重推。
  init(ctx: Context, selfId: string,
    sendFn: (msg: Record<string, Object>) => boolean,
    connectedFn: () => boolean,
    changedFn: () => void): void {
    this.ctx = ctx;
    this.selfId = selfId;
    this.sendFn = sendFn;
    this.connectedFn = connectedFn;
    this.changedFn = changedFn;
    this._loadSettings();
    this._startWatch();
  }

  stop(): void {
    this._stopWatch();
  }

  // ---- 设置（原版 applySettings，clip.js:97-105）----

  // partial：渲染层 api.setClipboard 的部分更新（{enabled} / {mode} / {maxKB} …）。
  applySettings(partial: Record<string, Object>): void {
    this.readSequence++;
    const before: boolean = this.settings.enabled;
    this._mergeSettings(partial);
    const n: number = this.settings.historySize;
    if (n < this.history.length) {
      this.history.length = n;
    }
    this._saveSettings();
    this._sendPolicy();
    // 开启时确保读权限（偏差 2）：原版 Windows 无需权限，鸿蒙 READ_PASTEBOARD 需动态申请。
    if (this.settings.enabled && !before) {
      this._ensureReadPermission();
    } else if (this.settings.enabled && this.readPermDenied) {
      this._ensureReadPermission(); // 被拒后用户再开一次，再给一次机会
    }
    this._changed();
  }

  // 部分更新的合并与钳制（settings.js:23 bool/num 钳制语义）。
  private _mergeSettings(p: Record<string, Object>): void {
    const s: TdClipSettings = this.settings;
    if (typeof p['enabled'] === 'boolean') { s.enabled = p['enabled'] as boolean; }
    if (typeof p['send'] === 'boolean') { s.send = p['send'] as boolean; }
    if (typeof p['receive'] === 'boolean') { s.receive = p['receive'] as boolean; }
    if (typeof p['queue'] === 'boolean') { s.queue = p['queue'] as boolean; }
    if (typeof p['queueLatest'] === 'boolean') { s.queueLatest = p['queueLatest'] as boolean; }
    if (typeof p['skipConcealed'] === 'boolean') { s.skipConcealed = p['skipConcealed'] as boolean; }
    if (typeof p['images'] === 'boolean') { s.images = p['images'] as boolean; }
    if (p['mode'] === 'switch') { s.mode = 'switch'; } else if (p['mode'] === 'instant') { s.mode = 'instant'; }
    if (typeof p['maxKB'] === 'number') {
      const v: number = Math.round(p['maxKB'] as number);
      s.maxKB = Math.min(Math.max(v, 1), TD_CLIP_MAX_BYTES / 1024);
    }
    if (typeof p['historySize'] === 'number') {
      const v: number = Math.round(p['historySize'] as number);
      s.historySize = Math.min(Math.max(v, 0), 100);
    }
  }

  private _loadSettings(): void {
    if (!this.ctx) {
      return;
    }
    try {
      const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: STORE_NAME });
      const raw: string = store.getSync(KEY_SETTINGS, '') as string;
      if (raw) {
        const m: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
        this._mergeSettings(m);
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_loadSettings: ${(e as Error).message}`);
    }
  }

  private _saveSettings(): void {
    if (!this.ctx) {
      return;
    }
    try {
      const s: TdClipSettings = this.settings;
      const rec: Record<string, Object> = {
        'enabled': s.enabled, 'send': s.send, 'receive': s.receive, 'images': s.images,
        'mode': s.mode, 'skipConcealed': s.skipConcealed, 'maxKB': s.maxKB,
        'historySize': s.historySize, 'queue': s.queue, 'queueLatest': s.queueLatest,
      };
      const store: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: STORE_NAME });
      store.putSync(KEY_SETTINGS, JSON.stringify(rec));
      store.flush();
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_saveSettings: ${(e as Error).message}`);
    }
  }

  // ---- 本地剪贴板监听（偏差 1：事件订阅替代轮询）----

  private _startWatch(): void {
    if (this.watching) {
      return;
    }
    try {
      const cb: () => void = () => { this._onUpdate(); };
      this.updateCb = cb;
      // on/off 是 SystemPasteboard 实例方法（@ohos.pasteboard.d.ts:1107/1129），非命名空间方法。
      pasteboard.getSystemPasteboard().on('update', cb);
      this.watching = true;
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `pasteboard.on(update): ${(e as Error).message}`);
    }
  }

  private _stopWatch(): void {
    if (!this.watching) {
      return;
    }
    try {
      if (this.updateCb) {
        pasteboard.getSystemPasteboard().off('update', this.updateCb);
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `pasteboard.off(update): ${(e as Error).message}`);
    }
    this.watching = false;
    this.updateCb = null;
  }

  // 剪贴板任何变化（含本端写入的回声）：已连接且 instant 模式 → 发送；否则入离线队列。
  private _onUpdate(): void {
    const c: TdClipSettings = this.settings;
    if (!c.enabled || !c.send) {
      return;
    }
    const connected: boolean = this.connectedFn ? this.connectedFn() : false;
    if (connected) {
      if (c.mode === 'instant') {
        this.sendIfChanged('instant');
      }
      // 'switch' 模式：不在复制时发送，等页面显示（Index.onPageShow → syncOnShow）。
    } else {
      this._queueNow(); // 原版 useHelper 的离线分支（clip.js:92）：没人收 → 入队
    }
  }

  // ---- 发送（clip.js sendIfChanged:186-218，文本路径）----

  // 返回是否已发送/已抑制（原版返回 true 的语义：内容已处理，无需重试）。
  sendIfChanged(why: string): boolean {
    let c: TdClipSettings = this.settings;
    hilog.info(DOMAIN, 'twindesk', `[clip] sendIfChanged(${why}): enabled=${c.enabled} send=${c.send} connected=${this.connectedFn ? this.connectedFn() : false} peerAccepts=${this.peerAccepts}`);
    if (!c.enabled || !c.send) {
      return false;
    }
    const connected: boolean = this.connectedFn ? this.connectedFn() : false;
    if (!connected) {
      return false;
    }
    if (!this.peerAccepts) {
      this._skip("{name} doesn't accept {me}'s clipboard");
      return false;
    }
    const generation: number = this.generation;
    const sequence: number = ++this.readSequence;
    let text: string = '';
    try {
      text = this._readText();
    } catch (e) {
      return false;
    }
    // 读取期间设置可能变了：重查（clip.js:196）。
    c = this.settings;
    if (generation !== this.generation || sequence !== this.readSequence
      || !c.enabled || !c.send || !this.peerAccepts
      || !(this.connectedFn && this.connectedFn())) {
      return false;
    }
    if (!text) {
      return false; // 图片路径未移植（偏差 5）；空文本无可发送
    }
    if (text === this.lastSent || text === this.lastReceived) {
      return true; // 与上次发/收相同：不再发（clip.js:198）
    }
    const size: number = tdUtf8Bytes(text).length;
    if (size > c.maxKB * 1024 || !tdClipAllowed(text)) {
      this.lastSent = text;
      this._skip('skipped ' + Math.round(size / 1024) + ' KB (over ' + c.maxKB + ' KB)');
      return true;
    }
    const msg: Record<string, Object> = { 't': MsgType.CLIP, 'text': text };
    if (!this._send(msg)) {
      return false;
    }
    this.lastSent = text;
    this.sentAt = Date.now();
    this._remember('out', text, Date.now());
    this.lastSkip = '';
    this._changed();
    return true;
  }

  // 读本地剪贴板文本。权限管控有两种失败形态，都检测（偏差 2）：
  // ① SDK 文档称无 READ_PASTEBOARD 时 getDataSync 抛 201（d.ts:1301-1306）；
  // ② RustDesk 前作真机实测返回空串不抛（SessionPage.ets:431-433 注释）。
  // 判据「changeCount 前进了却读不到内容」= 被管控 → 置位并亮 PasteButton 兜底。
  private _readText(): string {
    try {
      const pb: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
      const cc: number = pb.getChangeCount();
      const data: pasteboard.PasteData = pb.getDataSync();
      const text: string = data.getPrimaryText();
      hilog.info(DOMAIN, 'twindesk', `[clip] read: changeCount=${cc} textLen=${text ? text.length : 0} denied=${this.readPermDenied}`);
      if (text && this.readPermDenied) {
        // 读到非空内容 = 临时免权窗口已打开（PasteButton 点击后）或日后 ACL 生效：
        // 清兜底标志，发送方向恢复全自动。
        this.readPermDenied = false;
        this._changed();
      } else if (!text && cc > 0 && cc !== this.lastChangeCount) {
        // 变更计数前进却读不到文本：被权限管控成空数据（RustDesk 前作实测形态）。
        // 注意：剪贴板只有图片无文本时也会落到这里（图片同步未移植，偏差 5），
        // 属可接受误报——PasteButton 点击仍由系统校验，不影响正确性。
        this._markReadDenied('empty read with changeCount advanced');
      }
      this.lastChangeCount = cc;
      return text;
    } catch (e) {
      if ((e as BusinessError).code === 201) {
        this._markReadDenied('getDataSync threw 201');
      }
      return '';
    }
  }

  // 置位只一次：日志一次 + 重推状态（Index.ets 据此亮出 PasteButton 安全控件）。
  private _markReadDenied(why: string): void {
    if (this.readPermDenied) {
      return;
    }
    this.readPermDenied = true;
    hilog.warn(DOMAIN, 'twindesk', `[clip] read gated (${why}): send direction needs PasteButton`);
    this._changed();
  }

  // ---- 接收 ----

  // clip 消息（clip.js _onClip:165-182）。
  onClip(m: Record<string, Object>): void {
    const c: TdClipSettings = this.settings;
    const raw: Object | undefined = m['text'];
    if (typeof raw !== 'string') {
      return; // clipAllowed 要求 string（原版 P.clipAllowed 同判）
    }
    const text: string = raw as string;
    if (!c.enabled || !c.receive || !tdClipAllowed(text)) {
      return;
    }
    const now: number = Date.now();
    // 本端刚发出的内容回流（回声）：不处理，避免 Win+V 式重复（clip.js:171）。
    if (text === this.lastSent && now - this.sentAt < ECHO_MS) {
      return;
    }
    // 同一复制连续两次（手机侧应用与 scrcpy 各报一次）：只写一次（clip.js:173）。
    const again: boolean = text === this.lastReceived && now - this.receivedAt < ECHO_MS;
    this.receivedAt = now;
    this.readSequence++;
    if (!again) {
      try {
        pasteboard.getSystemPasteboard().setData(pasteboard.createPlainTextData(text));
      } catch (e) {
        hilog.warn(DOMAIN, 'twindesk', `clip write: ${(e as Error).message}`);
        return;
      }
    }
    this.lastReceived = text;
    this._remember('in', text, now);
    this._changed();
  }

  // clip.policy（clip.js:59-64）：对端是否接受本端剪贴板；queue:true 时冲刷离线队列。
  onPolicy(m: Record<string, Object>): void {
    this.peerAccepts = m['accept'] !== false;
    if (m['queue'] === true && m['accept'] !== false) {
      this._flushQueue();
    }
    this._changed();
  }

  // clip.request（clip.js:72）：对端索取——仅在内容变化时回（sendIfChanged 内部判重）。
  onRequest(): void {
    this.sendIfChanged('request');
  }

  // clip.queue（clip.js _onQueue:287-302）：对端离开期间的复制 → 本端 Recent；
  // queueLatest 开启时最新一条上剪贴板。
  onQueue(m: Record<string, Object>): void {
    const c: TdClipSettings = this.settings;
    if (!c.enabled || !c.receive) {
      return;
    }
    const items: TdClipQItem[] = this._itemsOf(m);
    if (!items.length) {
      return;
    }
    for (const x of items) {
      this._remember('in', x.text, x.at);
    }
    if (c.queueLatest) {
      const last: string = items[items.length - 1].text;
      let same: boolean = false;
      try {
        same = this._readText() === last;
      } catch (e) {
        same = false;
      }
      if (!same) {
        try {
          pasteboard.getSystemPasteboard().setData(pasteboard.createPlainTextData(last));
        } catch (e) {
          hilog.warn(DOMAIN, 'twindesk', `queueLatest write: ${(e as Error).message}`);
        }
      }
      this.lastReceived = last;
      this.receivedAt = Date.now();
    }
    this._changed();
  }

  // 会话建立（clip.js:65-71）：换代、清回声状态、发策略。
  onWelcome(): void {
    this.generation++;
    this.lastSent = '';
    this.lastReceived = '';
    this.sentAt = 0;
    this.receivedAt = 0;
    this.peerAccepts = true;
    this.readSequence++;
    this.applySettings({});
  }

  // 会话断开（clip.js:73-77）：换代，进行中的发送作废。
  onClosed(): void {
    this.generation++;
    this.readSequence++;
  }

  // 'switch' 模式：页面显示时发送（偏差 4，对应原版 Monitor focus → sendIfChanged）。
  syncOnShow(): void {
    const c: TdClipSettings = this.settings;
    if (!c.enabled || !c.send || c.mode !== 'switch') {
      return;
    }
    this.sendIfChanged('switch');
  }

  // 'switch' 模式：页面隐藏时向对端索取（对应原版 Monitor blur → request，screen.js:391）。
  syncOnHide(): void {
    const c: TdClipSettings = this.settings;
    if (!c.enabled || !c.receive) {
      return;
    }
    const connected: boolean = this.connectedFn ? this.connectedFn() : false;
    if (connected) {
      this._send({ 't': MsgType.CLIP_REQUEST });
    }
  }

  // ---- PasteButton 兜底（偏差 2；安全控件为原生 ArkUI 组件，须由 Index.ets 呈现）----

  // 同步是否开启（Index.ets 组合兜底按钮显示条件用）。
  isEnabled(): boolean {
    return this.settings.enabled;
  }

  // 读取是否被权限管控（true 时 Index.ets 应亮出 PasteButton）。
  isReadPermBlocked(): boolean {
    return this.readPermDenied;
  }

  // PasteButton 点击授权成功（PasteButtonOnClickResult.SUCCESS）后调用：
  // 在系统授予的临时免权窗口内读取当前剪贴板并按正常规则发送。
  // 窗口持续到灭屏/切后台（RustDesk 前作实测），窗口期内自动同步亦恢复正常。
  pasteButtonRead(): void {
    this.sendIfChanged('paste-button');
  }

  // ---- Recent 历史（clip.js _remember:150-163 / copyHistory:242-255 / clearHistory:257-260）----

  private _remember(dir: string, text: string, at: number): void {
    // 出/入互斥清零（clip.js:153 #223）：有进说明对端状态变了，重新复制必须能再发。
    if (dir === 'in') {
      this.lastSent = '';
    } else {
      this.lastReceived = '';
    }
    const n: number = this.settings.historySize;
    if (!n) {
      return;
    }
    this.history = this.history.filter((h: TdClipItem): boolean => h.text !== text || h.dir !== dir);
    const item: TdClipItem = new TdClipItem();
    item.dir = dir;
    item.at = at;
    item.text = text;
    item.size = tdUtf8Bytes(text).length;
    this.history.unshift(item);
    if (this.history.length > n) {
      this.history.length = n;
    }
  }

  // 把 Recent 第 index 项放回剪贴板（随后按正常规则发出，clip.js:242-255）。
  copyHistory(index: number): void {
    const h: TdClipItem | undefined = this.history[index];
    if (!h) {
      return;
    }
    try {
      pasteboard.getSystemPasteboard().setData(pasteboard.createPlainTextData(h.text));
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `copyHistory: ${(e as Error).message}`);
      return;
    }
    this.readSequence++;
    if (this.lastSent === h.text) {
      this.lastSent = '';
    }
    if (this.lastReceived === h.text) {
      this.lastReceived = '';
    }
  }

  clearHistory(): void {
    this.history = [];
    this._changed();
  }

  // ---- 离线队列（clipqueue.js ClipQueue + clip.js _queueNow/_flushQueue）----

  // 离线期间的复制入队（clip.js:265-273）：仅内存，maxKB 限单条，50 条/1MB 总量。
  private _queueNow(): void {
    const c: TdClipSettings = this.settings;
    if (!c.enabled || !c.send || c.queue === false) {
      return;
    }
    const connected: boolean = this.connectedFn ? this.connectedFn() : false;
    if (connected) {
      return;
    }
    let text: string = '';
    try {
      text = this._readText();
    } catch (e) {
      return;
    }
    if (!text || !tdClipAllowed(text)) {
      return;
    }
    if (this._queueAdd(text, c.maxKB)) {
      this._changed();
    }
  }

  private _queueAdd(text: string, maxKB: number): boolean {
    if (typeof text !== 'string' || !text || !tdClipAllowed(text)
      || tdUtf8Bytes(text).length > maxKB * 1024) {
      return false;
    }
    const last: TdClipQItem | undefined = this.queueItems[this.queueItems.length - 1];
    if (last && last.text === text) {
      return false;
    }
    this.queueItems = this.queueItems.filter((x: TdClipQItem): boolean => x.text !== text);
    const item: TdClipQItem = new TdClipQItem();
    item.text = text;
    item.at = Date.now();
    this.queueItems.push(item);
    while (this.queueItems.length > TD_CLIP_QUEUE_MAX) {
      this.queueItems.shift();
    }
    while (this.queueItems.length > 1 && this._queueBytes() > TD_CLIP_QUEUE_MAX_BYTES) {
      this.queueItems.shift();
    }
    return true;
  }

  private _queueBytes(): number {
    let n: number = 0;
    for (const x of this.queueItems) {
      n += tdUtf8Bytes(x.text).length;
    }
    return n;
  }

  // 对端 policy 说 queue 且接受：把离线队列发出（clip.js:276-283，门槛按意图实现——偏差 6）。
  private _flushQueue(): void {
    const c: TdClipSettings = this.settings;
    if (!c.enabled || !c.send || !this.queueItems.length) {
      return;
    }
    const connected: boolean = this.connectedFn ? this.connectedFn() : false;
    if (!connected) {
      return;
    }
    const items: TdClipQItem[] = this.queueItems;
    this.queueItems = [];
    const recs: Record<string, Object>[] = [];
    for (const x of items) {
      const rec: Record<string, Object> = { 'text': x.text, 'at': x.at };
      recs.push(rec);
    }
    const msg: Record<string, Object> = { 't': MsgType.CLIP_QUEUE, 'items': recs };
    if (!this._send(msg)) {
      this.queueItems = items; // 发送失败：放回（clip.js:280）
      return;
    }
    for (const x of items) {
      this._remember('out', x.text, x.at);
    }
    this._changed();
  }

  // clip.queue 消息校验（clipqueue.js itemsOf:49-61）：取尾部 MAX 条，逐条过 clipAllowed/大小。
  private _itemsOf(m: Record<string, Object>): TdClipQItem[] {
    const rawList: Object | undefined = m['items'];
    if (!Array.isArray(rawList)) {
      return [];
    }
    const arr: Object[] = rawList as Object[];
    const tail: Object[] = arr.length > TD_CLIP_QUEUE_MAX ? arr.slice(arr.length - TD_CLIP_QUEUE_MAX) : arr;
    const out: TdClipQItem[] = [];
    let total: number = 0;
    for (const x of tail) {
      if (!x || typeof x !== 'object') {
        continue;
      }
      const rec: Record<string, Object> = x as Record<string, Object>;
      const text: Object | undefined = rec['text'];
      if (typeof text !== 'string' || !text || !tdClipAllowed(text)) {
        continue;
      }
      total += tdUtf8Bytes(text).length;
      if (total > TD_CLIP_QUEUE_MAX_BYTES) {
        break;
      }
      const item: TdClipQItem = new TdClipQItem();
      item.text = text;
      const at: Object | undefined = rec['at'];
      item.at = (typeof at === 'number' && (at as number) > 0 && (at as number) <= Date.now() + 60000)
        ? (at as number) : Date.now();
      out.push(item);
    }
    return out;
  }

  // ---- 策略与发送 ----

  // clip.js:107-110：accept = enabled&&receive；images 如实 false（偏差 5）；queue 恒 true。
  private _sendPolicy(): void {
    const c: TdClipSettings = this.settings;
    const msg: Record<string, Object> = {
      't': MsgType.CLIP_POLICY,
      'accept': !!(c.enabled && c.receive),
      'images': false,
      'queue': true,
    };
    this._send(msg);
  }

  private _send(msg: Record<string, Object>): boolean {
    if (this.sendFn) {
      const ok: boolean = this.sendFn(msg);
      hilog.info(DOMAIN, 'twindesk', `[clip] send t=${String(msg['t'] || '')}: ok=${ok}`);
      return ok;
    }
    return false;
  }

  private _skip(why: string): void {
    if (this.lastSkip === why) {
      return;
    }
    hilog.info(DOMAIN, 'twindesk', `[clip] skip: ${why}`);
    this.lastSkip = why;
    this._changed();
  }

  private _changed(): void {
    if (this.changedFn) {
      this.changedFn();
    }
  }

  // ---- 状态视图（buildState 的 clipboard 节；字段名与 ui-clipboard.js / ui-feed.js 读取处对应）----

  view(): Record<string, Object> {
    const c: TdClipSettings = this.settings;
    const hist: Record<string, Object>[] = [];
    for (const h of this.history) {
      // itemView（clipimage.js:460-463）文本路径：{dir, at, size, text(≤300)}。
      const rec: Record<string, Object> = {
        'dir': h.dir, 'at': h.at, 'size': h.size,
        'text': h.text.length > PREVIEW ? h.text.slice(0, PREVIEW) : h.text,
      };
      hist.push(rec);
    }
    const out: Record<string, Object> = {
      'enabled': c.enabled, 'send': c.send, 'receive': c.receive, 'images': false,
      'mode': c.mode, 'skipConcealed': c.skipConcealed, 'maxKB': c.maxKB,
      'historySize': c.historySize, 'queue': c.queue, 'queueLatest': c.queueLatest,
      'peerAccepts': this.peerAccepts, 'peerImages': false, 'imageSupport': false,
      'lastSkip': this.lastSkip, 'queued': this.queueItems.length, 'history': hist,
    };
    return out;
  }

  // 读权限动态申请（偏差 2）。user_grant：弹系统授权框；被拒则发送方向降级。
  private _ensureReadPermission(): void {
    if (!this.ctx) {
      return;
    }
    try {
      const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      const perms: Permissions[] = [PERM_READ];
      atManager.requestPermissionsFromUser(this.ctx, perms).then((result: PermissionRequestResult) => {
        const granted: boolean = result.authResults.length > 0 && result.authResults[0] === 0;
        hilog.info(DOMAIN, 'twindesk', `[clip] READ_PASTEBOARD request: granted=${granted}`);
        if (!granted) {
          this.readPermDenied = true;
        }
      }).catch((e: Error) => {
        hilog.warn(DOMAIN, 'twindesk', `[clip] requestPermissionsFromUser: ${e.message}`);
      });
    } catch (e) {
      hilog.warn(DOMAIN, 'twindesk', `_ensureReadPermission: ${(e as Error).message}`);
    }
  }
}