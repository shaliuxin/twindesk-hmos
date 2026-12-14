# TwinDesk 补丁回滚步骤（维护用）

> 本文档给出把 **TwinDesk 3.3.4 Windows 安装版** 上已打的 4 组本地补丁**回滚到原版**的完整步骤。
>
> - 文档日期：2026-12-14（本地时间）
> - 适用对象：`C:\Program Files\TwinDesk\resources\app` 下被补丁的 4 个 JS 文件
> - 配套文档：`TwinDesk-Patcher-打包与验证步骤.md`（讲如何打补丁）、`TwinDesk-镜像黑屏死循环-根因与修复.md`（讲补丁 4 的根因）
> - 事实声明：本文所有路径、MD5、标记计数均为 2026-12-14 在本机实际核验，非推测。

---

## 一、回滚机制总览

补丁由 `TwinDeskPatchSetup.exe`（或早期 `.ps1` 脚本）写入 `C:\Program Files\TwinDesk\resources\app` 下的 4 个文件。**回滚 = 用对应的原版文件覆盖回这 4 个位置**。

- 写入 `Program Files` 需要**管理员权限**（当前账户非管理员，ACL 仅 Administrators 可写）。所以下文所有复制命令都要在**以管理员身份运行的 Windows PowerShell** 里执行。
- 回滚后需**重启 TwinDesk** 才生效（补丁改的是加载期 JS）。
- 本文不依赖任何「撤销 exe」——补丁器本身没有回滚模式；回滚靠复制原版文件完成。

---

## 二、回滚源清单（关键：先认清哪个是真原版）

4 个目标的「原版备份」来源不一致，其中有一个**陷阱**，务必按下表取用：

| # | 回滚目标（安装版内路径） | 原版备份位置 | 原版 MD5 | 原版判定标记 |
|---|---|---|---|---|
| 1 | `windows\ui-phone.js` | 工作区 `ui-phone.js.orig-3.3.4` | `d347c22989435bd9eab7b747f2210faa` | 含 `showBtn.disabled = !ready;`、**不含** `br.nativeMirror` |
| 2 | `windows\mesh\ui-phone.js` | 工作区 `ui-phone.js.mesh.bak` | `bdb852fc47a2395b3c1a68a30bfc49b5` | 同上 |
| 3 | `shared\ui-device-android.js` | 安装版内 `shared\ui-device-android.js.premirror.bak` | `b6e5ca18a121bffbc3f6c7e10d3ce21e` | 同上 |
| 4 | `windows\phoneview.js` | 工作区 `phoneview.js.orig-3.3.4` | `6073a5dcb36452cfbd5a0b04cbff5b01` | **不含** `zombie` |

> ⚠️ **陷阱（必读）**：工作区里的 `ui-phone.js.prod.bak`（MD5 `1458dfbd…`）**不是原版**——它与当前已打补丁的 `windows\ui-phone.js` 逐字节相同（含 `br.nativeMirror`）。它是早期打补丁**之后**留下的快照。**回滚目标 1 时绝不能用它**，必须用 `ui-phone.js.orig-3.3.4`。
>
> 该原版是 2026-12-14 用 `td-patcher-src\reconstruct_orig_ui_phone.py` 通过「反向替换」（补丁 1 的确定性逆操作）重建的；`test_patch_offline.py` 已验证「反向替换→再打补丁」能还原回已安装版本，逻辑闭合。

**当前已打补丁状态**（回滚后应消失的指纹，供对照）：

| 目标 | 补丁后 MD5 | 补丁后标记 |
|---|---|---|
| `windows\ui-phone.js` | `1458dfbda465f2f728b294b2b54b8526` | `br.nativeMirror` ×1 |
| `windows\mesh\ui-phone.js` | `3f2b8724d0f1b6940b4ee38b053ebbaa` | `br.nativeMirror` ×1 |
| `shared\ui-device-android.js` | `6d11ba03c56f05e47585dbc58980288b` | `br.nativeMirror` ×3 |
| `windows\phoneview.js` | `b953e6225b0810c4e2d0b99302dff27b` | `zombie` ×3 |

---

## 三、前置条件

1. **关闭 TwinDesk**（否则文件被占用，且回滚后需重启才能生效）：
   ```powershell
   taskkill /F /IM TwinDesk.exe
   ```
2. **以管理员身份打开 Windows PowerShell**（开始菜单搜 PowerShell → 右键「以管理员身份运行」）。
3. 确认 4 个原版备份都在（见第二节路径）。工作区 3 个 + 安装版内 1 个。

---

## 四、回滚步骤

### 方案 A：全量回滚（4 个文件一次回退，推荐）

在**管理员 PowerShell** 中整段执行：

```powershell
$app = 'C:\Program Files\TwinDesk\resources\app'
$ws  = 'C:\Users\mingh\WorkBuddy\2026-12-03-00-28-56'

# 目标1 windows\ui-phone.js  ← 用重建的原版（勿用 prod.bak！）
Copy-Item "$ws\ui-phone.js.orig-3.3.4" "$app\windows\ui-phone.js" -Force
# 目标2 windows\mesh\ui-phone.js
Copy-Item "$ws\ui-phone.js.mesh.bak"   "$app\windows\mesh\ui-phone.js" -Force
# 目标3 shared\ui-device-android.js（原版就在安装版内，自己覆盖自己）
Copy-Item "$app\shared\ui-device-android.js.premirror.bak" "$app\shared\ui-device-android.js" -Force
# 目标4 windows\phoneview.js
Copy-Item "$ws\phoneview.js.orig-3.3.4" "$app\windows\phoneview.js" -Force

Write-Host 'ROLLBACK COPIES DONE'
```

### 方案 B：单文件回滚（只退某一个）

只复制对应那一个文件即可，命令从方案 A 中挑一行。例如只回滚 `phoneview.js`：

```powershell
Copy-Item 'C:\Users\mingh\WorkBuddy\2026-12-03-00-28-56\phoneview.js.orig-3.3.4' 'C:\Program Files\TwinDesk\resources\app\windows\phoneview.js' -Force
```

### 方案 C：重装 TwinDesk（终极兜底）

若原版备份丢失或安装版本身损坏：卸载 TwinDesk → 重新安装 **3.3.4** 原版 → 不要运行 `TwinDeskPatchSetup.exe`。这会回到完全未打补丁状态（注意：重装会清掉用户数据/设置，属破坏性操作，需用户确认）。

---

## 五、回滚后验证（必做）

在管理员 PowerShell 中核对 MD5 与标记，确认已回到原版：

```powershell
$app = 'C:\Program Files\TwinDesk\resources\app'
Get-FileHash "$app\windows\ui-phone.js"          -Algorithm MD5 | Format-List   # 期望 D347C22989435BD9EAB7B747F2210FAA
Get-FileHash "$app\windows\mesh\ui-phone.js"     -Algorithm MD5 | Format-List   # 期望 BDB852FC47A2395B3C1A68A30BFC49B5
Get-FileHash "$app\shared\ui-device-android.js"  -Algorithm MD5 | Format-List   # 期望 B6E5CA18A121BFFBC3F6C7E10D3CE21E
Get-FileHash "$app\windows\phoneview.js"         -Algorithm MD5 | Format-List   # 期望 6073A5DCB36452CFBD5A0B04CBFF5B01

# 标记应消失
Select-String -Path "$app\windows\ui-phone.js","$app\windows\mesh\ui-phone.js","$app\shared\ui-device-android.js" -Pattern 'br.nativeMirror' | Measure-Object | Select-Object Count   # 期望 0
Select-String -Path "$app\windows\phoneview.js" -Pattern 'zombie' | Measure-Object | Select-Object Count   # 期望 0
```

> 说明：`Get-FileHash` 输出为大写十六进制，本文表格与 `md5sum` 为小写，二者是同一值的大小写差异。目标 4 的期望值以第二节表格 `6073a5dcb36452cfbd5a0b04cbff5b01` 为准。

**功能层验证**：重启 TwinDesk 后——
- 补丁 1/2/3 回滚后，「显示手机屏幕 / 显示屏幕」按钮恢复为**要求无线调试**的原版行为（不再走原生镜像）；
- 补丁 4 回滚后，`openScreen()` 恢复原版「view 存在即 show+focus」逻辑（僵尸窗死循环问题会重新出现，这是回滚的预期代价）。

---

## 六、回滚与 TwinDeskPatchSetup.exe 的关系

- 回滚**不会**卸载 exe；exe 仍在，随时可再次运行重新打补丁。
- 回滚后再运行 `TwinDeskPatchSetup.exe`：补丁器检测到标记消失 → 重新打补丁 → 目标 3 因 `.premirror.bak` 已存在会**保留最初原版不覆盖**；目标 1/2/4 会新建 `.premirror.bak`（即当前原版）。即「回滚 → 再打补丁」可逆，原版不会丢。
- 若希望**永久禁用**补丁：回滚后不要再运行 exe 即可。

---

## 七、常见陷阱

1. **`ui-phone.js.prod.bak` 不是原版**（是补丁后快照）——回滚目标 1 只用 `ui-phone.js.orig-3.3.4`。
2. **必须管理员 PowerShell**：普通权限写 `Program Files` 会报「拒绝访问」。
3. **必须先关 TwinDesk**：文件被占用时复制会失败或回滚不生效。
4. **行尾/编码**：原版为 UTF-8 无 BOM + LF；用 `Copy-Item` 原样复制不会改变字节，勿用会改行尾的编辑器另存。
5. **回滚是有意降级**：补丁 4 修的是真实死循环，回滚后该问题会复现——回滚前请确认确有必要。

---

## 附录：指纹速查

| 文件 | 原版 MD5（回滚目标） | 补丁后 MD5（当前安装版） |
|---|---|---|
| `windows\ui-phone.js` | `d347c22989435bd9eab7b747f2210faa` | `1458dfbda465f2f728b294b2b54b8526` |
| `windows\mesh\ui-phone.js` | `bdb852fc47a2395b3c1a68a30bfc49b5` | `3f2b8724d0f1b6940b4ee38b053ebbaa` |
| `shared\ui-device-android.js` | `b6e5ca18a121bffbc3f6c7e10d3ce21e` | `6d11ba03c56f05e47585dbc58980288b` |
| `windows\phoneview.js` | `6073a5dcb36452cfbd5a0b04cbff5b01` | `b953e6225b0810c4e2d0b99302dff27b` |

*本文基于 2026-12-14 本机实测；所有 MD5 可用上列命令复现核验。*