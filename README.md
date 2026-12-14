# TwinDesk 鸿蒙移植版

TwinDesk 桌面版 **3.3.4** 的 HarmonyOS NEXT 移植。上游为 TwinDesk Windows 桌面安装版（Electron），本仓库是其鸿蒙客户端（ArkTS 宿主 + rawfile 原版 web 前端）及配套的 Windows 桌面端补丁。

| 项 | 值 |
|---|---|
| bundleName | `cn.shaliuxin.twindesk`（项目专属，不复用其他项目包名） |
| versionName / versionCode | `3.3.4` / `30304`（跟随上游，机械映射 major×10000+minor×100+patch） |
| 应用显示名 | TwinDesk（与上游一致，不加后缀） |
| 测试真机 | HPR-W72（HarmonyOS NEXT，deviceType=2in1，屏幕 2472×1608） |
| 构建环境 | DevEco Studio 5.0.0(12) SDK + hvigorw + hap-sign-tool |

## 目录结构

```
├── AppScope/ entry/          # 鸿蒙工程（ArkTS 宿主；rawfile/ 内为原版 web 前端）
├── scripts/ohos/build-hap.sh # 打包脚本（自动处理签名占位符还原，见下）
├── signing/                  # 本地签名材料（gitignore，绝不入库）
├── hap/                      # 交付 HAP（真机验证过的签名版 + 未签名版）
├── windows-patches/           # Windows 桌面端 3.3.4 补丁（自动提权安装包 + 源码 + 原版备份）
└── docs/                     # 根因分析 / 打包步骤 / 回滚步骤文档
```

## 构建

```bash
bash scripts/ohos/build-hap.sh          # 编译 + 本地签名
bash scripts/ohos/build-hap.sh nosign  # 只编译
```

**签名说明（清单 §17.5 约定）**：公开仓库里的 `build-profile.json5` 是**占位符版**；真实证书路径与加密口令存于 `signing/build-profile.local.json5`（已 gitignore）。`build-hap.sh` 打包前自动用本地备份覆盖、打包后恢复占位符，真实材料不会上公网。

能装华为商用真机的只有 DevEco「自动签名」按包名 `cn.shaliuxin.twindesk` 生成的 **app_gallery** 调试 Profile（绑定设备 UDID）；`localSign`（issuer=pki_internal）仅可装模拟器，装商用机报 `9568257`。

## HAP 交付

- `hap/TwinDesk-3.3.4-signed.hap` —— 签名版，真机 HPR-W72 全量功能验证通过（文件收发、镜像、自愈）。
- `hap/TwinDesk-3.3.4-unsigned.hap` —— hvigor 原始未签名产物。

安装：`hdc install -r -d <hap>`（versionCode 变小时 `-d` 可覆盖安装并保留沙箱数据）。

## Windows 桌面端补丁

见 `windows-patches/`（`TwinDeskPatchSetup.exe` 双击自动提权打补丁，含 4 组补丁、原版备份与回滚文档）。

## 文档索引

| 文档 | 内容 |
|---|---|
| `docs/TwinDesk-镜像黑屏死循环-根因与修复.md` | PC 镜像窗黑屏死循环的三段因果链、证据、修复 |
| `docs/TwinDesk-Patcher-打包与验证步骤.md` | 补丁打包成自动提权 exe 的完整步骤与验证 |
| `docs/TwinDesk-回滚步骤-维护用.md` | 四个补丁文件的回滚源、命令与验证 |