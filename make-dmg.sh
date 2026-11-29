#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
PRODUCTION=false
case "${1:-}" in
  --production) PRODUCTION=true; shift ;;
  '') ;;
  *) echo "Usage: $0 [--production]" >&2; exit 2 ;;
esac
[ "$#" -eq 0 ] || { echo "Usage: $0 [--production]" >&2; exit 2; }

if "$PRODUCTION"; then
  : "${MACTOOL_SIGNING_IDENTITY:?Set a Developer ID Application identity}"
  [ "$MACTOOL_SIGNING_IDENTITY" != - ] || { echo "A Developer ID Application identity is required" >&2; exit 1; }
  if [ -n "${MACTOOL_NOTARY_PROFILE:-}" ]; then
    NOTARY_ARGS=(--keychain-profile "$MACTOOL_NOTARY_PROFILE")
  else
    NOTARY_ARGS=(--key "${MACTOOL_NOTARY_KEY:?}" --key-id "${MACTOOL_NOTARY_KEY_ID:?}" --issuer "${MACTOOL_NOTARY_ISSUER:?}")
  fi
else
  export MACTOOL_SIGNING_IDENTITY=-
fi

APP_PATH="${MACTOOL_APP_PATH:-./DerivedDataRelease/Build/Products/Release/MacTool.app}"
[ -d "$APP_PATH" ] || { echo "找不到 Release App: $APP_PATH" >&2; exit 1; }
codesign --verify --deep --strict "$APP_PATH"
lipo "$APP_PATH/Contents/MacOS/MacTool" -verify_arch arm64 x86_64
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist")"
DMG_NAME="MacTool-${VERSION}.dmg"
ZIP_NAME="MacTool-${VERSION}.zip"
SUMS_NAME="MacTool-${VERSION}-SHA256SUMS.txt"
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

ditto -c -k --sequesterRsrc --keepParent "$APP" "$WORK/$ZIP_NAME"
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
