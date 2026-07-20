#!/bin/bash
# 把 Release 版 MacTool.app 打包成拖拽式安装 .dmg。
# 假设已经构建并签名好 Release app(见 build-and-run.sh / 手动 codesign)。
set -euo pipefail

cd "$(dirname "$0")"

APP_PATH="./DerivedDataRelease/Build/Products/Release/MacTool.app"
APP_NAME="MacTool"
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PATH/Contents/Info.plist")"
DMG_NAME="${APP_NAME}-${VERSION}.dmg"
STAGING="$(mktemp -d)"
VOL_NAME="${APP_NAME} ${VERSION}"

if [ ! -d "$APP_PATH" ]; then
  echo "找不到 $APP_PATH,请先构建 Release 版。" >&2
  exit 1
fi

echo "==> 准备 DMG 内容(临时目录 $STAGING)"
cp -R "$APP_PATH" "$STAGING/"
ln -s /Applications "$STAGING/Applications"

echo "==> 生成 $DMG_NAME"
rm -f "$DMG_NAME"
hdiutil create \
  -volname "$VOL_NAME" \
  -srcfolder "$STAGING" \
  -ov \
  -format UDZO \
  "$DMG_NAME"

rm -rf "$STAGING"

echo "==> 完成: $(pwd)/$DMG_NAME"
ls -lh "$DMG_NAME"
