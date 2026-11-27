#!/bin/bash
# Finalize a distribution copy: sign Mach-O files, nested bundles, then the app.
set -euo pipefail
APP="${1:?Usage: sign-release.sh /path/to/MacTool.app}"
[ -d "$APP/Contents" ] || { echo "Not an app bundle: $APP" >&2; exit 1; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# 签名前先核对版本一致性：App bundle 版本 == project.yml MARKETING_VERSION，
# 且 HEAD 上的 tag（如有）与之匹配。正式发布（MACTOOL_REQUIRE_RELEASE_TAG=1）
# 要求 HEAD 必须位于 v<版本号> tag 上。
if [ "${MACTOOL_REQUIRE_RELEASE_TAG:-0}" = 1 ]; then
  "$ROOT/Scripts/verify-release-version.sh" --app "$APP" --require-tag
else
  "$ROOT/Scripts/verify-release-version.sh" --app "$APP"
fi

IDENTITY="${MACTOOL_SIGNING_IDENTITY:--}"
# Release 构建启用 Hardened Runtime（project.yml），签名参数必须保持一致，
# 否则重签名会抹掉 runtime 标记。
SIGN_ARGS=(--force --sign "$IDENTITY" --options runtime)
if [ "$IDENTITY" = - ]; then
  SIGN_ARGS+=(--timestamp=none)
else
  SIGN_ARGS+=(--timestamp)
  if [ -n "${MACTOOL_SIGNING_KEYCHAIN:-}" ]; then
    SIGN_ARGS+=(--keychain "$MACTOOL_SIGNING_KEYCHAIN")
  fi
fi

sign() {
  codesign "${SIGN_ARGS[@]}" --preserve-metadata=identifier,entitlements "$1"
  if [ "$IDENTITY" != - ] && codesign -d --entitlements :- "$1" 2>/dev/null \
      | /usr/bin/grep -q '<key>com.apple.security.get-task-allow</key>'; then
    echo "Release code contains a debug entitlement: $1" >&2
    exit 1
  fi
}

xattr -cr "$APP"
while IFS= read -r -d '' file_path; do
  if /usr/bin/file -b "$file_path" | /usr/bin/grep -q 'Mach-O'; then
    sign "$file_path"
  fi
done < <(find "$APP/Contents" -type f -print0)
while IFS= read -r -d '' bundle; do
  sign "$bundle"
done < <(find "$APP/Contents" -depth -type d \( -name '*.framework' -o -name '*.app' -o -name '*.xpc' -o -name '*.appex' -o -name '*.bundle' \) -print0)
sign "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

# 签名结果必须带 Hardened Runtime 标记，与 Release 构建配置一致。
SIGNATURE="$(codesign --display --verbose=4 "$APP" 2>&1)"
case "$SIGNATURE" in
  *runtime*) ;;
  *)
    echo "签名缺少 Hardened Runtime 标记（--options runtime）：$APP" >&2
    exit 1
    ;;
esac
