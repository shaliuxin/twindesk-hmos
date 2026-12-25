// PhoneHome.ets — 手机端界面（#37-P1：核心闭环）。
//
// 移植来源：上游 InukaAsith/TwinDesk v3.3.3 的 android/ Jetpack Compose 应用
// （本地 twindesk-src/ 子树，106 个 Kotlin 文件）：
//   - BottomBar.kt：浮动底部标签栏（圆角药丸、选中高亮、放不下时横向滚动）；
//   - MainActivity.kt OverviewPage（:614）：hero 卡 + 配对进行中卡 + 附近设备列表；
//   - MainActivity.kt peers/bottom 逻辑（:175-213）：连接后概览优先、设备管理；
//   - ClipboardPage（:1591）：同步状态 + 历史列表。
//
// 形态路由：FormFactor.ets 判定 Compact（phone 恒 Compact；2in1 窗口 <600vp）时
// Index.ets 路由到这里；其余形态走桌面 Web 界面。协议栈（TwinDeskCore）独立于
// 界面，切换不掉链路。
//
// 动作接线：PhoneActions 由 Index.ets 构造并绑定 TwinDeskCore 的同名桥接方法
// （pair/connectAddress/confirmCode/…，与 windows/ipc.js handler 一一对应）。
// 收屏观看（WebRTC 视频）、通话/短信/照片/文件页依赖对应协议通道与渲染组件，
// 属 P2 范围（桌面宽窗口形态已有完整 Web 界面承载）。

import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0xFF00;
const TAG: string = 'PhoneHome';

// 界面动作集（Index.ets 绑定到 TwinDeskCore；缺省空实现，绑定前点击无副作用）。
export class PhoneActions {
  pair: (target: string) => void = (): void => {};
  connectAddress: (text: string) => void = (): void => {};
  refreshFound: () => void = (): void => {};
  confirmCode: () => void = (): void => {};
  cancelPair: () => void = (): void => {};
  connectAgain: () => void = (): void => {};
  disconnect: () => void = (): void => {};
  forget: () => void = (): void => {};
  setActivePeer: (id: string) => void = (): void => {};
  forgetPeer: (id: string) => void = (): void => {};
  copyHistory: (index: number) => void = (): void => {};
  clearHistory: () => void = (): void => {};
  copyText: (text: string) => void = (): void => {};
  phoneScreen: (open: boolean) => void = (): void => {};
  // #37-P2：收屏观看——临时切桌面 UI 打开收屏覆盖层（screen-viewer.js WebRTC 播放）。
  watchScreen: () => void = (): void => {};
  // #37-P2：发送文件（手机→PC）——Index.ets 绑 DocumentViewPicker，选完 URI 交 core.filesSend。
  sendFiles: () => void = (): void => {};
  // #37-P2：导出已收文件（另存为）——Index.ets 绑 DocumentViewPicker.save，把沙箱文件写到用户选定位置。
  exportReceived: (index: number) => void = (): void => {};
}

@Component
export struct PhoneHome {
  // 状态 JSON（TwinDeskCore.buildState 的序列化；Index.ets 的 pushState 回调注入）。
  @Prop @Watch('onStateChange') stateJson: string = '';
  // 形态信息（更多页展示，供真机验证切换规则）。
  @Prop deviceType: string = '';
  @Prop widthVp: number = 0;
  @Prop widthClass: string = '';
  // 动作集（Index.ets 构造注入）。
  actions: PhoneActions = new PhoneActions();

  @State selected: number = 0;
  @State addrText: string = '';
  @State sendText: string = '';
  @State mirrorOn: boolean = false;
  private wasConnected: boolean = false;

  // 底部标签（对应安卓 bottom()：连接前后内容一致，概览页自身按连接态换内容）。
  // #37-P2 新增「文件」页（PC→手机接收，协议 shared/protocol.js:161-167 + Files.kt:263-440）。
  // P2 描述性对齐批：通话/短信/照片/声音/媒体五页（上游 MainActivity.kt:996-1059/1816 + MediaPage.kt:56；
  // 短信/照片页在安卓端本就是描述性状态页，通话/声音的功能件属系统级/重工程，标注待移植）。
  private tabs: string[] = ['概览', '设备', '剪贴板', '文件', '通话', '短信', '照片', '声音', '媒体', '更多'];

  // ===== 状态解析（ArkTS 严格模式，逐层判型，不用 any）=====

  private asRecord(v: Object | null | undefined): Record<string, Object> | null {
    if (v && typeof v === 'object') {
      return v as Record<string, Object>;
    }
    return null;
  }

  private asArray(v: Object | null | undefined): Object[] {
    if (v && Array.isArray(v)) {
      return v as Object[];
    }
    return [];
  }

  private str(v: Object | null | undefined): string {
    if (v === null || v === undefined) {
      return '';
    }
    return String(v);
  }

  private num(v: Object | null | undefined): number {
    const n: number = Number(v);
    return isFinite(n) ? n : 0;
  }

  private parsed(): Record<string, Object> | null {
    if (!this.stateJson) {
      return null;
    }
    try {
      return this.asRecord(JSON.parse(this.stateJson) as Object);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `state parse: ${(e as Error).message}`);
      return null;
    }
  }

  private rec(st: Record<string, Object> | null, key: string): Record<string, Object> | null {
    return st ? this.asRecord(st[key]) : null;
  }

  private arr(st: Record<string, Object> | null, key: string): Object[] {
    return st ? this.asArray(st[key]) : [];
  }

  private val(st: Record<string, Object> | null, key: string): string {
    if (!st) {
      return '';
    }
    return this.str(st[key]);
  }

  // 连接判定（对齐安卓 core.host != null || peer.connected）：peers 里有已连接项。
  private isConnected(): boolean {
    const st: Record<string, Object> | null = this.parsed();
    if (!st) {
      return false;
    }
    const peers: Object[] = this.arr(st, 'peers');
    for (let i = 0; i < peers.length; i++) {
      const p: Record<string, Object> | null = this.asRecord(peers[i]);
      if (p && p['connected'] === true) {
        return true;
      }
    }
    return false;
  }

  // 状态推送：连接态翻转时按安卓 App() 逻辑自动切页（未连接停在设备页，
  // 连接成功自动跳概览；断开回设备页）。
  onStateChange(): void {
    const connected: boolean = this.isConnected();
    if (connected && !this.wasConnected && this.selected === 1) {
      this.selected = 0;
      hilog.info(DOMAIN, TAG, 'connected -> overview');
    } else if (!connected && this.wasConnected && this.selected === 0) {
      this.selected = 1;
      hilog.info(DOMAIN, TAG, 'disconnected -> devices');
    }
    this.wasConnected = connected;
  }

  // ===== 通用构建块（对应 Ui.kt 的 Primary/Secondary 按钮语义）=====

  @Builder
  accentButton(label: string, danger: boolean, onClick: () => void) {
    Text(label)
      .fontSize(14)
      .fontWeight(FontWeight.Medium)
      .fontColor(danger ? '#FF3B30' : Color.White)
      .padding({ left: 14, right: 14, top: 7, bottom: 7 })
      .borderRadius(10)
      .backgroundColor(danger ? Color.White : '#0A84FF')
      .border({ width: danger ? 1 : 0, color: danger ? '#FF3B30' : Color.Transparent })
      .onClick(() => onClick())
  }

  // ===== 概览页（对应安卓 OverviewPage，MainActivity.kt:614）=====
  @Builder
  overviewPage() {
    Scroll() {
      Column({ space: 12 }) {
        Text('概览')
          .fontSize(26).fontWeight(FontWeight.Bold)
          .width('100%')
        // Hero：本机身份 + 链路（对应安卓 HeroCard/HeroBody 的主控子集）。
        this.heroCard();
        // 配对进行中（对应安卓 OverviewPage 的 pairing 卡，MainActivity.kt:640-668）。
        if (this.pairingRec() !== null) {
          this.pairingCard();
        }
        // 已连接：对端电脑卡（断开/忘记/重连）；未连接：附近电脑 + 地址配对。
        if (this.isConnected()) {
          this.connectedCard();
        } else {
          this.nearbyCard();
        }
        // 已配对设备一览（mesh 多设备）。
        this.peersCard();
        Text('收屏观看入口在「更多」页，文件接收在底部「文件」页；通话、短信、照片、声音、媒体页属后续范围。')
          .fontSize(12).fontColor('#AEAEB2')
          .width('100%')
          .padding({ top: 4, bottom: 8 })
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
  }

  // hero：本机名/ID/地址 + 链路状态行（state/rtt/transport）。
  @Builder
  heroCard() {
    Column({ space: 6 }) {
      Text(this.deviceTitle())
        .fontSize(18).fontWeight(FontWeight.Bold)
        .fontColor(Color.White)
        .width('100%')
      Text(this.linkLine())
        .fontSize(14)
        .fontColor(Color.White)
        .width('100%')
      Text(this.addressLine())
        .fontSize(12)
        .fontColor('#FFFFFFB2')
        .width('100%')
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor('#0A84FF')
    .alignItems(HorizontalAlign.Start)
  }

  private deviceTitle(): string {
    const st: Record<string, Object> | null = this.parsed();
    const name: string = this.val(st, 'deviceName');
    const dev: Record<string, Object> | null = this.rec(st, 'device');
    const id: string = dev ? this.str(dev['id']) : '';
    return `本机：${name || '未知'}（ID ${id || '?'}）`;
  }

  private linkLine(): string {
    const st: Record<string, Object> | null = this.parsed();
    const link: Record<string, Object> | null = this.rec(st, 'link');
    if (!link) {
      return '链路：未连接';
    }
    const state: string = this.str(link['state']);
    const rtt: number = this.num(link['rtt']);
    const parts: string[] = [state || '未连接'];
    if (rtt > 0) {
      parts.push(`${rtt} ms`);
    }
    const peer: string = this.str(link['macName']);
    if (peer) {
      parts.push(peer);
    }
    return `链路：${parts.join(' · ')}`;
  }

  private addressLine(): string {
    const st: Record<string, Object> | null = this.parsed();
    const addrs: Object[] = this.arr(st, 'addresses');
    if (addrs.length === 0) {
      return '本机地址：无网络';
    }
    const first: string = this.str(addrs[0]);
    return `本机地址：${first}${addrs.length > 1 ? ` 等 ${addrs.length} 个` : ''}`;
  }

  private pairingRec(): Record<string, Object> | null {
    const st: Record<string, Object> | null = this.parsed();
    return this.rec(st, 'pairing');
  }

  // 配对进行中卡（对应安卓 OverviewPage pairing 卡：code 阶段大码 + 确认，
  // failed 显错误，其余显示阶段文案；MainActivity.kt:640-668）。
  @Builder
  pairingCard() {
    Column({ space: 10 }) {
      Text(this.pairingTitle())
        .fontSize(15).fontColor('#1C1C1E')
        .width('100%')
      if (this.pairingPhase() === 'code') {
        Text(this.pairingCode())
          .fontSize(36).fontWeight(FontWeight.Bold)
          .fontColor('#0A84FF')
          .letterSpacing(4)
          .width('100%')
        Text('确认电脑端显示同一组码后点「码一致」。')
          .fontSize(12).fontColor('#8A8A8E')
          .width('100%')
        Row({ space: 8 }) {
          this.accentButton('码一致', false, (): void => { this.actions.confirmCode(); });
          this.accentButton('取消', true, (): void => { this.actions.cancelPair(); });
        }
      } else if (this.pairingPhase() === 'failed') {
        Text(this.pairingError())
          .fontSize(14).fontColor('#FF3B30')
          .width('100%')
        Row() {
          this.accentButton('好', true, (): void => { this.actions.cancelPair(); });
        }
      } else {
        Text(this.pairingHint())
          .fontSize(14).fontColor('#8A8A8E')
          .width('100%')
        Row() {
          this.accentButton('取消', true, (): void => { this.actions.cancelPair(); });
        }
      }
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  private pairingPhase(): string {
    const p: Record<string, Object> | null = this.pairingRec();
    return p ? this.str(p['phase']) : '';
  }

  private pairingTitle(): string {
    const p: Record<string, Object> | null = this.pairingRec();
    const name: string = p ? this.str(p['macName']) : '';
    if (this.pairingPhase() === 'failed') {
      return '配对失败';
    }
    return `正在与 ${name || '设备'} 配对`;
  }

  private pairingCode(): string {
    const p: Record<string, Object> | null = this.pairingRec();
    const code: string = p ? this.str(p['code']) : '';
    if (code.length >= 6) {
      return `${code.slice(0, 3)} ${code.slice(3)}`;
    }
    return code || '—';
  }

  private pairingError(): string {
    const p: Record<string, Object> | null = this.pairingRec();
    return p ? (this.str(p['error']) || '未知错误') : '';
  }

  private pairingHint(): string {
    const phase: string = this.pairingPhase();
    if (phase === 'waiting') {
      return '等待电脑端确认…';
    }
    if (phase === 'starting') {
      return '正在发起…';
    }
    return '正在连接…';
  }

  // 已连接：对端卡（重连/断开/忘记；对应安卓 ComputerCard 的主控子集）。
  @Builder
  connectedCard() {
    Column({ space: 10 }) {
      Text(this.sessionTitle())
        .fontSize(15).fontColor('#1C1C1E')
        .width('100%')
      Row({ space: 8 }) {
        this.accentButton('重新连接', false, (): void => { this.actions.connectAgain(); });
        this.accentButton('断开', true, (): void => { this.actions.disconnect(); });
        this.accentButton('忘记', true, (): void => { this.actions.forget(); });
      }
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  private sessionTitle(): string {
    const st: Record<string, Object> | null = this.parsed();
    const sess: Record<string, Object> | null = this.rec(st, 'session');
    if (sess) {
      const name: string = this.str(sess['name']);
      const os: string = this.str(sess['os']);
      return `已连接：${name || '未知'}${os ? `（${os}）` : ''}`;
    }
    return '链路状态';
  }

  // 未连接：附近电脑列表（发现层）+ 按地址配对（对应安卓 OverviewPage 的 Nearby 卡）。
  @Builder
  nearbyCard() {
    Column({ space: 10 }) {
      Row() {
        Text('附近的电脑')
          .fontSize(15).fontWeight(FontWeight.Medium)
          .fontColor('#1C1C1E')
          .layoutWeight(1)
        Text(this.discoveryLine())
          .fontSize(12).fontColor('#8A8A8E')
      }
      .width('100%')
      if (this.arr(this.parsed(), 'found').length === 0) {
        Text('正在寻找电脑…在电脑上打开 TwinDesk，保持同一 Wi-Fi。')
          .fontSize(13).fontColor('#8A8A8E')
          .width('100%')
      } else {
        ForEach(this.arr(this.parsed(), 'found'), (item: Object) => {
          this.foundRow(item);
        }, (item: Object, index: number) => index.toString() + ':' + this.foundKey(item))
      }
      Row() {
        this.accentButton('刷新', false, (): void => { this.actions.refreshFound(); });
      }
      .width('100%')
      // 按地址配对（对应安卓 OverviewPage 的 Pair by address）。
      Row({ space: 8 }) {
        TextInput({ placeholder: '192.168.1.20 或 地址:端口', text: this.addrText })
          .fontSize(14)
          .layoutWeight(1)
          .backgroundColor('#F2F2F7')
          .borderRadius(10)
          .onChange((v: string) => {
            this.addrText = v;
          })
        this.accentButton('配对', false, (): void => {
          const t: string = this.addrText.trim();
          if (t) {
            this.actions.connectAddress(t);
          }
        });
      }
      .width('100%')
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  private discoveryLine(): string {
    const st: Record<string, Object> | null = this.parsed();
    const disc: Record<string, Object> | null = this.rec(st, 'discovery');
    if (!disc) {
      return '';
    }
    const on: boolean = disc['on'] === true;
    const err: string = this.str(disc['error']);
    if (err) {
      return err;
    }
    return on ? '发现中' : '发现未启用';
  }

  private foundKey(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? this.str(rec['id']) : '';
  }

  @Builder
  foundRow(item: Object) {
    Row({ space: 8 }) {
      Column({ space: 2 }) {
        Text(this.foundName(item))
          .fontSize(15).fontColor('#1C1C1E')
        Text(this.foundSub(item))
          .fontSize(12).fontColor('#8A8A8E')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      this.accentButton('配对', false, (): void => {
        this.actions.pair(this.foundId(item));
      });
    }
    .width('100%')
    .padding({ top: 8, bottom: 8 })
  }

  private foundId(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? this.str(rec['id']) : '';
  }

  private foundName(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? (this.str(rec['name']) || '未知') : '未知';
  }

  private foundSub(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    if (!rec) {
      return '';
    }
    const os: string = this.str(rec['os']);
    const addr: string = this.str(rec['address']);
    return `${os || '?'} · ${addr || ''}`;
  }

  // 已配对设备一览（对应安卓 peers 列表 + setActivePeer/forgetPeer 语义）。
  @Builder
  peersCard() {
    Column({ space: 8 }) {
      Text('已配对设备')
        .fontSize(13).fontColor('#8A8A8E')
        .width('100%')
      if (this.arr(this.parsed(), 'peers').length === 0) {
        Text('暂无已配对设备。')
          .fontSize(13).fontColor('#8A8A8E')
          .width('100%')
      } else {
        ForEach(this.arr(this.parsed(), 'peers'), (item: Object, index: number) => {
          this.peerRow(item, index);
        }, (item: Object, index: number) => index.toString() + ':' + this.peerKey(item))
      }
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  private peerKey(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? this.str(rec['id']) : '';
  }

  @Builder
  peerRow(item: Object, index: number) {
    Row({ space: 8 }) {
      Column({ space: 2 }) {
        Text(this.peerName(item))
          .fontSize(15).fontColor('#1C1C1E')
        Text(this.peerSub(item))
          .fontSize(12).fontColor('#8A8A8E')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      if (this.peerSelected(item)) {
        Text('当前')
          .fontSize(12).fontColor('#0A84FF')
          .padding({ left: 8, right: 8, top: 4, bottom: 4 })
          .borderRadius(8)
          .backgroundColor('#0A84FF1A')
      }
      this.accentButton('使用', false, (): void => {
        this.actions.setActivePeer(this.peerId(item));
      });
      this.accentButton('忘记', true, (): void => {
        this.actions.forgetPeer(this.peerId(item));
      });
    }
    .width('100%')
    .padding({ top: 8, bottom: 8 })
  }

  private peerId(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? this.str(rec['id']) : '';
  }

  private peerName(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? (this.str(rec['name']) || '未知') : '未知';
  }

  private peerSub(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    if (!rec) {
      return '';
    }
    const os: string = this.str(rec['os']);
    const state: string = this.str(rec['state']);
    const rtt: number = this.num(rec['rtt']);
    const addr: string = this.str(rec['address']);
    const parts: string[] = [os || '?', state || '—'];
    if (rtt > 0) {
      parts.push(`${rtt} ms`);
    }
    if (addr) {
      parts.push(addr);
    }
    return parts.join(' · ');
  }

  private peerSelected(item: Object): boolean {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return !!rec && rec['selected'] === true;
  }

  // ===== 设备页（完整设备管理：发现列表 + 地址配对 + peers + 刷新）=====
  @Builder
  devicesPage() {
    Scroll() {
      Column({ space: 12 }) {
        Row() {
          Text('设备')
            .fontSize(26).fontWeight(FontWeight.Bold)
            .layoutWeight(1)
          Text('刷新')
            .fontSize(14).fontColor('#0A84FF')
            .onClick(() => { this.actions.refreshFound(); })
        }
        .width('100%')
        this.nearbyCard();
        this.peersCard();
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
  }

  // ===== 剪贴板页（对应安卓 ClipboardPage，MainActivity.kt:1591）=====
  @Builder
  clipboardPage() {
    Scroll() {
      Column({ space: 12 }) {
        Text('剪贴板')
          .fontSize(26).fontWeight(FontWeight.Bold)
          .width('100%')
        // 同步状态（clip.view()：enabled/send/receive/mode/queue）。
        this.clipStatusCard();
        // 发送文本（core.copyText 写系统剪贴板，同步开启时随同步规则送出）。
        this.clipSendCard();
        // 历史（clip.view().history：{dir, at, size, text}）。
        this.clipHistoryCard();
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
  }

  @Builder
  clipStatusCard() {
    Column({ space: 6 }) {
      Text(this.clipStatusLine())
        .fontSize(14).fontColor('#1C1C1E')
        .width('100%')
      Text(this.clipQueueLine())
        .fontSize(12).fontColor('#8A8A8E')
        .width('100%')
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  private clipStatusLine(): string {
    const st: Record<string, Object> | null = this.parsed();
    const clip: Record<string, Object> | null = this.rec(st, 'clipboard');
    if (!clip) {
      return '剪贴板：—';
    }
    const enabled: boolean = clip['enabled'] === true;
    const send: boolean = clip['send'] === true;
    const receive: boolean = clip['receive'] === true;
    const mode: string = this.str(clip['mode']);
    return `同步：${enabled ? '开启' : '关闭'}（发${send ? '开' : '关'} / 收${receive ? '开' : '关'}，模式 ${mode || '—'}）`;
  }

  private clipQueueLine(): string {
    const st: Record<string, Object> | null = this.parsed();
    const clip: Record<string, Object> | null = this.rec(st, 'clipboard');
    const queue: number = clip ? this.num(clip['queue']) : 0;
    const hist: number = clip ? this.asArray(clip['history']).length : 0;
    return `队列 ${queue} 项 · 历史 ${hist} 条`;
  }

  @Builder
  clipSendCard() {
    Column({ space: 8 }) {
      Text('发送文本到对端')
        .fontSize(13).fontColor('#8A8A8E')
        .width('100%')
      Row({ space: 8 }) {
        TextInput({ placeholder: '输入文本后点发送', text: this.sendText })
          .fontSize(14)
          .layoutWeight(1)
          .backgroundColor('#F2F2F7')
          .borderRadius(10)
          .onChange((v: string) => {
            this.sendText = v;
          })
        this.accentButton('发送', false, (): void => {
          const t: string = this.sendText.trim();
          if (t) {
            this.actions.copyText(t);
            this.sendText = '';
          }
        });
      }
      .width('100%')
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  clipHistoryCard() {
    Column({ space: 8 }) {
      Row() {
        Text('历史')
          .fontSize(13).fontColor('#8A8A8E')
          .layoutWeight(1)
        if (this.clipHistory().length > 0) {
          Text('清空')
            .fontSize(13).fontColor('#FF3B30')
            .onClick(() => { this.actions.clearHistory(); })
        }
      }
      .width('100%')
      if (this.clipHistory().length === 0) {
        Text('暂无历史。同步开启后，收发文本会记录在此。')
          .fontSize(13).fontColor('#8A8A8E')
          .width('100%')
      } else {
        ForEach(this.clipHistory(), (item: Object, index: number) => {
          this.clipHistoryRow(item, index);
        }, (item: Object, index: number) => index.toString())
      }
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  private clipHistory(): Object[] {
    const st: Record<string, Object> | null = this.parsed();
    const clip: Record<string, Object> | null = this.rec(st, 'clipboard');
    return clip ? this.asArray(clip['history']) : [];
  }

  @Builder
  clipHistoryRow(item: Object, index: number) {
    Row({ space: 8 }) {
      Column({ space: 2 }) {
        Text(this.clipHistoryText(item))
          .fontSize(14).fontColor('#1C1C1E')
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.clipHistoryMeta(item))
          .fontSize(11).fontColor('#AEAEB2')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Text('复制')
        .fontSize(13).fontColor('#0A84FF')
        .onClick(() => { this.actions.copyHistory(index); })
    }
    .width('100%')
    .padding({ top: 6, bottom: 6 })
  }

  private clipHistoryText(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? (this.str(rec['text']) || '(空)') : '(空)';
  }

  private clipHistoryMeta(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    if (!rec) {
      return '';
    }
    const dir: string = this.str(rec['dir']);
    const size: number = this.num(rec['size']);
    return `${dir === 'in' ? '收' : '发'} · ${size} B`;
  }

  // ===== 文件页（#37-P2：PC → 手机接收，读 buildState files 节）=====
  // 协议出处：shared/protocol.js:161-167 + android/Files.kt:263-440（TwinDeskCore 接线见其注释）。

  private filesRec(): Record<string, Object> | null {
    const st: Record<string, Object> | null = this.parsed();
    return this.rec(st, 'files');
  }

  private filesActive(): Object[] {
    const f: Record<string, Object> | null = this.filesRec();
    return f ? this.asArray(f['active']) : [];
  }

  private filesReceived(): Object[] {
    const f: Record<string, Object> | null = this.filesRec();
    // 键名 receivedList（2026-12-25 修复）：files.received 上游语义是「接收文件夹路径」
    // 字符串（main.js:1697 receivedDir），渲染层当路径显示；已收数组移到了 receivedList。
    return f ? this.asArray(f['receivedList']) : [];
  }

  // 字节数人类可读（B/KB/MB/GB，1024 进制）。
  private fmtBytes(n: number): string {
    if (n < 1024) {
      return `${n} B`;
    }
    if (n < 1024 * 1024) {
      return `${(n / 1024).toFixed(1)} KB`;
    }
    if (n < 1024 * 1024 * 1024) {
      return `${(n / (1024 * 1024)).toFixed(1)} MB`;
    }
    return `${(n / (1024 * 1024 * 1024)).toFixed(2)} GB`;
  }

  private timeLabel(at: number): string {
    if (at <= 0) {
      return '';
    }
    const d: Date = new Date(at);
    const hh: string = d.getHours().toString().padStart(2, '0');
    const mm: string = d.getMinutes().toString().padStart(2, '0');
    return `${hh}:${mm}`;
  }

  @Builder
  filesPage() {
    Scroll() {
      Column({ space: 12 }) {
        Text('文件')
          .fontSize(26).fontWeight(FontWeight.Bold)
          .width('100%')
        // 落盘目录 + 平台偏差说明。
        this.filesDirCard();
        // 发送方向（手机→电脑）：选择文件发送 + 已发列表。
        this.filesSendCard();
        // 在收进度（active：{name,size,got}）。
        if (this.filesActive().length > 0) {
          this.filesActiveCard();
        }
        // 已收列表（receivedList：{name,size,path,at,ok}，上限 50 条）。
        this.filesReceivedCard();
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
  }

  @Builder
  filesDirCard() {
    Column({ space: 6 }) {
      Text('落盘目录')
        .fontSize(13).fontColor('#8A8A8E')
        .width('100%')
      Text(this.filesDirLine())
        .fontSize(12).fontColor('#1C1C1E')
        .width('100%')
        .copyOption(CopyOptions.LocalDevice)
      Text('鸿蒙应用无系统下载目录（MediaStore）权限，收到的文件存应用私有沙箱（上方路径），系统文件管理器看不到——点已收文件右侧「导出」可另存到任意位置。发送方向：选中文件由电脑端 TwinDesk 接收，落盘在电脑的下载文件夹。')
        .fontSize(11).fontColor('#AEAEB2')
        .width('100%')
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  private filesDirLine(): string {
    const f: Record<string, Object> | null = this.filesRec();
    const dir: string = f ? this.str(f['dir']) : '';
    const offers: number = f ? this.num(f['offers']) : 0;
    const chunks: number = f ? this.num(f['chunks']) : 0;
    if (!dir) {
      return '—';
    }
    return `${dir}（已收 ${offers} 个 offer / ${chunks} 块）`;
  }

  // ===== 发送方向（手机→电脑）=====

  private filesSent(): Object[] {
    const f: Record<string, Object> | null = this.filesRec();
    return f ? this.asArray(f['sent']) : [];
  }

  @Builder
  filesSendCard() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Text('发送到电脑')
          .fontSize(13).fontColor('#8A8A8E')
          .layoutWeight(1)
        this.accentButton('选择文件发送', false, (): void => {
          this.actions.sendFiles();
        });
      }
      .width('100%')
      if (this.filesSent().length === 0) {
        Text('暂无发送记录。选择文件后由电脑端 TwinDesk 接收，落盘在电脑的下载文件夹。')
          .fontSize(13).fontColor('#8A8A8E')
          .width('100%')
      } else {
        ForEach(this.filesSent(), (item: Object) => {
          this.filesSentRow(item);
        }, (item: Object, index: number) => index.toString())
      }
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  filesSentRow(item: Object) {
    Column({ space: 4 }) {
      Row({ space: 8 }) {
        Text(this.filesSentName(item))
          .fontSize(14).fontColor('#1C1C1E')
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.filesSentStateLabel(item))
          .fontSize(11).fontColor(this.filesSentDone(item) ? '#34C759' : '#FF3B30')
        Text(this.filesSentTime(item))
          .fontSize(11).fontColor('#AEAEB2')
      }
      .width('100%')
      Progress({ value: this.filesSentSentBytes(item), total: this.filesSentSize(item), type: ProgressType.Linear })
        .width('100%')
        .color('#0A84FF')
      Text(`${this.fmtBytes(this.filesSentSentBytes(item))} / ${this.fmtBytes(this.filesSentSize(item))}`)
        .fontSize(11).fontColor('#8A8A8E')
        .width('100%')
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
  }

  private filesSentName(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? (this.str(rec['name']) || '(未知)') : '(未知)';
  }

  private filesSentSize(item: Object): number {
    const rec: Record<string, Object> | null = this.asRecord(item);
    const s: number = rec ? this.num(rec['size']) : 0;
    return s > 0 ? s : 1; // Progress total 为 0 时异常，兜底 1。
  }

  private filesSentSentBytes(item: Object): number {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? this.num(rec['sent']) : 0;
  }

  private filesSentTime(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? this.timeLabel(this.num(rec['at'])) : '';
  }

  // 终态判定：done=电脑已保存（绿），其余非终态/失败按红显示（与「已接收」行口径一致：ok 才绿）。
  private filesSentDone(item: Object): boolean {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? (this.str(rec['state']) === 'done') : false;
  }

  private filesSentStateLabel(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    const st: string = rec ? this.str(rec['state']) : '';
    if (st === 'done') {
      return '电脑已保存';
    }
    if (st === 'sending') {
      return '发送中';
    }
    if (st === 'sent') {
      return '已发出，待电脑确认';
    }
    if (st === 'accepted') {
      return '电脑已接受';
    }
    if (st === 'offered') {
      return '等待电脑接受';
    }
    if (st === 'refused') {
      return '被电脑拒绝';
    }
    if (st === 'cancelled') {
      return '已取消';
    }
    if (st === 'failed') {
      return '失败';
    }
    return st;
  }

  @Builder
  filesActiveCard() {
    Column({ space: 10 }) {
      Text('正在接收')
        .fontSize(13).fontColor('#8A8A8E')
        .width('100%')
      ForEach(this.filesActive(), (item: Object) => {
        this.filesActiveRow(item);
      }, (item: Object, index: number) => index.toString())
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  filesActiveRow(item: Object) {
    Column({ space: 4 }) {
      Text(this.filesActiveName(item))
        .fontSize(14).fontColor('#1C1C1E')
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Progress({ value: this.filesActiveGot(item), total: this.filesActiveSize(item), type: ProgressType.Linear })
        .width('100%')
        .color('#0A84FF')
      Text(`${this.fmtBytes(this.filesActiveGot(item))} / ${this.fmtBytes(this.filesActiveSize(item))}`)
        .fontSize(11).fontColor('#8A8A8E')
        .width('100%')
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
  }

  private filesActiveName(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? (this.str(rec['name']) || '(未知)') : '(未知)';
  }

  private filesActiveGot(item: Object): number {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? this.num(rec['got']) : 0;
  }

  private filesActiveSize(item: Object): number {
    const rec: Record<string, Object> | null = this.asRecord(item);
    const s: number = rec ? this.num(rec['size']) : 0;
    return s > 0 ? s : 1; // Progress total 为 0 时异常，兜底 1。
  }

  @Builder
  filesReceivedCard() {
    Column({ space: 8 }) {
      Text('已接收')
        .fontSize(13).fontColor('#8A8A8E')
        .width('100%')
      if (this.filesReceived().length === 0) {
        Text('暂无记录。电脑端发送文件到本机后，这里显示名称、大小与落盘路径；点「导出」可另存到任意位置。')
          .fontSize(13).fontColor('#8A8A8E')
          .width('100%')
      } else {
        ForEach(this.filesReceived(), (item: Object, index: number) => {
          this.filesReceivedRow(item, index);
        }, (item: Object, index: number) => index.toString())
      }
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  filesReceivedRow(item: Object, index: number) {
    Column({ space: 2 }) {
      Row({ space: 8 }) {
        Text(this.filesReceivedName(item))
          .fontSize(14).fontColor(this.filesReceivedOk(item) ? '#1C1C1E' : '#FF3B30')
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.filesReceivedOk(item)) {
          this.accentButton('导出', false, (): void => {
            this.actions.exportReceived(index);
          });
        }
        Text(this.filesReceivedTime(item))
          .fontSize(11).fontColor('#AEAEB2')
      }
      .width('100%')
      Text(this.filesReceivedMeta(item))
        .fontSize(11).fontColor('#8A8A8E')
        .width('100%')
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .padding({ top: 6, bottom: 6 })
  }

  private filesReceivedName(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? (this.str(rec['name']) || '(未知)') : '(未知)';
  }

  private filesReceivedOk(item: Object): boolean {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? (rec['ok'] === true) : false;
  }

  private filesReceivedTime(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    return rec ? this.timeLabel(this.num(rec['at'])) : '';
  }

  private filesReceivedMeta(item: Object): string {
    const rec: Record<string, Object> | null = this.asRecord(item);
    if (!rec) {
      return '';
    }
    const size: string = this.fmtBytes(this.num(rec['size']));
    const ok: boolean = rec['ok'] === true;
    const path: string = this.str(rec['path']);
    if (!ok) {
      return `${size} · 校验失败（已删除）`;
    }
    return `${size}${path ? ` · ${path}` : ''}`;
  }

  // ===== 更多页（形态信息 + 手机镜像开关 + 移植进度）=====
  @Builder
  morePage() {
    Scroll() {
      Column({ space: 12 }) {
        Text('更多')
          .fontSize(26).fontWeight(FontWeight.Bold)
          .width('100%')
        // 形态信息（craft form_factor 规则验证用）。
        this.formCard();
        // 收屏观看（#37-P2）：临时切桌面 UI 播放对端分享（screen-viewer.js WebRTC），
        // 覆盖层关闭后自动切回手机界面（Index.ets trackWatchState）。
        this.watchCard();
        // 手机镜像开关（phone.mirror {open}：请对端打开本机镜像窗口；#22）。
        this.mirrorCard();
        // 移植进度说明。
        Column({ space: 6 }) {
          Text('移植进度')
            .fontSize(13).fontColor('#8A8A8E')
            .width('100%')
          Text('已完成：底部导航、概览、设备管理（发现/配对/连接/忘记）、剪贴板（状态/发送/历史）、收屏观看入口、文件接收（PC→手机，SHA-256 校验）、通话/短信/照片/声音/媒体描述性页。')
            .fontSize(13).fontColor('#1C1C1E')
            .width('100%')
          Text('待移植（功能件）：通话音频（系统蓝牙配对）、声音管线（音频采集/播放）、媒体通道（pcMedia）；文件发送方向（手机→PC）。')
            .fontSize(13).fontColor('#8A8A8E')
            .width('100%')
        }
        .width('100%')
        .padding(14)
        .borderRadius(16)
        .backgroundColor(Color.White)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
  }

  @Builder
  formCard() {
    Column({ space: 6 }) {
      Text(`形态：deviceType=${this.deviceType || '?'}，窗口 ${Math.round(this.widthVp)}vp → ${this.widthClass}`)
        .fontSize(13).fontColor('#1C1C1E')
        .width('100%')
      Text('规则：phone 恒 Compact；2in1/平板按 600/840vp 断点（craft form_factor）。')
        .fontSize(12).fontColor('#8A8A8E')
        .width('100%')
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  // 收屏观看入口（#37-P2）。播放承载复用桌面形态的 screen-viewer.js（WebRTC），
  // 点击后 Index.ets 临时切桌面 UI 打开收屏覆盖层，关闭覆盖层自动切回本页。
  @Builder
  watchCard() {
    Row({ space: 8 }) {
      Column({ space: 2 }) {
        Text('收屏观看')
          .fontSize(15).fontColor('#1C1C1E')
        Text('观看对端分享的屏幕（临时切桌面界面播放，关闭即返回）')
          .fontSize(12).fontColor('#8A8A8E')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      this.accentButton('打开', false, (): void => { this.actions.watchScreen(); })
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
  }

  @Builder
  mirrorCard() {
    Row({ space: 8 }) {
      Column({ space: 2 }) {
        Text('手机镜像')
          .fontSize(15).fontColor('#1C1C1E')
        Text('请对端打开本机屏幕的镜像窗口')
          .fontSize(12).fontColor('#8A8A8E')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      Toggle({ type: ToggleType.Switch, isOn: this.mirrorOn })
        .onChange((on: boolean) => {
          this.mirrorOn = on;
          this.actions.phoneScreen(on);
        })
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
  }

  // ===== P2 描述性对齐批（通话/短信/照片/声音/媒体）=====
  // 门控对齐上游 HubHead（MainActivity.kt:959-969）：未连接时显示 NotConnected 提示、隐藏页体。

  private notConnectedNote(): void {
    // 占位：未连接提示由各页内联（与上游 NotConnected 文案对齐）。
  }

  private connNoteLine(): string {
    return '未连接。请在「设备」页连接电脑。';
  }

  // 通话页（对应 CallsPage，MainActivity.kt:996-1033）。
  @Builder
  callsPage() {
    Scroll() {
      Column({ space: 12 }) {
        Text('通话')
          .fontSize(26).fontWeight(FontWeight.Bold)
          .width('100%')
        if (!this.isConnected()) {
          this.noteCard(this.connNoteLine())
        } else {
          Column({ space: 6 }) {
            Text('在电脑上')
              .fontSize(13).fontColor('#8A8A8E')
              .width('100%')
            this.infoRow('接听与拒接', '在电脑上显示来电。')
            this.infoRow('发起通话', '使用电脑上的拨号盘、联系人和通话记录。')
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor(Color.White)
          .alignItems(HorizontalAlign.Start)
          Column({ space: 6 }) {
            Text('声音经电脑（经典蓝牙）')
              .fontSize(13).fontColor('#8A8A8E')
              .width('100%')
            Text('通话音频把电脑当作耳机：需在系统蓝牙设置里经典蓝牙配对（TwinDesk 不自行配对）。')
              .fontSize(13).fontColor('#1C1C1E')
              .width('100%')
            Text('鸿蒙侧待移植：蓝牙配对状态读取与系统蓝牙设置跳转（上游安卓监听系统绑定，Hub.kt:146 watchBonds）。')
              .fontSize(11).fontColor('#AEAEB2')
              .width('100%')
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor(Color.White)
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
  }

  // 短信页（对应 MessagesPage，MainActivity.kt:1035-1043；安卓端本就是描述性状态页）。
  @Builder
  messagesPage() {
    Scroll() {
      Column({ space: 12 }) {
        Text('短信')
          .fontSize(26).fontWeight(FontWeight.Bold)
          .width('100%')
        if (!this.isConnected()) {
          this.noteCard(this.connNoteLine())
        } else {
          Column({ space: 6 }) {
            Text('在电脑上')
              .fontSize(13).fontColor('#8A8A8E')
              .width('100%')
            this.infoRow('会话', '电脑上的 Messages 中的文本与彩信图片。')
            this.infoRow('新短信', '以徽标显示在电脑上的 Messages。')
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor(Color.White)
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
  }

  // 照片页（对应 PhotosPage，MainActivity.kt:1045-1059）。
  @Builder
  photosPage() {
    Scroll() {
      Column({ space: 12 }) {
        Text('照片')
          .fontSize(26).fontWeight(FontWeight.Bold)
          .width('100%')
        if (!this.isConnected()) {
          this.noteCard(this.connNoteLine())
        } else {
          Column({ space: 6 }) {
            Text('在电脑上')
              .fontSize(13).fontColor('#8A8A8E')
              .width('100%')
            this.infoRow('照片、视频和截图', '按最新优先，在电脑上的 Photos 中查看。')
            this.infoRow('保存', '保存到电脑上的下载文件夹。')
            this.infoRow('照片备份', '把选中的相册拷贝到电脑上的文件夹；在电脑上的 Photos 里用设置按钮开启，默认关闭。')
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor(Color.White)
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
  }

  // 声音页（对应 SoundPage，MainActivity.kt:1816-1850；功能件属音频管线，重工程，标注待移植）。
  @Builder
  soundPage() {
    Scroll() {
      Column({ space: 12 }) {
        Text('声音')
          .fontSize(26).fontWeight(FontWeight.Bold)
          .width('100%')
        if (!this.isConnected()) {
          this.noteCard(this.connNoteLine())
        } else {
          Column({ space: 6 }) {
            Text('在设备之间播放声音')
              .fontSize(13).fontColor('#8A8A8E')
              .width('100%')
            this.infoRow('在本机播放电脑的声音', '上游安卓经同步设置 audio.in + 系统音频播放；鸿蒙侧音频播放管线待移植。')
            this.infoRow('把本机声音送到电脑', '上游依赖无线调试或本机音频采集（Sound.kt）；鸿蒙侧管线待移植。')
            Text('收屏观看的音频在收屏画面里播放（见「更多」页收屏观看入口）。')
              .fontSize(11).fontColor('#AEAEB2')
              .width('100%')
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor(Color.White)
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
  }

  // 媒体页（对应 MediaPage.kt:56-75：Play/Devices 两段，控制电脑播放与音量）。
  @Builder
  mediaPage() {
    Scroll() {
      Column({ space: 12 }) {
        Text('媒体')
          .fontSize(26).fontWeight(FontWeight.Bold)
          .width('100%')
        if (!this.isConnected()) {
          this.noteCard(this.connNoteLine())
        } else {
          Column({ space: 6 }) {
            Text('控制电脑上播放的内容与音量')
              .fontSize(13).fontColor('#8A8A8E')
              .width('100%')
            this.infoRow('播放', '上游安卓显示电脑上正在播放的曲目与播放控制（PcMedia 通道）。')
            this.infoRow('设备', '集中显示各设备音量（电脑 dev.do volume，DevCtl.kt）。')
            Text('鸿蒙侧待移植：pcMedia 通道与音量控制（上游 MediaPage.kt）。')
              .fontSize(11).fontColor('#AEAEB2')
              .width('100%')
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor(Color.White)
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
  }

  // 通用描述行（对应安卓 MacRow 语义：左标题右说明）。
  @Builder
  infoRow(title: string, desc: string) {
    Column({ space: 2 }) {
      Text(title)
        .fontSize(14).fontColor('#1C1C1E')
        .width('100%')
      Text(desc)
        .fontSize(12).fontColor('#8A8A8E')
        .width('100%')
    }
    .width('100%')
    .padding({ top: 6, bottom: 6 })
  }

  // 通用提示卡（对应安卓 Note 语义）。
  @Builder
  noteCard(line: string) {
    Column() {
      Text(line)
        .fontSize(13).fontColor('#FF9500')
        .width('100%')
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(Color.White)
    .alignItems(HorizontalAlign.Start)
  }

  // ===== 底部标签栏（移植 BottomBar.kt：浮动圆角药丸条、选中高亮；放不下时横向滚动）=====
  @Builder
  bottomBar() {
    if (this.tabs.length > 6) {
      // 标签过多：横向滚动（对齐 BottomBar.kt bottomSlots/bottomSpare 的 scroll 分支）。
      Scroll() {
        Row() {
          ForEach(this.tabs, (label: string, index: number) => {
            Column() {
              Text(label)
                .fontSize(12)
                .fontWeight(this.selected === index ? FontWeight.Bold : FontWeight.Normal)
                .fontColor(this.selected === index ? '#0A84FF' : '#8A8A8E')
                .padding({ top: 10, bottom: 10, left: 14, right: 14 })
            }
            .onClick(() => {
              this.selected = index;
              hilog.debug(DOMAIN, TAG, `tab -> ${label}`);
            })
          }, (label: string, index: number) => index.toString())
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .padding({ left: 14, right: 14, bottom: 10, top: 4 })
    } else {
      Row() {
        ForEach(this.tabs, (label: string, index: number) => {
          Column() {
            Text(label)
              .fontSize(12)
              .fontWeight(this.selected === index ? FontWeight.Bold : FontWeight.Normal)
              .fontColor(this.selected === index ? '#0A84FF' : '#8A8A8E')
              .padding({ top: 10, bottom: 10, left: 18, right: 18 })
          }
          .layoutWeight(1)
          .onClick(() => {
            this.selected = index;
            hilog.debug(DOMAIN, TAG, `tab -> ${label}`);
          })
        }, (label: string, index: number) => index.toString())
      }
      .width('100%')
      .padding({ left: 14, right: 14, bottom: 10, top: 4 })
    }
  }

  build() {
    Column() {
      Column() {
        if (this.selected === 0) {
          this.overviewPage();
        } else if (this.selected === 1) {
          this.devicesPage();
        } else if (this.selected === 2) {
          this.clipboardPage();
        } else if (this.selected === 3) {
          this.filesPage();
        } else if (this.selected === 4) {
          this.callsPage();
        } else if (this.selected === 5) {
          this.messagesPage();
        } else if (this.selected === 6) {
          this.photosPage();
        } else if (this.selected === 7) {
          this.soundPage();
        } else if (this.selected === 8) {
          this.mediaPage();
        } else {
          this.morePage();
        }
      }
      .width('100%')
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      this.bottomBar();
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#F2F2F7')
  }
}