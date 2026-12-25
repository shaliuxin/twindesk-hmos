// Files.ets — 文件接收（#37-P2：PC → 手机方向）。
//
// 协议（上游权威出处，全部实读核实）：
//   shared/protocol.js:161-167（消息常量表）+ android/Files.kt:263-440（接收实现）：
//     file.offer  {id, drop:'send'|'paste'|'drag'|'rezume', size, batch, count, bytes, rel/name}
//     file.accept {id}                       —— 接收方同意，开始收
//     file.chunk  {id, seq, data(base64)}    —— 64KB/块（protocol.js:69 FILE_CHUNK_BYTES）
//     file.end    {id, sha256}                —— 校验摘要
//     file.done   {id, ok, path?, error?}     —— 接收方回报结果
//     file.cancel {id, pause?} / file.refuse {id, why} / file.pull {id}（fx 快速通道，本机不支持→回 failed）
//   校验规则（Files.kt:388-400 chunk / 403-425 end）：seq 必须连续（f.seq++）、累计不得超 offer size、
//   end 时 got==size 且 sha256(全量)===消息 sha256，否则删文件并回报 ok:false。
//
// 平台偏差（如实记录，同 ClipSync 偏差 2 的处理口径）：
// 1. 安卓存 MediaStore.Downloads（Download/TwinDesk，系统文件管理器可见）；鸿蒙无 MediaStore，
//    存应用沙箱 `${filesDir}/Download/TwinDesk/`（目录名与上游对齐）。用户可见性受限，
//    路径经 buildState files 节上报到手机界面「文件」页。发送方向选中文件先复制进沙箱
//    `${filesDir}/outbox/`（staging，等价上游 outbox 的「可读文件暂存」语义）再上链。
// 2. fx/fx2 快速通道（HTTPS 明文流/分块并行）未实现：收到 file.pull 一律回 {failed:true}，
//    对端按上游回退路径改发 file.chunk（Files.kt:13-15 "An older computer gives no token,
//    so it gets file.chunk as before"——旧端即走 chunk，本协议兼容）。
// 3. 发送方向（手机→PC）已实现（2026-12-13）：file.offer →（PC 回 file.accept）→ file.chunk
//    → file.end →（PC 回 file.done）。上游 Files.kt:703-802 send/pumpNext 的 ArkTS 对应物：
//    逐文件串行泵送、每块 64KB（protocol.js:69 FILE_CHUNK_BYTES）、SHA-256 增量摘要、
//    每块让出事件循环（setTimeout 0）给 WS 层缓冲排水（对应上游 queued>1MB sleep 的背压）。
//    差异：无断线续传 outbox（waiting/keepRest/resume 语义未移植，失败文件如实记状态）。

import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { MsgType, tdBytesToHex } from './Protocol';
import { BusinessError } from '@kit.BasicServicesKit';

const DOMAIN: number = 0xFF00;
const TAG: string = 'Files';
// 上游 Proto.kt:26 FILE_MAX_BYTES = 16 TiB；鸿蒙侧同值（size 校验用）。
const FILE_MAX_BYTES: number = 16 * 1024 * 1024 * 1024 * 1024;
// 上游 protocol.js:69 FILE_CHUNK_BYTES = 64 * 1024（file.chunk 每块原始字节数）。
const FILE_CHUNK_BYTES: number = 64 * 1024;

// 一个在收文件的运行时状态（对应 Files.kt Incoming）。
class Incoming {
  id: string = '';
  batch: string = '';
  name: string = '';
  rel: string = '';
  size: number = 0;
  got: number = 0;
  seq: number = 0;
  fd: number = -1;
  path: string = '';
  md: cryptoFramework.Md | null = null;
  // 多链路修复（2026-12-13）：应答必须回在「offer 来的那条链路」上。上游安卓 Core.kt:530-548
  // 把任意链路的 file.* 都交 Files；本移植曾因「仅主链路」门控丢弃非主链路的 offer，
  // 且应答固定走主链路导致发送端等不到 file.accept。sender 按文件记录来源链路。
  sender: ((msg: Record<string, Object>) => boolean) | null = null;
}

// 已收完成条目（手机界面「文件」页展示）。
export class ReceivedFile {
  name: string = '';
  size: number = 0;
  path: string = '';
  at: number = 0;
  ok: boolean = true;
}

// 已发条目状态（对应上游 Files.kt Outgoing.state：offered|accepted|sending，另加终态）。
// 手机界面「文件」页的「已发送」列表据此渲染。
export class SentFile {
  id: string = '';
  name: string = '';
  size: number = 0;
  sent: number = 0;       // 已上链字节数（进度）
  state: string = 'offered'; // offered|accepted|sending|done|failed|refused|cancelled
  at: number = 0;
}

// 一个在发文件的运行时状态（对应上游 Files.kt:71-74 Outgoing）。
// 上游用 ContentResolver Uri 直读；鸿蒙先复制进沙箱 staging 再读（picker URI 权限随
// 进程生命周期，长传输期间复制一份最稳，且失败后可留档重试）。
class Outgoing {
  id: string = '';
  batch: string = '';
  name: string = '';
  size: number = 0;
  stage: string = '';      // 沙箱 staging 路径（发送源）
  state: string = 'offered';
  sent: number = 0;
  seq: number = 0;
  md: cryptoFramework.Md | null = null;
  dead: boolean = false;   // 对端取消/拒绝/断链 → 停泵
}

export class TdFiles {
  private sendFn: ((msg: Record<string, Object>) => boolean) | null = null;
  private connectedFn: (() => boolean) | null = null;
  private changedFn: (() => void) | null = null;
  private rootDir: string = '';
  private b64: util.Base64Helper = new util.Base64Helper();

  private incoming: Map<string, Incoming> = new Map<string, Incoming>();
  private received: ReceivedFile[] = [];
  // ===== 发送方向（手机→PC，2026-12-13；上游 Files.kt:703-802 send/pumpNext 的对应物）=====
  private outgoing: Map<string, Outgoing> = new Map<string, Outgoing>(); // file id -> 在发状态（Map 保插入序=offer 序）
  private sentList: SentFile[] = [];   // 已发历史（界面上限 50 条）
  private outStageDir: string = '';    // staging 目录 ${filesDir}/outbox
  private outPump: Promise<void> = Promise.resolve(); // 发送泵串行链（同接收 chain 的保序思路）
  // drag 族状态（对应 Files.kt:104 drags）：drag id -> 宣告的文件数。跨边缘拖来的文件
  // 随后以 file.offer（batch=drag id，drop:'drag'）到达，onOffer 正常接收落盘。
  private drags: Map<string, number> = new Map<string, number>();
  // chunk 串行链：base64 解码是异步的，用 Promise 链保序（同文件块序 + 跨文件写盘序）。
  private chain: Promise<void> = Promise.resolve();
  private dropCount: number = 0;      // 收到的 file.offer 计数（诊断）
  private chunkCount: number = 0;     // 收到的 file.chunk 计数（诊断）

  init(sendFn: (msg: Record<string, Object>) => boolean,
    connectedFn: () => boolean,
    changedFn: () => void,
    filesDir: string): void {
    this.sendFn = sendFn;
    this.connectedFn = connectedFn;
    this.changedFn = changedFn;
    // 落盘根目录与上游 Download/TwinDesk 对齐（平台偏差 1：鸿蒙用应用沙箱）。
    this.rootDir = `${filesDir}/Download/TwinDesk`;
    try {
      fileIo.mkdirSync(this.rootDir, true);
    } catch (e) {
      // 13900015（File exists）：目录已存在——正常（本版本 recursive=true 对已存在目录仍抛 EEXIST）。
      hilog.debug(DOMAIN, TAG, `mkdir: ${(e as Error).message}`);
    }
    // 发送方向 staging 目录（手机→PC：picker 选中的文件先复制进来再上链）。
    this.outStageDir = `${filesDir}/outbox`;
    try {
      fileIo.mkdirSync(this.outStageDir, true);
    } catch (e) {
      hilog.debug(DOMAIN, TAG, `mkdir outbox: ${(e as Error).message}`);
    }
    // 启动自检（2026-12-13）：验证沙箱文件写入通路可用（建目录 + 新建/截断 + 删除）。
    // 装机重启后先查 hilog 即可确认文件传输落盘 OK，无需等对端发文件。
    try {
      const probe: string = `${this.rootDir}/.td_selftest`;
      try {
        fileIo.unlinkSync(probe);
      } catch (eU) {
        // 不存在——正常。
      }
      const pf: fileIo.File = fileIo.openSync(probe, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.READ_WRITE);
      fileIo.closeSync(pf.fd);
      fileIo.unlinkSync(probe);
      hilog.info(DOMAIN, TAG, `[files] selftest: write path OK`);
    } catch (eS) {
      hilog.warn(DOMAIN, TAG, `[files] selftest FAILED: ${(eS as Error).message}`);
    }
    // #41（2026-12-14）：启动扫描已收目录，恢复「已接收」列表。
    this.scanReceived();
  }

  // #41（2026-12-14）：已收记录（this.received）只在内存里，进程重启即清空——但文件本身
  // 一直躺在沙箱 Download/TwinDesk（落盘在 processEnd 成功后不再删除）。用户上一会话收的
  // 文件因此在「文件」页看不到、更无法导出。启动时扫描目录，按真实存在的文件重建列表
  // （最新在前、上限 50 条，与内存记录同上限；隐藏文件不入列）。
  private scanReceived(): void {
    const found: ReceivedFile[] = [];
    this.collectReceivedFiles(this.rootDir, this.rootDir, found, 0);
    if (found.length === 0) {
      return;
    }
    found.sort((a: ReceivedFile, b: ReceivedFile): number => b.at - a.at);
    let added: number = 0;
    for (const rf of found) {
      if (this.received.length >= 50) {
        break;
      }
      // 去重：同路径记录不重复添加（启动时内存列表为空，防御性保留）。
      let dup: boolean = false;
      for (const ex of this.received) {
        if (ex.path === rf.path) {
          dup = true;
          break;
        }
      }
      if (!dup) {
        this.received.push(rf);
        added++;
      }
    }
    hilog.info(DOMAIN, TAG, `[files] scan restored ${added} received file(s) from ${this.rootDir}`);
    this._changed();
  }

  // 递归收集 dir 下的常规文件（onOffer 按 segs.join('/') 落盘，rel 可含子目录）。
  // 深度上限 4 层、总文件数上限 500，防 pathological 目录。
  private collectReceivedFiles(root: string, dir: string, found: ReceivedFile[], depth: number): void {
    if (depth > 4 || found.length >= 500) {
      return;
    }
    let names: string[] = [];
    try {
      names = fileIo.listFileSync(dir);
    } catch (e) {
      return; // 目录不存在/无权限——跳过。
    }
    for (const name of names) {
      if (name.startsWith('.')) {
        continue; // 隐藏文件（自检残留等）不入列。
      }
      const full: string = `${dir}/${name}`;
      let isDir: boolean = false;
      try {
        // listFileSync 成功即目录，失败即常规文件（不依赖 Stat.isDirectory，API 面最稳）。
        fileIo.listFileSync(full);
        isDir = true;
      } catch (eD) {
        isDir = false;
      }
      if (isDir) {
        this.collectReceivedFiles(root, full, found, depth + 1);
        continue;
      }
      const rf: ReceivedFile = new ReceivedFile();
      rf.name = name;
      rf.path = full;
      rf.ok = true;
      rf.at = Date.now();
      try {
        const st: fileIo.Stat = fileIo.statSync(full);
        rf.size = st.size;
        // mtime 归一：值过小按秒处理，换算成毫秒（at 在 UI 是时间标签，口径须一致）。
        const m: number = st.mtime;
        if (m > 0) {
          rf.at = m < 1000000000000 ? m * 1000 : m;
        }
      } catch (eS) {
        hilog.debug(DOMAIN, TAG, `[files] scan stat failed: ${name}: ${(eS as Error).message}`);
      }
      found.push(rf);
    }
  }

  stop(): void {
    this.sendFn = null;
    this.connectedFn = null;
    this.changedFn = null;
    for (const inc of this.incoming.values()) {
      this.closeFd(inc);
    }
    this.incoming.clear();
    for (const out of this.outgoing.values()) {
      out.dead = true;
    }
    this.outgoing.clear();
  }

  // 会话建立（对应 Files.kt onWelcome）：告知对端 drag 策略（上游同发 drag.policy {accept:true}）。
  onWelcome(): void {
    const ok: boolean = this._send({ 't': MsgType.DRAG_POLICY, 'accept': true } as Record<string, Object>);
    hilog.info(DOMAIN, TAG, `[files] welcome: drag.policy sent ok=${ok}`);
  }

  // 会话断开（对应 Files.kt onClosed）：在收文件全部中止（删半截文件）；
  // 在发文件全部标记取消（staging 保留——上游 keepRest 语义只移植到「留档」这步，续传未做）。
  onClosed(): void {
    for (const inc of this.incoming.values()) {
      this.closeFd(inc);
      try {
        fileIo.unlinkSync(inc.path);
      } catch (e) {
        hilog.debug(DOMAIN, TAG, `unlink on closed: ${(e as Error).message}`);
      }
    }
    this.incoming.clear();
    for (const out of this.outgoing.values()) {
      out.dead = true;
      out.state = 'cancelled';
      this.recordSent(out, 'cancelled');
    }
    this.outgoing.clear();
    this._changed();
  }

  // ===== 消息入口（TwinDeskCore.onMessage 分发到这里）=====

  // sender：这条消息来自哪条链路（多链路修复，同上游 Core.kt:530-548 任意链路入 Files）。
  // 应答（accept/refuse/done/cancel）必须回在来源链路上，发送端才收得到。
  onMessage(t: string, msg: Record<string, Object>, sender: ((msg: Record<string, Object>) => boolean) | null): void {
    if (t === MsgType.FILE_OFFER) {
      this.onOffer(msg, sender);
    } else if (t === MsgType.FILE_CHUNK) {
      this.onChunk(msg);
    } else if (t === MsgType.FILE_END) {
      this.onEnd(msg);
    } else if (t === MsgType.FILE_CANCEL) {
      this.onCancel(msg);
    } else if (t === MsgType.FILE_ACCEPT) {
      // 发送方向：PC 同意了手机发去的 file.offer → 开始泵该文件的 chunk（上游 Files.kt:274）。
      this.onAccept(msg);
    } else if (t === MsgType.FILE_DONE) {
      // 发送方向：PC 回报某文件落盘结果（上游 filerecv.js:202/320）。
      this.onDone(msg);
    } else if (t === MsgType.FILE_REFUSE) {
      // 发送方向：PC 拒绝（acceptFromMac 关 / too_big 等，filerecv.js:92）。
      this.onRefuse(msg);
    } else if (t === MsgType.FILE_PULL) {
      // fx 快速通道未实现（平台偏差 2）：一律回 failed，对端回退 file.chunk。
      this._sendVia(sender, { 't': MsgType.FILE_PULL, 'id': msg['id'], 'failed': true } as Record<string, Object>);
    } else if (t === MsgType.DRAG_START) {
      this.onDragStart(msg, sender);
    } else if (t === MsgType.DRAG_CANCEL) {
      this.onDragCancel(msg);
    }
  }

  // drag.start（对应 Files.kt:282-291）：对端指针拖着文件跨过边缘。files==0 直接回
  // drag.end {result:'dropped', where:'Download/TwinDesk'}；files>0 记下 drag id，
  // 随后的 file.offer（batch=drag id）由 onOffer 正常接收落盘。
  private onDragStart(msg: Record<string, Object>, sender: ((msg: Record<string, Object>) => boolean) | null): void {
    const id: string = String(msg['drag'] || '');
    if (!id) {
      return;
    }
    const n: number = Number(msg['files'] || 0);
    if (n === 0) {
      this._sendVia(sender, {
        't': MsgType.DRAG_END, 'drag': id, 'result': 'dropped', 'where': 'Download/TwinDesk',
      } as Record<string, Object>);
      hilog.info(DOMAIN, TAG, `[files] drag ${id}: empty, drag.end dropped`);
      return;
    }
    this.drags.set(id, n);
    hilog.info(DOMAIN, TAG, `[files] drag.start ${id}: ${n} files expected`);
    this._changed();
  }

  // drag.cancel（对应 Files.kt:292-299）：撤销该 drag，中止其 batch 的在收文件。
  private onDragCancel(msg: Record<string, Object>): void {
    const id: string = String(msg['drag'] || '');
    if (!id) {
      return;
    }
    this.drags.delete(id);
    for (const inc of this.incoming.values()) {
      if (inc.batch === id) {
        this.abortIn(inc, 'cancelled');
      }
    }
    hilog.info(DOMAIN, TAG, `[files] drag.cancel ${id}`);
    this._changed();
  }

  // file.offer（对应 Files.kt:337-385 offer）：验 drop/size/name → 开文件 → 回 file.accept。
  private onOffer(msg: Record<string, Object>, sender: ((msg: Record<string, Object>) => boolean) | null): void {
    const id: string = String(msg['id'] || '');
    if (!id || this.incoming.has(id)) {
      return;
    }
    this.dropCount++;
    const drop: string = String(msg['drop'] || '');
    if (drop !== 'send' && drop !== 'paste' && drop !== 'drag' && drop !== 'rezume') {
      this.refuse(id, 'not_allowed', sender);
      return;
    }
    const size: number = Number(msg['size']);
    if (!isFinite(size) || size < 0 || size > FILE_MAX_BYTES) {
      this.refuse(id, 'too_big', sender);
      return;
    }
    // rel 路径清洗（对应 Files.kt:331-336 cleanSegment：去控制字符/路径分隔符，空名兜底 "file"，截 200）。
    const relRaw: string = String(msg['rel'] || msg['name'] || '');
    const segs: string[] = relRaw.split('/').filter((s: string): boolean => s.length > 0)
      .map((s: string): string => this.cleanSegment(s));
    if (segs.length === 0) {
      this.refuse(id, 'bad_name', sender);
      return;
    }
    const batch: string = String(msg['batch'] || id);
    const inc: Incoming = new Incoming();
    inc.id = id;
    inc.batch = batch;
    inc.name = segs[segs.length - 1];
    inc.rel = segs.join('/');
    inc.size = size;
    inc.path = `${this.rootDir}/${inc.rel}`;
    inc.sender = sender; // 多链路修复：应答回在来源链路。
    try {
      // 2026-12-13 实撞根因：本鸿蒙版本 mkdirSync 对已存在目录即便 recursive=true 仍抛
      // 13900015（File exists）。该目录正是我们想要的，吞掉此错即可——init 里同款 mkdir 也包了
      // try/catch（所以应用能启动），onOffer 这处没包就把整个 offer 炸成了 refuse。
      try {
        fileIo.mkdirSync(this.dirOf(inc.path), true);
      } catch (eM) {
        hilog.debug(DOMAIN, TAG, `mkdir ignored (already exists?): ${(eM as Error).message}`);
      }
      // CREATE|TRUNC：不存在则新建、存在则从头截断——openSync 带 CREATE（无 EXCL）不会抛 EEXIST。
      const f: fileIo.File = fileIo.openSync(inc.path, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.READ_WRITE);
      inc.fd = f.fd;
      inc.md = cryptoFramework.createMd('SHA256');
      this.incoming.set(id, inc);
      this._sendVia(sender, { 't': MsgType.FILE_ACCEPT, 'id': id } as Record<string, Object>);
      hilog.info(DOMAIN, TAG, `[files] accept offer: ${inc.name} size=${size} drop=${drop} (total ${this.dropCount})`);
      this._changed();
    } catch (e) {
      const err: Error = e as Error;
      const code: string = (err as BusinessError).code !== undefined ? String((err as BusinessError).code) : 'n/a';
      hilog.warn(DOMAIN, TAG, `offer open failed: code=${code} msg=${err.message} path=${inc.path}`);
      this.refuse(id, 'not_allowed', sender);
    }
  }

  // file.chunk（对应 Files.kt:387-401 chunk）：base64 解码 → seq/size 校验 → 追加写 → 摘要更新。
  // 异步解码经串行链保序（乱序/超限 → 中止并回 file.cancel，同上游 abort(tell=true)）。
  private onChunk(msg: Record<string, Object>): void {
    this.chunkCount++;
    const task: Promise<void> = this.chain.then((): Promise<void> => this.processChunk(msg)).catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, `chunk chain: ${e.message}`);
    });
    this.chain = task;
  }

  private async processChunk(msg: Record<string, Object>): Promise<void> {
    const id: string = String(msg['id'] || '');
    const inc: Incoming | undefined = this.incoming.get(id);
    if (!inc) {
      return;
    }
    try {
      const dataStr: string = String(msg['data'] || '');
      const data: Uint8Array = await this.b64.decode(dataStr);
      const seq: number = Number(msg['seq']);
      if (seq !== inc.seq++ || inc.got + data.length > inc.size) {
        // 乱序/超限：中止该文件（对应上游 abort(f.id, 'out of order', true)）。
        this.abortIn(inc, 'out of order');
        this._sendVia(inc.sender, { 't': MsgType.FILE_CANCEL, 'id': id } as Record<string, Object>);
        return;
      }
      fileIo.writeSync(inc.fd, data.buffer as ArrayBuffer);
      if (inc.md) {
        await inc.md.update({ data: data });
      }
      inc.got += data.length;
      if (inc.got === inc.size) {
        hilog.info(DOMAIN, TAG, `[files] complete bytes: ${inc.name} ${inc.got} B (chunks ${this.chunkCount})`);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `chunk write failed: ${(e as Error).message}`);
      this.abortIn(inc, String((e as Error).message));
      this._sendVia(inc.sender, { 't': MsgType.FILE_CANCEL, 'id': String(msg['id'] || '') } as Record<string, Object>);
    }
  }

  // file.end（对应 Files.kt:403-425 end）：got==size 且 sha256 匹配 → file.done ok；否则删文件回报。
  // 修复（2026-12-13 竞态根因）：end 必须排进与 chunk 同一条串行链、在所有 chunk 之后处理。
  // 原 onEnd 同步执行，会抢在 chunk 异步落盘前跑——end 先删 inc、关 fd，挂起的 chunk 任务
  // 再写已关闭的 fd（Invalid fd）且 got=0 误判 size_mismatch，文件永远落不了盘。
  private onEnd(msg: Record<string, Object>): void {
    const task: Promise<void> = this.chain.then((): void => this.processEnd(msg)).catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, `end chain: ${e.message}`);
    });
    this.chain = task;
  }

  private processEnd(msg: Record<string, Object>): void {
    const id: string = String(msg['id'] || '');
    const inc: Incoming | undefined = this.incoming.get(id);
    if (!inc) {
      return;
    }
    this.incoming.delete(id);
    const expectSha: string = String(msg['sha256'] || '').toLowerCase();
    this.closeFd(inc);
    const finish = (ok: boolean, err: string): void => {
      const done: Record<string, Object> = { 't': MsgType.FILE_DONE, 'id': id, 'ok': ok };
      if (ok) {
        done['path'] = inc.rel;
        const rf: ReceivedFile = new ReceivedFile();
        rf.name = inc.name;
        rf.size = inc.size;
        rf.path = inc.path;
        rf.at = Date.now();
        rf.ok = true;
        this.received.unshift(rf);
        if (this.received.length > 50) {
          this.received.pop();
        }
      } else {
        done['error'] = err;
        try {
          fileIo.unlinkSync(inc.path);
        } catch (e) {
          hilog.debug(DOMAIN, TAG, `unlink failed: ${(e as Error).message}`);
        }
        const rf: ReceivedFile = new ReceivedFile();
        rf.name = inc.name;
        rf.size = inc.size;
        rf.path = '';
        rf.at = Date.now();
        rf.ok = false;
        this.received.unshift(rf);
        if (this.received.length > 50) {
          this.received.pop();
        }
      }
      this._sendVia(inc.sender, done);
      this._changed();
      hilog.info(DOMAIN, TAG, `[files] end ${inc.name}: ok=${ok} ${err}`);
    };
    if (inc.got !== inc.size) {
      finish(false, 'size_mismatch');
      return;
    }
    // 摘要校验：对全量字节做 SHA-256（md 已在每个 chunk 增量 update）。
    const md: cryptoFramework.Md | null = inc.md;
    if (!md) {
      finish(false, 'no_digest');
      return;
    }
    md.digest().then((blob: cryptoFramework.DataBlob): void => {
      const hex: string = tdBytesToHex(blob.data);
      finish(hex === expectSha, 'checksum');
    }).catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, `digest failed: ${e.message}`);
      finish(false, 'digest_error');
    });
  }

  // file.cancel（对应 Files.kt:271-275）：对端取消/暂停。pause=true 时上游只标记暂停不停收
  //（暂停语义依赖发送侧续传 cont，本机未实现 outbox，按取消处理并如实记日志）。
  // 双向：id 可能在收（删半截文件）也可能是在发（停泵，对端不要了）。
  private onCancel(msg: Record<string, Object>): void {
    const id: string = String(msg['id'] || '');
    const inc: Incoming | undefined = this.incoming.get(id);
    if (inc) {
      this.incoming.delete(id);
      this.closeFd(inc);
      try {
        fileIo.unlinkSync(inc.path);
      } catch (e) {
        hilog.debug(DOMAIN, TAG, `unlink cancelled: ${(e as Error).message}`);
      }
      hilog.info(DOMAIN, TAG, `[files] cancelled by peer: ${inc.name} pause=${String(msg['pause'] || false)}`);
      this._changed();
    }
    const out: Outgoing | undefined = this.outgoing.get(id);
    if (out) {
      out.dead = true;
      out.state = 'cancelled';
      this.recordSent(out, 'cancelled');
      this.outgoing.delete(id);
      hilog.info(DOMAIN, TAG, `[files] out cancelled by peer: ${out.name}`);
      this._changed();
    }
  }

  private abortIn(inc: Incoming, why: string): void {
    this.incoming.delete(inc.id);
    this.closeFd(inc);
    try {
      fileIo.unlinkSync(inc.path);
    } catch (e) {
      hilog.debug(DOMAIN, TAG, `unlink abort: ${(e as Error).message}`);
    }
    hilog.warn(DOMAIN, TAG, `[files] abort ${inc.name}: ${why}`);
    this._changed();
  }

  private refuse(id: string, why: string, sender: ((msg: Record<string, Object>) => boolean) | null): void {
    this._sendVia(sender, { 't': MsgType.FILE_REFUSE, 'id': id, 'why': why } as Record<string, Object>);
    hilog.warn(DOMAIN, TAG, `[files] refuse ${id}: ${why}`);
  }

  // 路径段清洗（逐行对应 Files.kt:331-336 cleanSegment）。
  private cleanSegment(s: string): string {
    // eslint-disable-next-line no-control-regex
    let n: string = s.replace(/[\u0000-\u001f/:\\]/g, '_').trim();
    if (!n || n === '.' || n === '..') {
      n = 'file';
    }
    return n.length > 200 ? n.substring(0, 200) : n;
  }

  private dirOf(path: string): string {
    const i: number = path.lastIndexOf('/');
    return i > 0 ? path.substring(0, i) : path;
  }

  private closeFd(inc: Incoming): void {
    if (inc.fd >= 0) {
      try {
        fileIo.closeSync(inc.fd);
      } catch (e) {
        hilog.debug(DOMAIN, TAG, `close fd: ${(e as Error).message}`);
      }
      inc.fd = -1;
    }
  }

  // ===== 发送方向（手机→PC，2026-12-13；上游 Files.kt:703-802 send/pumpNext 的 ArkTS 对应物）=====

  // 选文件入口（UI 经 DocumentViewPicker 拿到 URI 后调这里）。每个文件发一条 file.offer
  // （drop:'send'，字段同上游 Files.kt:728：id/name/size/drop/batch/rel/index/count/bytes）。
  // PC 端 filerecv.js:_offerBatch 在 acceptFromMac=true 时自动接受并回 file.accept，泵随后启动。
  // 未连接时返回 false（上游此时进 waiting outbox；本移植未移植 outbox，如实拒绝）。
  pickAndSend(uris: string[]): boolean {
    if (!uris || uris.length === 0) {
      return false;
    }
    if (!this.connectedFn || !this.connectedFn()) {
      hilog.warn(DOMAIN, TAG, `[files] send: not connected (${uris.length} file(s))`);
      return false;
    }
    const batch: string = util.generateRandomUUID(true);
    const outs: Outgoing[] = [];
    for (const uri of uris) {
      try {
        const out: Outgoing = new Outgoing();
        out.id = util.generateRandomUUID(true);
        out.batch = batch;
        const size: number = this.stageCopy(uri, out);
        outs.push(out);
        hilog.info(DOMAIN, TAG, `[files] out staged: ${out.name} ${size} B`);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `[files] stage failed ${uri}: ${(e as Error).message}`);
      }
    }
    if (outs.length === 0) {
      return false;
    }
    let total: number = 0;
    for (const out of outs) {
      total += out.size;
    }
    outs.forEach((out: Outgoing, index: number): void => {
      this.outgoing.set(out.id, out);
      this.recordSent(out, 'offered');
      this._send({
        't': MsgType.FILE_OFFER,
        'id': out.id,
        'name': out.name,
        'size': out.size,
        'drop': 'send',
        'batch': batch,
        'rel': out.name,
        'index': index,
        'count': outs.length,
        'bytes': total,
      } as Record<string, Object>);
    });
    hilog.info(DOMAIN, TAG, `[files] out offers sent: ${outs.length} file(s) batch=${batch} total=${total} B`);
    this._changed();
    return true;
  }

  // 把 picker URI 复制进沙箱 staging（out.id_文件名），返回文件大小。
  // picker URI 的读权限随进程生命周期，长传输期间复制一份最稳（失败文件也留档可查）。
  private stageCopy(uri: string, out: Outgoing): number {
    const src: fileIo.File = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
    try {
      const st: fileIo.Stat = fileIo.statSync(src.fd);
      out.size = st.size;
      out.name = this.basenameOf(uri);
      const dest: string = `${this.outStageDir}/${out.id}_${out.name}`;
      out.stage = dest;
      const dst: fileIo.File = fileIo.openSync(dest,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.READ_WRITE);
      try {
        const CHUNK: number = 256 * 1024;
        const buf: ArrayBuffer = new ArrayBuffer(CHUNK);
        let pos: number = 0;
        while (pos < st.size) {
          const len: number = Math.min(CHUNK, st.size - pos);
          const n: number = fileIo.readSync(src.fd, buf, { offset: pos, length: len });
          if (n <= 0) {
            break;
          }
          fileIo.writeSync(dst.fd, buf.slice(0, n));
          pos += n;
        }
        if (pos !== st.size) {
          throw new Error(`short copy: ${pos}/${st.size}`);
        }
      } finally {
        fileIo.closeSync(dst.fd);
      }
      return st.size;
    } finally {
      fileIo.closeSync(src.fd);
    }
  }

  // URI 末段作文件名（去 query、清非法字符、限 200——cleanSegment 同款规则）。
  private basenameOf(uri: string): string {
    let s: string = uri;
    const q: number = s.indexOf('?');
    if (q >= 0) {
      s = s.substring(0, q);
    }
    const i: number = s.lastIndexOf('/');
    return this.cleanSegment(i >= 0 ? s.substring(i + 1) : s);
  }

  // PC 回了 file.accept（同意收这个文件）：记状态、起泵。对应上游 Files.kt:274
  // （outgoing.find{state=='offered'} → 'accepted'，pumpNext 见 accepted 即泵）。
  private onAccept(msg: Record<string, Object>): void {
    const id: string = String(msg['id'] || '');
    const out: Outgoing | undefined = this.outgoing.get(id);
    if (!out || out.dead || out.state !== 'offered') {
      return;
    }
    out.state = 'accepted';
    out.sent = 0;
    out.seq = 0;
    out.md = cryptoFramework.createMd('SHA256');
    this.recordSent(out, 'accepted');
    hilog.info(DOMAIN, TAG, `[files] out accepted: ${out.name} size=${out.size}`);
    this._changed();
    this.schedulePump();
  }

  private schedulePump(): void {
    this.outPump = this.outPump.then((): Promise<void> => this.pumpAll()).catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, `pump chain: ${e.message}`);
    });
  }

  // 按 offer 序逐个泵送（上游 pumpNext 一次一个文件；Map 保插入序）。
  private async pumpAll(): Promise<void> {
    for (const out of this.outgoing.values()) {
      if (out.dead || out.state !== 'accepted') {
        continue;
      }
      await this.pumpFile(out);
    }
  }

  // 泵一个文件：读 staging → 64KB/块 base64 → file.chunk → 全量后 file.end {sha256}。
  // 每块 setTimeout(0) 让出事件循环给 WS 层排水（对应上游 queued>1MB sleep 的背压）；
  // 失败/取消 → file.cancel 回报对端（同上游 Files.kt:798）。
  private async pumpFile(out: Outgoing): Promise<void> {
    out.state = 'sending';
    this.recordSent(out, 'sending');
    this._changed();
    hilog.info(DOMAIN, TAG, `[files] out pumping: ${out.name} size=${out.size}`);
    let err: string = '';
    let fd: number = -1;
    try {
      fd = fileIo.openSync(out.stage, fileIo.OpenMode.READ_ONLY).fd;
      const buf: ArrayBuffer = new ArrayBuffer(FILE_CHUNK_BYTES);
      let pos: number = 0;
      let chunks: number = 0;
      while (true) {
        if (out.dead) {
          err = 'cancelled';
          break;
        }
        if (!this.connectedFn || !this.connectedFn()) {
          err = 'disconnected';
          break;
        }
        const len: number = Math.min(FILE_CHUNK_BYTES, out.size - pos);
        if (len <= 0) {
          break;
        }
        const n: number = fileIo.readSync(fd, buf, { offset: pos, length: len });
        if (n <= 0) {
          err = pos < out.size ? 'short read' : '';
          break;
        }
        const data: Uint8Array = new Uint8Array(buf, 0, n);
        const md: cryptoFramework.Md | null = out.md;
        if (md) {
          await md.update({ data: data });
        }
        const b64: string = this.b64.encodeToStringSync(data);
        if (!this._send({ 't': MsgType.FILE_CHUNK, 'id': out.id, 'seq': out.seq++, 'data': b64 } as Record<string, Object>)) {
          err = 'send failed';
          break;
        }
        out.sent += n;
        pos += n;
        chunks++;
        await this.yield0();
        if (chunks % 16 === 0) {
          this._changed(); // 进度节流（每 16 块≈1MB 推一次界面）
        }
      }
      if (!err && !out.dead && out.md) {
        const blob: cryptoFramework.DataBlob = await out.md.digest();
        const hex: string = tdBytesToHex(blob.data);
        this._send({ 't': MsgType.FILE_END, 'id': out.id, 'sha256': hex } as Record<string, Object>);
        out.state = 'sent';
        this.recordSent(out, 'sent');
        hilog.info(DOMAIN, TAG, `[files] out end sent: ${out.name} ${out.sent} B sha=${hex.substring(0, 12)}`);
      } else if (err) {
        hilog.warn(DOMAIN, TAG, `[files] out pump failed ${out.name}: ${err}`);
        this._send({ 't': MsgType.FILE_CANCEL, 'id': out.id } as Record<string, Object>);
      }
    } catch (e) {
      err = String((e as Error).message);
      hilog.warn(DOMAIN, TAG, `out pump error ${out.name}: ${err}`);
      try {
        this._send({ 't': MsgType.FILE_CANCEL, 'id': out.id } as Record<string, Object>);
      } catch (e2) {
        // 发送通道已断，忽略。
      }
    } finally {
      if (fd >= 0) {
        try {
          fileIo.closeSync(fd);
        } catch (e) {
          // 忽略。
        }
      }
    }
    if (err) {
      out.dead = true;
      out.state = 'failed';
      this.recordSent(out, 'failed');
    }
    this._changed();
  }

  // PC 回报 file.done {id, ok, path?}：终态记入已发列表；成功则清 staging。
  private onDone(msg: Record<string, Object>): void {
    const id: string = String(msg['id'] || '');
    const out: Outgoing | undefined = this.outgoing.get(id);
    const ok: boolean = msg['ok'] === true;
    if (out) {
      out.dead = true;
      out.state = ok ? 'done' : 'failed';
      this.recordSent(out, out.state);
      this.outgoing.delete(id);
      if (ok) {
        try {
          fileIo.unlinkSync(out.stage);
        } catch (e) {
          hilog.debug(DOMAIN, TAG, `unlink stage: ${(e as Error).message}`);
        }
      }
      hilog.info(DOMAIN, TAG, `[files] out done: ${out.name} ok=${ok} path=${String(msg['path'] || '')}`);
    } else {
      hilog.debug(DOMAIN, TAG, `[files] out done (unknown id): ${id}`);
    }
    this._changed();
  }

  // PC 拒绝（acceptFromMac 关 / too_big / bad_message，filerecv.js:92）：记状态、清 staging。
  private onRefuse(msg: Record<string, Object>): void {
    const id: string = String(msg['id'] || '');
    const out: Outgoing | undefined = this.outgoing.get(id);
    if (out) {
      out.dead = true;
      out.state = 'refused';
      this.recordSent(out, 'refused');
      this.outgoing.delete(id);
      try {
        fileIo.unlinkSync(out.stage);
      } catch (e) {
        // 忽略。
      }
      hilog.warn(DOMAIN, TAG, `[files] out refused: ${out.name} why=${String(msg['why'] || '')}`);
    }
    this._changed();
  }

  // 已发历史记一条（按 id 更新或新建；上限 50，新在上）。
  private recordSent(out: Outgoing, state: string): void {
    for (const sf of this.sentList) {
      if (sf.id === out.id) {
        sf.state = state;
        sf.sent = out.sent;
        sf.at = Date.now();
        return;
      }
    }
    const sf: SentFile = new SentFile();
    sf.id = out.id;
    sf.name = out.name;
    sf.size = out.size;
    sf.sent = out.sent;
    sf.state = state;
    sf.at = Date.now();
    this.sentList.unshift(sf);
    if (this.sentList.length > 50) {
      this.sentList.pop();
    }
  }

  private yield0(): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      setTimeout(resolve, 0);
    });
  }

  // 已收列表第 index 项的沙箱路径（UI「导出/另存为」用；越界返回 ''）。
  receivedPathAt(index: number): string {
    if (index >= 0 && index < this.received.length) {
      return this.received[index].path;
    }
    return '';
  }

  // 落盘根目录（= 上游 app.getPath('downloads') 在本机的对应物：沙箱 Download/TwinDesk）。
  // TwinDeskCore.buildState 据此注入 files.received（上游 receivedDir 的兜底分支）。
  receivedRootDir(): string {
    return this.rootDir;
  }

  // 路径是否为现存目录（上游 received.js:29-31 `fs.statSync(f).isDirectory()` 的 ArkTS 对应；
  // 沿用本文件 listFileSync 判目录惯例，不依赖 Stat.isDirectory）。供 buildState 判断
  // 用户所选 receivedFolder 是否仍有效。
  isDirPath(p: string): boolean {
    if (!p) {
      return false;
    }
    try {
      fileIo.listFileSync(p);
      return true;
    } catch (e) {
      return false;
    }
  }

  // ===== 状态快照（buildState 的 files 节，手机界面「文件」页读）=====

  view(): Record<string, Object> {
    const recs: Object[] = [];
    for (const rf of this.received) {
      recs.push({
        'name': rf.name,
        'size': rf.size,
        'path': rf.path,
        'at': rf.at,
        'ok': rf.ok,
      } as Record<string, Object>);
    }
    const activeRecs: Object[] = [];
    for (const inc of this.incoming.values()) {
      activeRecs.push({
        'id': inc.id,
        'name': inc.name,
        'size': inc.size,
        'got': inc.got,
      } as Record<string, Object>);
    }
    const sentRecs: Object[] = [];
    for (const sf of this.sentList) {
      sentRecs.push({
        'id': sf.id,
        'name': sf.name,
        'size': sf.size,
        'sent': sf.sent,
        'state': sf.state,
        'at': sf.at,
      } as Record<string, Object>);
    }
    return {
      // 键名冲突修复（2026-12-25）：已收文件数组改名 receivedList。上游 main.js:1697 的
      // files.received 是「当前生效的接收文件夹路径」字符串（receivedDir()），渲染层
      // ui-general.js:241-243 / ui-hub.js:33,48 直接把它当路径显示；此前这里放数组，
      // String(数组) → 「[object Object]」顶掉了路径。数组本身只被 PhoneHome.ets 手机
      // 界面「文件」页消费，改读 receivedList；received 路径由 TwinDeskCore.buildState
      // 合并后按 receivedDir 语义注入（用户选的 receivedFolder 存在则用之，否则 rootDir）。
      'receivedList': recs,
      'active': activeRecs,
      'sent': sentRecs,
      'dir': this.rootDir,
      'offers': this.dropCount,
      'chunks': this.chunkCount,
      // mesh Web UI 文件页（ui-files.js:189 `const ck = f.clip` → :190 ck.error 无守卫读取）
      // 需要 files.clip 存在，否则 render 抛 TypeError。移植版未实现「复制和粘贴文件」
      // 快捷剪贴板文件功能，给空对象让渲染走默认分支（hint 显示引导文案、开关为关）。
      'clip': {} as Record<string, Object>,
      // Bug #3（2026-12-14 实撞）：ui-files.js:155 `const m = f.smb` → :202 m.drive 无守卫读取，
      // :223-224 f.incoming/f.drag 同样直接取属性（inc.receiving / dr.state）。桌面端主进程
      // （main.js:1502）推的 files 节含 smb: smb.view()、incoming: fileRecv.view()、
      // drag: kvm.dragRecv.view()；移植版未实现 SMB 共享/拖入，给与上游 view() 同形的中性值，
      // 渲染走「未连接/无内容」默认分支，不再每秒抛 TypeError。
      // （ArkTS 中 null 不可赋给 Object，中性值一律用空串/0——渲染器全部是 falsy 守卫，语义等价）
      'smb': {
        'busy': '', 'message': '', 'sharing': false, 'peer': '', 'macShare': '',
        'drive': '', 'mountMessage': '', 'wifi': false, 'folder': '',
      } as Record<string, Object>,
      'incoming': { 'receiving': 0, 'last': '' } as Record<string, Object>,
      'drag': { 'state': '', 'last': '' } as Record<string, Object>,
    };
  }

  private _send(msg: Record<string, Object>): boolean {
    if (this.sendFn) {
      return this.sendFn(msg);
    }
    return false;
  }

  // 多链路修复（2026-12-13）：应答优先回在「消息来源链路」上；无来源链路（会话级消息）
  // 退回 init 注入的默认 sendFn（主链路）。上游安卓任意链路的 file.* 都入 Files（Core.kt:530-548）。
  private _sendVia(sender: ((msg: Record<string, Object>) => boolean) | null, msg: Record<string, Object>): void {
    if (sender) {
      sender(msg);
      return;
    }
    this._send(msg);
  }

  private _changed(): void {
    if (this.changedFn) {
      this.changedFn();
    }
  }
}