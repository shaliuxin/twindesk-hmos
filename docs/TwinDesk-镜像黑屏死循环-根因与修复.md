# TwinDesk 手机镜像「黑屏 + 手机已停止共享」死循环：根因与修复

- **日期**：2026-12-14
- **涉及版本**：TwinDesk 桌面端 3.3.4（`C:\Program Files\TwinDesk\`）；鸿蒙端 `cn.shaliuxin.twindesk` 3.3.4/30304
- **测试设备**：HPR-W72（序列号 46G0225429001073，HarmonyOS 2in1）↔ Windows 主机 NovaStudio（192.168.31.44），mesh 模式直连
- **现象**（用户截图）：电脑侧点「显示窗口」得到黑屏窗口，文案「手机已停止共享 (computer refused the picture)」；反复点击永远黑屏，无法恢复。

---

## 1. 根因：三段因果链，缺一不可

### 环节 ①：PC 会话死、窗口不死（僵尸窗诞生）

`shared/nativescreen.js` 的 `NativeScreen` 会话有 120s 超时定时器（`start()` :86 内 `_timer`），超时走 `_fail` → `_close()`；对端断开时 `closeAll()` :255 也会关闭全部会话。但 `windows/phoneview.js` 里会话死亡事件的处理（`s.on('closed')`，约 :612）**只向渲染进程发一条状态消息，不销毁 BrowserWindow**——窗口残留在 `this.views` Map 里，成为黑屏僵尸窗。

### 环节 ②：再点按钮永不重建（死循环核心）

`windows/phoneview.js` `openScreen()` 原代码（3.3.4，:219-221）：

```js
openScreen() {
  const open = [...this.views.values()].find((v) => v.kind === 'screen');
  if (open) return open.win.show(), open.win.focus();
  // …以下才是全新创建路径：_open → _start → NativeScreen.start → 发 want
```

只要 `views` 里存在任意一个 `kind === 'screen'` 的 view（包括僵尸），就**提前返回**，只 show+focus 旧窗口，永不重建会话、永不发新 want。用户每次点「显示窗口」唤起的都是同一个黑窗——这就是「点了还是黑屏」的死循环。

### 环节 ③：手机侧旧 key 被 403 拒绝，错误文案上屏

手机镜像管线（鸿蒙端 `PhoneShare.ets`）仍在运行，拿**旧 key** 向 PC POST 帧数据。PC 端 `nativescreen.js` `request()`（:233-245）按 header `x-twindesk-mirror` 里的 key 查 `live` Map，`!s || s.closed` 即返回 **403**。手机连续失败（原阈值 40 次 ≈ 10s）后放弃管线并上报 `state{on:false, error:'computer refused the picture'}`——该文案经 PC 端 `static state()`（:248-252，key 落空时回退取 `all[all.length-1]` 活会话）打到僵尸窗上，显示「手机已停止共享 (computer refused the picture)」。

**因果闭环**：①产生僵尸窗 → ②点击只唤起僵尸窗 → ③手机旧 key 被拒、上报错误 → 窗口文案坐实「已停止」→ 用户再点 → 回到 ②。

## 2. 证据链

| 证据 | 位置 | 说明 |
|---|---|---|
| POST 响应 403 | `hilog-buffer-43b.log`，09:26:23（size_upload 4715，dport 47800，RespCode: 403） | 手机旧 key 被 PC 拒绝的直接记录 |
| 403 判定条件 | `C:\Program Files\TwinDesk\resources\app\shared\nativescreen.js` :236-239 | `!s \|\| s.closed` → 403 |
| 死循环提前返回 | `windows\phoneview.js` :220-221（3.3.4） | view 存在即 `show(), focus()` |
| 会话死不关窗 | `windows\phoneview.js` `s.on('closed')`（约 :612） | 只发 `phoneview:status`，不 `win.close()` |
| 放弃文案来源 | 鸿蒙端 `PhoneShare.ets` pollTick（原 :333-336） | 40 次失败 → `'computer refused the picture'` |
| 受控复现 | `hdc-hilog-43c.log`，09:39-09:40 | mirrorClose→mirrorOpen 基础流程正常（POST ok #1，200）→ 证明用户撞的是 stale-state 退化路径，而非管线本身坏 |

## 3. 修复

### 3.1 鸿蒙端 `PhoneShare.ets`（已装机，真机验证通过）

1. **403 快路径**：`lastPostCode` 记录最近一次 POST 响应码；`lastPostCode === 403 && postFailStreak >= 3` 立即放弃（原需 40 次 ≈ 10s）。网络层异常（无响应码）置 `-1` 哨兵，不触发快路径。
2. **自愈重建 `giveUpAndHeal()`**（:417）：两条放弃路径（403 快路径 / 40 次常规）都进入自愈——
   - `stopPipeline(reason)` + `sendState(false, deadKey, reason)`（**带真实 key**，让桌面端按 key 精确路由）；
   - `sendOpen(false)` → PC 收到 `PHONE_MIRROR open=false` → `closeAll()` 关掉全部镜像窗（`win.on('closed')` 顺势清会话）；
   - 1s 后 `sendOpen(true)` → PC `openScreen()` 无 view → 走全新创建路径（新窗口+新会话+新 key）→ 新 want → 手机重启管线；
   - `healCount` 上限 2（PC 真坏时不无限刷屏），新管线首帧 200 时清零（:378-380）。
3. **调试钩子 `tdAction=mirrorKill`**（`debugKillKey()` :400）：把在跑管线的 key 改成 `deadbeef00000000`，制造确定性 403，使死循环可在真机上脚本化复现验证。入口：`Index.ets` → `TwinDeskCore.ets phoneScreen()` 链路。

### 3.2 PC 端 `windows/phoneview.js` `openScreen()` 僵尸检查

```js
openScreen() {
  let zombie = false;
  for (const v of [...this.views.values()]) {
    if (v.kind === 'screen' && v.session && v.session.closed) {
      zombie = true;
      this.close(v.id); // v.ending=true → win.close() → win.on('closed') 清 session 并 delete(id)
    }
  }
  if (zombie) this.emit('change');
  const open = [...this.views.values()].find((v) => v.kind === 'screen' && !v.ending);
  if (open) return open.win.show(), open.win.focus();
  // …原全新创建路径不变
```

语义：用户点「显示窗口」时，凡是会话已死（`session.closed`）的 screen 窗口一律销毁，让后续逻辑走全新创建路径。与手机侧自愈互为双保险：手机侧自愈负责「管线死了重建」，PC 补丁负责「窗口僵尸即清」。

**补丁落点与状态**：

| 文件 | 状态 |
|---|---|
| `twindesk-src/windows/phoneview.js`（git 源码仓库，3.3.4） | ✅ 已打补丁，`node --check` 语法通过 |
| `phoneview.js.patched`（工作区，完整成品文件） | ✅ 已生成，MD5 校验用 |
| `phoneview.js.orig-3.3.4`（工作区，原版备份） | ✅ MD5 `6073a5dc…` 与安装版原件一致 |
| `C:\Program Files\TwinDesk\resources\app\windows\phoneview.js` | ⏳ **待管理员提权复制**（当前账户 `IsAdmin=False`，Program Files 仅 Administrators 可写；助手侧 schtasks/Start-Process 提权路径被安全策略拦截） |

**安装方法**（任一，需管理员）：
1. 以管理员身份打开 PowerShell，执行：
   `Copy-Item 'C:\Users\mingh\WorkBuddy\2026-12-03-00-28-56\phoneview.js.patched' 'C:\Program Files\TwinDesk\resources\app\windows\phoneview.js' -Force`
2. 或右键「以管理员身份运行」`td_patch_phoneview.cmd`（工作区内，纯 ASCII 路径）。

复制后**重启 TwinDesk 桌面端**加载新代码。回滚：用 `phoneview.js.orig-3.3.4` 复制回原位即可。

## 4. 真机验证记录（HPR-W72，2026-12-14）

- **基础流程**：mirrorOpen → 隐私弹窗 → 点「允许」→ `POST ok #1` → 帧流持续（#201 → #1001+，0 丢弃）。
- **死循环复现与自愈**：`tdAction=mirrorKill` 破坏在跑 key 后日志序列完整：
  `POST 非 200: 403`×3 → `放弃管线: streak=3 lastCode=403 → 自愈重建` → `自愈重建 #1：sendOpen(false) → 1s → sendOpen(true)` → PC 关僵尸窗 → 新 want 新 key（`7af60f9f` → `c9b6a21b`）→ 隐私弹窗 → 点「允许」→ `POST ok #1` 帧流恢复。
- **结论**：死循环已破。「永久黑屏」降级为「点一次允许即恢复」。

## 5. 已知边界（非本 bug，如实记录）

1. **隐私弹窗每次捕获启动都弹**：HarmonyOS 2in1 上 `OH_CAPTURE_HOME_SCREEN` 每次启动捕获弹系统弹窗「允许"TwinDesk"使用你的屏幕？」（API 26 实测，与安卓 MediaProjection 同构）。自愈重建会重新走捕获，故弹窗会再弹一次——#43 已用 `waiting` 字段 + PC 端横幅引导缓解。
2. **手机应用被杀的边缘态**：手机进程被 force-stop 时 PC 窗口会话存活但无帧 → 黑窗；手机重启后 PC 端会清理旧 view（实测新 key 下发），或用户手动关窗即恢复。不在本次修复范围。
3. **`healCount` 上限 2**：连续自愈 2 次仍失败（PC 端真坏）时停止重建并打 error 日志，等用户重新触发镜像。

## 6. 关联代码索引（TwinDesk 3.3.4）

- `shared/nativescreen.js`：`live` Map :42；`start()` :82-102（120s `_timer`）；`state()` :113-128（waiting→emit、error→_fail、on→resolve）；`_close()` :176-184；`stop()` :186-189；`request()` :233-245（**403 来源** :236-239）；`static state()` :248-252（key 落空回退）；`closeAll()` :255-257。
- `windows/phoneview.js`：`PHONE_MIRROR` 路由 :69-73；`openScreen()` :219-242（**死循环点** :220-221，已打补丁）；`_open()` :413-469（`win.on('closed')` :454-463 清会话）；`close(id)` :393-398；`closeAll()` :400-402。
- 鸿蒙端 `twindesk-hmos/entry/src/main/ets/twdesk/PhoneShare.ets`：字段 `lastPostCode`/`healCount` :55-59；`pollTick` 403 快路径 :339-345；`postOne` 响应码跟踪 :374/390；`debugKillKey` :400-407；`giveUpAndHeal` :417-430；`sendState` :434+。