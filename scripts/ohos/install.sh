#!/usr/bin/env bash
# TwinDesk 鸿蒙版 —— 一键构建 + 装机 + 启动
#
# 前提（只需做一次）：
#   在 DevEco Studio 里打开本工程 → File → Project Structure → Signing Configs
#   → 勾选 "Automatically generate signature"（需已登录华为账号）→ Apply。
#   DevEco 会为 bundleName=cn.shaliuxin.twindesk 生成 app_gallery Profile
#   （落到 ~/.ohos/config/default_twindesk-hmos_*.cer/.p12/.p7b），并把 signingConfigs
#   写回 build-profile.json5。之后本脚本（或直接在 DevEco 点 Run）即可完成签名+装机。
#
# 用法：
#   bash scripts/ohos/install.sh          # 构建（含签名，若有 signingConfigs）+ 装机 + 启动
#   HDC=<hdc路径> bash scripts/ohos/install.sh   # 手动指定 hdc
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

# ---- 环境 ----
JAVA_HOME="${JAVA_HOME:-/c/Program Files/Huawei/DevEco Studio/jbr}"
[ -f "/c/Program Files/Huawei/DevEco Studio/jbr/bin/java.exe" ] \
  && JAVA_HOME="/c/Program Files/Huawei/DevEco Studio/jbr"
export JAVA_HOME
export PATH="$JAVA_HOME/bin:$PATH"
export DEVECO_SDK_HOME="$(cygpath -w '/c/Program Files/Huawei/DevEco Studio/sdk' 2>/dev/null || echo 'C:\Program Files\Huawei\DevEco Studio\sdk')"

HVIGOR="/c/Program Files/Huawei/DevEco Studio/tools/hvigor/bin/hvigorw.bat"
HDC="${HDC:-/c/Program Files/Huawei/DevEco Studio/sdk/default/openharmony/toolchains/hdc.exe}"

echo "== 设备 =="; "$HDC" list targets || true

# ---- 是否已有 twindesk 的 app_gallery Profile ----
CFG_DIR="$(cygpath -u "$HOME/.ohos/config" 2>/dev/null || echo "$HOME/.ohos/config")"
PROFILE="$(ls -1t "$CFG_DIR"/default_twindesk-hmos_*.p7b 2>/dev/null | head -1 || true)"
if [ -z "${PROFILE:-}" ]; then
  echo "⚠️  未找到 twindesk 的 app_gallery Profile（$CFG_DIR/default_twindesk-hmos_*.p7b）。"
  echo "    请先在 DevEco Studio 完成一次「自动签名」（见脚本头部说明），再重新运行本脚本，"
  echo "    或直接在 DevEco 中点击 Run（▶）。商用真机只认 app_gallery 签名的 HAP。"
fi

# ---- 构建（若 build-profile.json5 已含 signingConfigs，hvigor 会自动签名出 signed.hap）----
echo "== 构建 =="
"$HVIGOR" --mode module -p product=default assembleHap --no-daemon 2>&1 | tail -12

OUT="entry/build/default/outputs/default"
SIGNED="$OUT/entry-default-signed.hap"
UNSIGNED="$OUT/entry-default-unsigned.hap"
HAP="${SIGNED:-$UNSIGNED}"
[ -f "$SIGNED" ] && HAP="$SIGNED" || HAP="$UNSIGNED"
echo "产物: $HAP"

# ---- 装机 + 启动 ----
if [ -f "$HAP" ]; then
  echo "== 安装 =="
  "$HDC" install -r "$HAP" 2>&1 | tail -5 || true
  echo "== 启动 =="
  "$HDC" shell aa start -a EntryAbility -b cn.shaliuxin.twindesk 2>&1 | tail -5 || true
  echo "✅ 完成。若 install 报 9568257/9568263，说明仍缺 app_gallery Profile，按上面提示在 DevEco 自动签名后重试。"
fi
