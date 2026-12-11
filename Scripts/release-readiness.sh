#!/bin/bash
# Read-only production readiness check. Reads secret NAMES, never their values.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
./Scripts/verify-release-version.sh

REPOSITORY="${1:-Martinsuper/MacTool}"
command -v gh >/dev/null || { echo '缺少 GitHub CLI，无法检查 production 配置。' >&2; exit 1; }
names="$(gh secret list --repo "$REPOSITORY" --env production --json name --jq '.[].name')"
missing=0
for name in MACTOOL_CERTIFICATE_B64 MACTOOL_CERTIFICATE_PASSWORD MACTOOL_NOTARY_KEY_B64 MACTOOL_NOTARY_KEY_ID MACTOOL_NOTARY_ISSUER; do
  if printf '%s\n' "$names" | /usr/bin/grep -qx "$name"; then
    echo "已配置：$name"
  else
    echo "缺少：$name"
    missing=$((missing + 1))
  fi
done
# 插件发布者签名密钥对为可选项：配置后打包签名 + 宿主强制 release 验签；
# 未配置时插件未签名、宿主开发模式（见 PackageSigning 与生成脚本）。
for name in MACTOOL_PLUGIN_SIGNING_KEY_HEX MACTOOL_PLUGIN_PUBLIC_KEY_HEX; do
  if printf '%s\n' "$names" | /usr/bin/grep -qx "$name"; then
    echo "已配置（可选）：$name"
  else
    echo "未配置（可选）：$name —— 插件包将未签名，宿主保持开发模式"
  fi
done
if [ "$missing" -ne 0 ]; then
  echo "正式发布尚不可用：请在仓库 Settings → Environments → production 中配置以上 ${missing} 项。" >&2
  exit 1
fi
echo 'production 密钥名称检查通过；证书有效性和公证权限仍由发布流水线验证。'
