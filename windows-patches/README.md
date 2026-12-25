# TwinDesk Windows 桌面端 3.4.1 补丁包

针对 **TwinDesk Windows 桌面安装版 3.4.1**（`C:\Program Files\TwinDesk\resources\app\`）的补丁集合。

## 使用

双击 `TwinDeskPatchSetup.exe` → UAC 点「是」→ 等待完成 → 按弹窗提示重启 TwinDesk。

安装包用 `--uac-admin` 内嵌 `requireAdministrator` 清单，双击即自动提权，无需任何中间命令。

## 补丁清单（4 组，全部幂等）

| # | 目标文件 | 内容 | 对应问题 |
|---|---|---|---|
| 1 | `windows\ui-phone.js` | 「显示手机屏幕」按钮走原生镜像 | #30 |
| 2 | `windows\mesh\ui-phone.js` | 同上（mesh UI） | #30 |
| 3 | `shared\ui-device-android.js` | 「显示屏幕」主按钮/快捷磁贴走原生镜像（3 处替换） | #30 |
| 4 | `windows\phoneview.js` | `openScreen()` 僵尸窗检查，破「镜像黑屏死循环」（3.4.1 已按上游重构后的 `openScreen` 重新提取补丁串） | 2026-12-14，2026-12-25 重提取 |

## 安全设计

- 幂等：已打过报 `ALREADY` 跳过，可重复执行；
- 替换要求模式**恰好命中 1 次**，否则拒绝写入并报 `PATTERN_MISMATCH`（防 TwinDesk 升级后错打）；
- 首次打某文件自动备份 `<文件名>.premirror.bak`（不覆盖最初原版）；
- 写回保持 UTF-8 无 BOM + LF（与上游一致）；
- 任何失败**不重启** TwinDesk；日志：`%LOCALAPPDATA%\TwinDeskPatchSetup.log`。

## 回滚

原版备份在 `originals/3.4.1/`（对应安装版内相对路径；`originals/3.3.4/` 为旧版存档），步骤见 `../docs/TwinDesk-回滚步骤-维护用.md`。回滚后再运行本 exe 会重新打补丁，不会丢失原版。

## 源码与重建

`src/` 内为补丁定义生成器与测试：

```bash
python gen_patcher.py            # 生成 patcher.py（补丁串 base64 内嵌；P4 读 phoneview.js.orig/patched-3.4.1）
python test_patch_offline.py     # 离线端到端测试（originals/3.4.1 原版→打补丁→md5 比对）
python -m PyInstaller --onefile --windowed --name TwinDeskPatchSetup --uac-admin patcher.py
```

> 提权开关是 `--uac-admin`（PyInstaller 6.22.3 窗口模式下 `--manifest` 不产出 `requireAdministrator`，详见 `../docs/TwinDesk-Patcher-打包与验证步骤.md`）。

TwinDesk 升级到新版本后若报 `PATTERN_MISMATCH`，那是保护机制在拒绝错打——需按新版本重新提取补丁串再打包。