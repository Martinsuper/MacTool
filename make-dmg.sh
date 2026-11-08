#!/bin/bash
# Package a finalized ad-hoc signed distribution copy, then verify the DMG copy.
set -euo pipefail
cd "$(dirname "$0")"
APP_PATH="${MACTOOL_APP_PATH:-./DerivedDataRelease/Build/Products/Release/MacTool.app}"
APP_NAME="MacTool"
if [ ! -d "$APP_PATH" ]; then
  echo "找不到 $APP_PATH，请先构建 Release 版。" >&2
  exit 1
fi
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
# The distribution is a universal binary (Apple Silicon + Intel);
# fail before packaging if either architecture is missing.
ARCHS_FOUND="$(lipo -archs "$APP_PATH/Contents/MacOS/$APP_NAME")"
for arch in arm64 x86_64; do
  case "$ARCHS_FOUND" in
    *"$arch"*) ;;
    *) echo "缺少 $arch 架构（实际：${ARCHS_FOUND}），请用 ARCHS=\"arm64 x86_64\" 重新构建。" >&2; exit 1 ;;
  esac
done
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist")"
DMG_NAME="${APP_NAME}-${VERSION}.dmg"
ZIP_NAME="${APP_NAME}-${VERSION}.zip"
SUMS_NAME="${APP_NAME}-${VERSION}-SHA256SUMS.txt"
WORK="$(mktemp -d)"
MOUNT="$WORK/mount"
MOUNTED=false
cleanup() {
  if [ "$MOUNTED" = true ]; then hdiutil detach "$MOUNT" >/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$WORK/staging" "$MOUNT" "$WORK/unpacked"
ditto "$APP_PATH" "$WORK/staging/$APP_NAME.app"
./Scripts/sign-release.sh "$WORK/staging/$APP_NAME.app"
ln -s /Applications "$WORK/staging/Applications"
cp docs/INSTALL.txt "$WORK/staging/安装说明.txt"
hdiutil create -volname "$APP_NAME $VERSION" -srcfolder "$WORK/staging" -ov -format UDZO "$WORK/$DMG_NAME"
hdiutil verify "$WORK/$DMG_NAME"
hdiutil attach "$WORK/$DMG_NAME" -readonly -nobrowse -mountpoint "$MOUNT"
MOUNTED=true
# Verify the bytes actually distributed, rather than just the build directory.
codesign --verify --deep --strict --verbose=2 "$MOUNT/$APP_NAME.app"
hdiutil detach "$MOUNT"
MOUNTED=false
ditto -c -k --sequesterRsrc --keepParent "$WORK/staging/$APP_NAME.app" "$WORK/$ZIP_NAME"
ditto -x -k "$WORK/$ZIP_NAME" "$WORK/unpacked"
codesign --verify --deep --strict --verbose=2 "$WORK/unpacked/$APP_NAME.app"
# Publish artifacts only after both round trips pass.
mv -f "$WORK/$DMG_NAME" "$DMG_NAME"
mv -f "$WORK/$ZIP_NAME" "$ZIP_NAME"
shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > "$SUMS_NAME"
echo "完成：${DMG_NAME}、${ZIP_NAME}、${SUMS_NAME}"
