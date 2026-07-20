#!/bin/bash
# MacTool build & run helper.
# Regenerates the Xcode project from project.yml, builds, and launches.
set -e

cd "$(dirname "$0")"

XCODEGEN="${XCODEGEN:-/tmp/xcodegen/bin/xcodegen}"
CONFIG="${1:-Debug}"

echo "==> Generating Xcode project from project.yml"
if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate --spec project.yml
else
  "$XCODEGEN" generate --spec project.yml
fi

echo "==> Building ($CONFIG)"
xcodebuild -project MacTool.xcodeproj -scheme MacTool -configuration "$CONFIG" \
  -destination 'platform=macOS' -derivedDataPath ./DerivedData build \
  | grep -E "error:|warning: [^C]|BUILD" | grep -v "CoreSimulator\|iOSSimulator" || true

APP="./DerivedData/Build/Products/$CONFIG/MacTool.app"
if [ -d "$APP" ]; then
  echo "==> Launching $APP"
  pkill -x MacTool 2>/dev/null || true
  sleep 1
  open "$APP"
  echo "MacTool launched. Look for its icon in the menu bar."
else
  echo "Build product not found at $APP"
  exit 1
fi
