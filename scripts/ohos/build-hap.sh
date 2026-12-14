#!/usr/bin/env bash
# TwinDesk 鸿蒙版 打包 + 本地签名。
#
# 路线：hvigor 编译打包（ArkTS + rawfile 原版 web 前端）→ 产出未签 hap
#       → hap-sign-tool sign-app（localSign）本地签名。
#
# 用法：
#   bash scripts/ohos/build-hap.sh            # 编译 + localSign 签名（默认）
#   bash scripts/ohos/build-hap.sh nosign     # 只编译，不签名
#
# 说明：localSign（issuer=pki_internal）能编译、能装模拟器，但装华为商用真机会
#       报 9568257。商用真机需 DevEco「自动签名」为包名 cn.shaliuxin.twindesk
#       生成 app_gallery 调试 Profile（见 README/记忆），生成后把本脚本 SIGN 段的
#       profile 换成该 .p7b、certpath 换成对应 .cer 即可（包名/UDID 已在 profile 内绑定）。
set -euo pipefail

MODE="${1:-sign}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEV_POSIX="${DEVECO_HOME:-/c/Program Files/Huawei/DevEco Studio}"
DEV_WIN="$(cygpath -w "$DEV_POSIX" 2>/dev/null || echo "$DEV_POSIX")"
export JAVA_HOME="${JAVA_HOME:-$DEV_WIN/jbr}"
export DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-$DEV_WIN/sdk}"
export PATH="$DEV_POSIX/tools/hvigor/bin:$DEV_POSIX/jbr/bin:$PATH"

SIGN_DIR="$ROOT/scripts/signing"
PW=12345678
JT="$DEV_WIN/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar"

cd "$ROOT"

# 清单 §17.5：公开仓库里 build-profile.json5 是占位符版；打包前从本地备份还原
# 真实签名材料（signing/build-profile.local.json5，已 gitignore，绝不入库）。
if [[ -f "$ROOT/signing/build-profile.local.json5" ]]; then
  cp "$ROOT/signing/build-profile.local.json5" "$ROOT/build-profile.json5"
  echo "==> 已从 signing/build-profile.local.json5 还原真实签名材料"
fi

echo "==> ohpm install"
( "$DEV_WIN/tools/ohpm/bin/ohpm.cmd" install --all 2>&1 || "$DEV_POSIX/tools/ohpm/bin/ohpm" install --all ) || true

echo "==> hvigorw assembleHap"
hvigorw assembleHap --mode module -p product=default --no-daemon

UNSIGNED="$ROOT/entry/build/default/outputs/default/entry-default-unsigned.hap"
SIGNED="$ROOT/entry/build/default/outputs/default/entry-default-signed.hap"
if [[ ! -f "$UNSIGNED" ]]; then
  # 兜底：找最新产物
  UNSIGNED="$(ls -t "$ROOT"/entry/build/default/outputs/default/*.hap 2>/dev/null | grep -v signed | head -1 || true)"
fi
if [[ -z "${UNSIGNED:-}" || ! -f "$UNSIGNED" ]]; then
  echo "未找到未签 hap，见上方 hvigorw 输出"; exit 1
fi
echo "UNSIGNED: $UNSIGNED"

# 清单 §17.5：hvigor 打包已完成（签名材料此时已消费），恢复占位符版，
# 避免真实证书路径/加密口令留在工作区被误提交上公网。
if git -C "$ROOT" rev-parse HEAD >/dev/null 2>&1; then
  git -C "$ROOT" checkout HEAD -- build-profile.json5 2>/dev/null || true
  echo "==> 已恢复 build-profile.json5 占位符版（真实材料在 signing/build-profile.local.json5）"
fi

if [[ "$MODE" != "sign" ]]; then
  echo "OK(nosign): $UNSIGNED"; exit 0
fi

echo "==> hap-sign-tool sign-app (localSign)"
java -jar "$JT" sign-app -mode localSign \
  -keyAlias app -keyPwd "$PW" \
  -appCertFile "$SIGN_DIR/app_chain.cer" \
  -profileFile "$SIGN_DIR/profile.p7b" \
  -profileSigned 1 \
  -inFile "$UNSIGNED" \
  -signAlg SHA256withECDSA \
  -keystoreFile "$SIGN_DIR/ks.p12" -keystorePwd "$PW" \
  -outFile "$SIGNED" \
  -compatibleVersion 12 \
  -signCode 1 -pwdInputMode 0 2>&1 | grep -Ei "success|error|Message" || true

if [[ -f "$SIGNED" ]]; then
  ls -lh "$SIGNED"
  echo "OK: $SIGNED"
else
  echo "签名失败，未产出 signed hap"; exit 1
fi
