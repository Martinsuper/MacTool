#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

usage() {
  /bin/cat <<'EOF'
用法: ./make-dmg.sh [--ad-hoc | --production] [--dry-run]
  --ad-hoc      免证书临时签名，产物标记 ad-hoc，不经过 Apple 公证
  --production  使用 Developer ID 签名并公证，产出可分发的 DMG/ZIP
  --dry-run     只执行发布前校验（tag/版本/签名环境），不打包
EOF
}

PRODUCTION=false
AD_HOC=false
DRY_RUN=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --ad-hoc) AD_HOC=true ;;
    --production) PRODUCTION=true ;;
    --dry-run) DRY_RUN=true ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

if "$PRODUCTION" && "$AD_HOC"; then
  echo "--production 与 --ad-hoc 不能同时使用。" >&2
  exit 2
fi

# 打包前先把 tag 与版本号对齐，避免带着错误版本号构建、签名和发布。
if "$PRODUCTION"; then
  ./Scripts/verify-release-version.sh --require-tag
else
  ./Scripts/verify-release-version.sh
fi

if "$PRODUCTION"; then
  : "${MACTOOL_SIGNING_IDENTITY:?Set a Developer ID Application identity}"
  [ "$MACTOOL_SIGNING_IDENTITY" != - ] || { echo "A Developer ID Application identity is required" >&2; exit 1; }
  if [ -n "${MACTOOL_NOTARY_PROFILE:-}" ]; then
    NOTARY_ARGS=(--keychain-profile "$MACTOOL_NOTARY_PROFILE")
  else
    NOTARY_ARGS=(--key "${MACTOOL_NOTARY_KEY:?}" --key-id "${MACTOOL_NOTARY_KEY_ID:?}" --issuer "${MACTOOL_NOTARY_ISSUER:?}")
  fi
  # 传给 sign-release.sh：正式发布同样要求 HEAD 位于对应版本 tag 上。
  export MACTOOL_REQUIRE_RELEASE_TAG=1
else
  export MACTOOL_SIGNING_IDENTITY=-
fi

if "$DRY_RUN"; then
  echo "dry-run：发布前校验通过，未执行打包。"
  exit 0
fi

APP_PATH="${MACTOOL_APP_PATH:-./DerivedDataRelease/Build/Products/Release/MacTool.app}"
[ -d "$APP_PATH" ] || { echo "找不到 Release App: $APP_PATH" >&2; exit 1; }
codesign --verify --deep --strict "$APP_PATH"
architectures="$(lipo -archs "$APP_PATH/Contents/MacOS/MacTool")"
for required_arch in arm64 x86_64; do
  case " $architectures " in
    *" $required_arch "*) ;;
    *) echo "Release App 缺少架构：${required_arch}（已有：${architectures}）" >&2; exit 1 ;;
  esac
done
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist")"
ARTIFACT_VERSION="$VERSION"
if "$AD_HOC"; then ARTIFACT_VERSION="${VERSION}-ad-hoc"; fi
DMG_NAME="MacTool-${ARTIFACT_VERSION}.dmg"
ZIP_NAME="MacTool-${ARTIFACT_VERSION}.zip"
SUMS_NAME="MacTool-${ARTIFACT_VERSION}-SHA256SUMS.txt"
WORK="$(mktemp -d)"
MOUNT="$WORK/mount"
APP="$WORK/staging/MacTool.app"
MOUNTED=false

cleanup() {
  if "$MOUNTED"; then hdiutil detach "$MOUNT" >/dev/null || return; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

notarize() {
  local artifact="$1" response="$WORK/notary.json" request_id
  if xcrun notarytool submit "$artifact" "${NOTARY_ARGS[@]}" --wait --output-format json > "$response" \
      && [ "$(/usr/bin/plutil -extract status raw "$response")" = Accepted ]; then
    return
  fi
  cat "$response" >&2
  if request_id="$(/usr/bin/plutil -extract id raw "$response" 2>/dev/null)"; then
    xcrun notarytool log "$request_id" "${NOTARY_ARGS[@]}" >&2 || true
  fi
  return 1
}

mkdir -p "$WORK/staging" "$MOUNT" "$WORK/unpacked"
ditto "$APP_PATH" "$APP"
./Scripts/sign-release.sh "$APP"
ln -s /Applications "$WORK/staging/Applications"
if "$PRODUCTION"; then
  codesign -dvv "$APP" 2>&1 | /usr/bin/grep '^Authority=Developer ID Application:'
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$WORK/notarization.zip"
  notarize "$WORK/notarization.zip"
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  cp docs/INSTALL.txt "$WORK/staging/安装说明.txt"
elif "$AD_HOC"; then
  cp docs/INSTALL-AD-HOC.txt "$WORK/staging/安装说明.txt"
else
  printf 'MacTool 本地测试包\n\n此包使用临时签名，供开发验证。\n' > "$WORK/staging/安装说明.txt"
fi

hdiutil create -volname "MacTool $VERSION" -srcfolder "$WORK/staging" -format UDZO "$WORK/$DMG_NAME"
if "$PRODUCTION"; then
  DMG_SIGN_ARGS=(--sign "$MACTOOL_SIGNING_IDENTITY" --timestamp)
  if [ -n "${MACTOOL_SIGNING_KEYCHAIN:-}" ]; then
    DMG_SIGN_ARGS+=(--keychain "$MACTOOL_SIGNING_KEYCHAIN")
  fi
  codesign "${DMG_SIGN_ARGS[@]}" "$WORK/$DMG_NAME"
  notarize "$WORK/$DMG_NAME"
  xcrun stapler staple "$WORK/$DMG_NAME"
  xcrun stapler validate "$WORK/$DMG_NAME"
  spctl --assess --type open --context context:primary-signature "$WORK/$DMG_NAME"
fi
hdiutil verify "$WORK/$DMG_NAME"
hdiutil attach "$WORK/$DMG_NAME" -readonly -nobrowse -mountpoint "$MOUNT"
MOUNTED=true
codesign --verify --deep --strict --verbose=2 "$MOUNT/MacTool.app"
hdiutil detach "$MOUNT"
MOUNTED=false

if "$AD_HOC"; then
  mkdir -p "$WORK/zip-staging"
  ditto "$APP" "$WORK/zip-staging/MacTool.app"
  cp docs/INSTALL-AD-HOC.txt "$WORK/zip-staging/INSTALL-AD-HOC.txt"
  ditto -c -k --sequesterRsrc "$WORK/zip-staging" "$WORK/$ZIP_NAME"
else
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$WORK/$ZIP_NAME"
fi
ditto -x -k "$WORK/$ZIP_NAME" "$WORK/unpacked"
codesign --verify --deep --strict --verbose=2 "$WORK/unpacked/MacTool.app"
if "$PRODUCTION"; then
  xcrun stapler validate "$WORK/unpacked/MacTool.app"
  spctl --assess --type execute "$WORK/unpacked/MacTool.app"
fi

mv -f "$WORK/$DMG_NAME" "$DMG_NAME"
mv -f "$WORK/$ZIP_NAME" "$ZIP_NAME"
shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > "$SUMS_NAME"
printf '完成：%s、%s、%s\n' "$DMG_NAME" "$ZIP_NAME" "$SUMS_NAME"
