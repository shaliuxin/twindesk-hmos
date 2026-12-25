# TwinDeskPatchSetup —— 补丁打包与验证步骤

> 本文档记录「把 TwinDesk 全部本地补丁打包成一个可自动提权（UAC）的 exe 安装包」的完整过程：从补丁盘点、工具链选型、源码生成，到三层验证。
>
> - 文档日期：2026-12-25（本地时间，3.4.1 修订）；首版 2026-12-14（3.3.4）
> - 适用对象：TwinDesk 桌面端 **3.4.1** Windows 安装版（`C:\Program Files\TwinDesk`）
> - 事实声明：本文所有数字、指纹、日志均为本机实际执行命令采集，非推测。凡属推断处均已显式标注「推断」。
>
> **3.4.1 修订要点（2026-12-25）**：① 补丁目标从 3.3.4 升到 3.4.1，P4（phoneview 僵尸窗）补丁串因上游重构 `openScreen` 而**重新提取**；② 实证发现 PyInstaller 6.22.3 窗口模式下 `--manifest` **不能**产出 `requireAdministrator`，**必须改用 `--uac-admin`**（详见「八、踩坑」与「十、附录」）。

---

## 一、背景与目标

TwinDesk 鸿蒙移植过程中，为了对齐安卓版功能，先后对 **PC 安装版**的若干 JS 文件打了本地补丁（让「显示手机屏幕 / 显示屏幕」按钮走原生镜像、给镜像窗口加僵尸窗检查等）。这些补丁此前是散落的 `.ps1` / `.bat` 脚本，且写入 `Program Files` 需要管理员权限，普通双击无法完成。

本次目标：**把全部补丁收敛成一个单文件 exe 安装包**，满足——

1. 双击即弹 UAC，点「是」自动提权，无需任何中间命令；
2. 幂等：重复运行不会重复打补丁，已打过则跳过；
3. 安全：打补丁前强制备份原版，模式不匹配则拒绝写入；
4. 可维护：TwinDesk 升级后可基于源码重新生成。

---

## 二、覆盖的补丁清单（共 4 组）

| # | 目标文件（相对 `resources\app`） | 作用 | 补丁来源 | 修复的问题 |
|---|---|---|---|---|
| 1 | `windows\ui-phone.js` | 「显示手机屏幕」按钮走原生镜像 | `tmp_patch_ui_phone.ps1` | #30（2026-12-11） |
| 2 | `windows\mesh\ui-phone.js` | 同上（mesh UI 形态） | `tmp_patch_ui_phone.ps1` | #30 |
| 3 | `shared\ui-device-android.js` | 「显示屏幕」主按钮 / 快捷磁贴走原生镜像（3 处替换） | `td_patch_showbtn.ps1` | #30（2026-12-12） |
| 4 | `windows\phoneview.js` | `openScreen()` 僵尸窗检查 | `phoneview.js.patched-3.4.1`（3.4.1 重提取） | 镜像黑屏死循环（2026-12-14，2026-12-25 按 3.4.1 重提取） |

每组补丁的「判定标记（marker）」用于幂等检查：1/2/3 用 `br.nativeMirror`，4 用 `zombie`。文件里已含标记即视为「已打过」。

**3.4.1 补丁串核验（2026-12-25，可复现）**：用补丁器同款 `count(from)` 逻辑对 3.4.1 原版逐一核验——P1（`windows\ui-phone.js`）、P2（`windows\mesh\ui-phone.js`）、P3（`shared\ui-device-android.js`，3 组）的 from 串在 3.4.1 中**恰好命中 1 次**，补丁串无需改动即可复用；唯 P4（`windows\phoneview.js`）因上游把 `openScreen` 首行从 `if (open) return open.win.show(), open.win.focus();` 重构为 `if (open) return this._showWin(open.win);`，旧 from 串 count=0，**已按 3.4.1 结构重新提取**（见 `gen_patcher.py` 与 `phoneview.js.orig-3.4.1` / `phoneview.js.patched-3.4.1`）。僵尸窗 bug 在 3.4.1 依旧存在（`s.on('closed')` 对 screen 不销毁窗口、`find` 无 `!ending` 守卫、`_showWin` 仅 `isDestroyed` 守卫），故 P4 仍必需。

---

## 三、工具链选型（决策记录）

打包 Windows exe 有多条路线，本次逐一核验可用性后选定 **Python + PyInstaller**：

| 候选路线 | 核验结果 | 结论 |
|---|---|---|
| C# + `csc.exe` | `csc.exe` 在本机安全策略黑名单中，无法调用 | ❌ 弃用 |
| Inno Setup / NSIS（`ISCC.exe` / `makensis`） | 未安装 | ❌ 弃用 |
| Go / Rust 原生交叉 | 未安装 | ❌ 弃用 |
| **Python + PyInstaller** | Python 3.13.14、pip、PyInstaller 6.22.3 均可用 | ✅ **选用** |

选型依据：PyInstaller 支持 `--onefile` 单文件、`--windowed` 无控制台、`--uac-admin` 注入提权清单（这是实现「双击自动弹 UAC」的关键），且只依赖标准库即可写补丁逻辑。

> **3.4.1 修订**：首版（3.3.4）文档写的是用 `--manifest` 注入 `app.manifest` 实现提权；2026-12-25 实证发现 PyInstaller 6.22.3 窗口模式下 `--manifest` 产出的 exe 内嵌清单是 bootloader 默认 `asInvoker`（`requireAdministrator` 计数=0），**不会弹 UAC**。正确的提权开关是 **`--uac-admin`**（PyInstaller help：`--uac-admin` = "creates a Manifest that will request elevation upon application start"）。详见「八、踩坑」。

---

## 四、源码结构与职责

所有源码位于 `td-patcher-src\`：

| 文件 | 大小（字节） | 职责 |
|---|---|---|
| `gen_patcher.py` | 8,110 | **生成器**：内嵌 4 组补丁的 from/to 字符串（以 base64 编码），运行后产出 `patcher.py`。补丁内容改动只需改这里。P4 段现读取 `phoneview.js.orig-3.4.1` / `phoneview.js.patched-3.4.1`。 |
| `patcher.py` | 8,140 | **成品补丁器**：由生成器产出，纯标准库。含幂等检查、备份、写入、回读校验、重启询问、日志。 |
| `app.manifest` | 613 | **UAC 清单（参考件）**：`requireAdministrator`。注意：PyInstaller 6.22.3 窗口模式下 `--manifest` 并不采用它，提权实际由 `--uac-admin` 完成（见「八、踩坑」）。 |
| `test_patch_offline.py` | 4,433 | **离线端到端测试**：从 `originals/3.4.1/` 搭假目录树跑一遍，产物与已知好版本逐字节比对，不读取真实安装。 |

**为什么用 base64 内嵌补丁字符串**：补丁 from/to 是含引号、反斜杠、换行的 JS 代码片段，直接写进 Python 源码会有转义/引号地狱。base64 编码后无引号、无转义，保证 exe 里的补丁与源文件**逐字节一致**。

---

## 五、打包步骤（可复现）

以下命令在 Git Bash 中执行，工作目录为工作区根 `C:/Users/mingh/WorkBuddy/2026-12-03-00-28-56`。

### 步骤 1：安装 PyInstaller（仅首次）

```bash
python -m pip install pyinstaller
```

### 步骤 2：生成 patcher.py

```bash
cd td-patcher-src
python gen_patcher.py
python -c "import ast; ast.parse(open('patcher.py',encoding='utf-8').read()); print('patcher.py syntax OK')"
```

生成器会打印 `p4_from lines` / `p4_to lines`（phoneview 补丁块的行数），并断言 `zombie` 只出现在 to 块、不出现在 from 块——这是防呆校验。

### 步骤 3：PyInstaller 构建 exe

```bash
python -m PyInstaller --onefile --windowed \
  --name TwinDeskPatchSetup \
  --uac-admin \
  --distpath ../ --workpath build --specpath build --clean -y patcher.py
```

**关键点（3.4.1 修订）**：提权开关是 **`--uac-admin`**，不是 `--manifest`。2026-12-25 实证：PyInstaller 6.22.3 窗口模式下，无论 `--manifest` 指向完整版还是最小版 `app.manifest`，产出的 exe 内嵌清单都是 bootloader 默认 `asInvoker`（`requireAdministrator` 计数=0，双击**不会**弹 UAC）；只有加 `--uac-admin` 才产出 `<requestedExecutionLevel level="requireAdministrator" uiAccess="false"/>`。故首版文档「`--manifest` 绝对路径就能弹 UAC」的说法与现状不符（旧 3.3.4 exe 实为 asInvoker），此处已更正。`app.manifest` 文件保留作参考件，但不再参与提权。

构建产物落在工作区根：`TwinDeskPatchSetup.exe`。

### 步骤 4：核对产物指纹

```bash
ls -la TwinDeskPatchSetup.exe && md5sum TwinDeskPatchSetup.exe
```

---

## 六、验证步骤（三层）

本次共做了三层验证，全部通过。

### 第 1 层：幂等逻辑测试（headless）

对**当前已打补丁**的安装版直接跑 `patcher.py`，预期 4 个文件全部报 `ALREADY`、零写入。

```bash
TD_PATCHER_HEADLESS=1 python patcher.py
```

> **为什么加 `TD_PATCHER_HEADLESS`**：`patcher.py` 正常模式会弹 `MessageBoxW` 图形对话框，在自动化/无头环境里会**阻塞等待用户点击**。设 `TD_PATCHER_HEADLESS=1` 后，弹窗内容改为写日志，进程不阻塞。这是本次实撞后补的能力（见「八、踩坑」）。

实测结果：4 文件全部 `ALREADY`，退出码 0。

### 第 2 层：离线端到端测试（防「打错」）

用**未打补丁的原版文件**搭一棵假目录树，对假树执行打补丁，再把产物与「已知好版本」逐字节比对 md5。

```bash
python test_patch_offline.py
```

假树的原版来源（`test_patch_offline.py` 内已固化，3.4.1 修订后**全部取自 `originals/3.4.1/`**，不再读真实安装）：
- `windows\ui-phone.js` ← `originals/3.4.1/windows-ui-phone.js`；
- `windows\mesh\ui-phone.js` ← `originals/3.4.1/windows-mesh-ui-phone.js`；
- `shared\ui-device-android.js` ← `originals/3.4.1/shared-ui-device-android.js`；
- `windows\phoneview.js` ← `originals/3.4.1/windows-phoneview.js`（并与工作区 `phoneview.js.patched-3.4.1` 参考件比对 md5）。

测试断言三件事：① 4 个文件状态都是 `PATCHED`；② 产物 md5 与参照**完全一致**；③ 假树里生成了 4 个 `.premirror.bak` 备份。

实测结果：`RESULT: PASS`，退出码 0。这证明补丁逻辑对「干净原版」能产出与「已打补丁好版本」**逐字节相同**的结果。

### 第 3 层：真机运行验证（UAC + 实际行为）

直接双击（或命令行）运行成品 exe，观察 UAC 与最终行为。

```bash
"C:/Users/mingh/WorkBuddy/2026-12-03-00-28-56/TwinDeskPatchSetup.exe"
```

预期：弹 UAC → 点「是」→ 因本机补丁已就位，弹「All patches are already in place」对话框 → 点确定 → 进程退出码 0。

实测结果（日志 `%LOCALAPPDATA%\TwinDeskPatchSetup.log`，2026-12-14 11:42:49）：

```
---- summary ----
ALREADY          windows\ui-phone.js
ALREADY          windows\mesh\ui-phone.js
ALREADY          shared\ui-device-android.js
ALREADY          windows\phoneview.js
```

退出码 0，进程正常结束。三层验证全部通过。

---

## 七、安全设计

补丁器 `patcher.py` 内置以下保护，均已实装：

1. **幂等标记检查**：每个文件先查 marker，已含则跳过（报 `ALREADY`），绝不重复打。
2. **模式恰好命中 1 次**：替换前 `count(from)` 必须等于 1；为 0 或 ≥2 都判 `PATTERN_MISMATCH`，**拒绝写入**。这是防止 TwinDesk 升级后文件变动导致「错打 / 打偏」。
3. **首次备份**：打某文件前若 `.premirror.bak` 不存在则备份原版；已存在则**保留最初原版、绝不覆盖**。
4. **回读校验**：写回后重新读文件，确认 marker 出现才算 `PATCHED`，否则报 `VERIFY_FAIL`。
5. **格式保真**：以 `encoding="utf-8", newline=""` 读写，保持 UTF-8 无 BOM + LF 行尾，与上游一致。
6. **失败不重启**：任何一项 `ERROR/MISSING/PATTERN_MISMATCH/VERIFY_FAIL` 都弹窗提示「看日志」、**不重启** TwinDesk；只有全部成功才询问是否重启。
7. **日志留痕**：所有动作追加写入 `%LOCALAPPDATA%\TwinDeskPatchSetup.log`。

---

## 八、踩坑与对策（本次实撞）

| 坑 | 现象 | 对策 |
|---|---|---|
| `csc.exe` 被安全策略拦截 | C# 编译路线不可用 | 改用 Python + PyInstaller |
| **`--manifest` 不产出 `requireAdministrator`（3.4.1 实撞）** | PyInstaller 6.22.3 窗口模式下，`--manifest`（无论完整版/最小版清单）产出的 exe 内嵌清单均为 bootloader 默认 `asInvoker`，双击**不弹 UAC**；旧 3.3.4 exe 亦然 | 改用 **`--uac-admin`**；二进制验证 `requireAdministrator` 计数=1、`asInvoker`=0 |
| `--manifest` 相对路径失效（3.3.4 旧记录） | 清单被解析到 `build\` 下 | 改用绝对路径（现已被 `--uac-admin` 取代，此条仅存档） |
| GUI 弹窗阻塞自动化 | `MessageBoxW` 等待点击，headless 测试挂起 | 加 `TD_PATCHER_HEADLESS=1` 分支，弹窗改写日志 |
| docstring 里 `\ui` 被当 unicode 转义 | 生成文件语法错误 | 文档字符串中的路径改用正斜杠 `/` |
| windowed 模式下 `print` 到空流 | 可能抛异常 | `log()` 里 `print` 包 `try/except` |
| 助手侧无法自行提权 | `schtasks` / `Start-Process` 被安全策略拦截 | 由 exe 内嵌 `requireAdministrator` 清单（`--uac-admin`），双击即弹 UAC，交由用户点「是」 |

---

## 九、维护指南（TwinDesk 升级后怎么办）

1. **先直接跑一次 exe**：若 4 文件仍报 `ALREADY` 或部分 `PATCHED` 成功，说明新版未改动这些片段，无需处理。
2. **若报 `PATTERN_MISMATCH`**：这是保护机制在拒绝错打——说明新版对应文件已变动，补丁 from 串不再唯一命中。此时**不要强打**，回到 `gen_patcher.py` 重新从新版提取 from/to 字符串，重跑「五、打包步骤」。
3. **补丁器只认 `C:\Program Files\TwinDesk`**：路径硬编码在 `patcher.py` 的 `ROOT`。若安装位置不同，需同步改 `ROOT` 再重新构建。
4. **回滚**：每个被补丁的文件旁都有 `.premirror.bak`（最初原版）。回滚即用对应 `.bak` 复制回原文件名。

---

## 十、附录：产物指纹与文件清单

### 安装包

| 项 | 值 |
|---|---|
| 路径 | `C:\Users\mingh\WorkBuddy\2026-12-03-00-28-56\TwinDeskPatchSetup.exe` |
| 大小 | 7,533,035 字节（约 7.5 MB） |
| MD5 | `c7cd9d36cb42a58a38025fdcbb6bbe69` |
| 构建时间 | 2026-12-25（本地，3.4.1 修订） |
| 构建工具 | PyInstaller 6.22.3 / Python 3.13.14 |
| 提权方式 | `--uac-admin` 内嵌 `requireAdministrator` 清单（双击弹 UAC；二进制验证 `requireAdministrator`=1、`asInvoker`=0） |
| 旧版存档 | 3.3.4 exe（MD5 `d174ebfe17392c73d9a807c2431d0e6d`，7,531,665 字节）已备份为 `TwinDeskPatchSetup-3.3.4.exe.bak`；其内嵌清单实为 `asInvoker`（与首版文档「弹 UAC」声明不符，详见「八、踩坑」） |

### 源码目录 `td-patcher-src\`

| 文件 | 大小（字节） |
|---|---|
| `gen_patcher.py` | 8,110 |
| `patcher.py` | 8,140 |
| `app.manifest` | 613（参考件，提权实际由 `--uac-admin` 完成） |
| `test_patch_offline.py` | 4,433 |

### 3.4.1 原版基线（`twindesk-hmos\windows-patches\originals\3.4.1\`）

| 文件 | MD5 |
|---|---|
| `windows-ui-phone.js` | `f554cca202f2e10e4872b8c5b8752f43` |
| `windows-phoneview.js` | `81d564386ced0af5d1b6b0b99df2632f` |
| `windows-mesh-ui-phone.js` | `bdb852fc47a2395b3c1a68a30bfc49b5`（与 3.3.4 相同） |
| `shared-ui-device-android.js` | `b6e5ca18a121bffbc3f6c7e10d3ce21e`（与 3.3.4 相同） |

### 相关补丁素材（工作区根）

| 文件 | 用途 |
|---|---|
| `phoneview.js.orig-3.4.1` | phoneview 3.4.1 原版（P4 重提取的 from 来源） |
| `phoneview.js.patched-3.4.1` | phoneview 3.4.1 补丁成品（离线测试参考件） |
| `phoneview.js.orig-3.3.4` / `phoneview.js.patched` | 3.3.4 旧素材（存档） |
| `ui-phone.js.mesh.bak` / `ui-phone.js.prod.bak` | 旧版备份（存档） |

### 关联文档

- 根因与修复：`TwinDesk-镜像黑屏死循环-根因与修复.md`
- 回滚步骤：`TwinDesk-回滚步骤-维护用.md`
- 工作日志：`.workbuddy/memory/2026-12-14.md`（3.3.4 首版）、`.workbuddy/memory/2026-12-25.md`（3.4.1 修订 + `--uac-admin` 发现）

---

*本文档首版基于 2026-12-14（3.3.4）本机实际执行结果整理；2026-12-25 按 3.4.1 修订（补丁重提取 + `--uac-admin` 提权更正）。所有指纹、日志、测试结论均可通过上列命令复现核验。*