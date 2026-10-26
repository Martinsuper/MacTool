#!/bin/bash
# Build, verify and install one app bundle; optionally use a fixed signing identity.
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-Debug}"
DERIVED_DATA="${MACTOOL_DERIVED_DATA:-./DerivedData}"
INSTALL_DIR="${MACTOOL_INSTALL_DIR:-/Applications}"
XCODEGEN="${XCODEGEN:-/tmp/xcodegen/bin/xcodegen}"
if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate --spec project.yml
else
  "$XCODEGEN" generate --spec project.yml
fi

# Set a valid development/distribution identity for stable permission recognition.
# Ad-hoc signing remains available for local previews; never silently select an
# unverified certificate or store a private signing identity in the repository.
SIGNING_IDENTITY="${MACTOOL_SIGNING_IDENTITY:--}"
SIGNING_TEAM="${MACTOOL_DEVELOPMENT_TEAM:-}"
if [ "$SIGNING_IDENTITY" != "-" ] && [ -z "$SIGNING_TEAM" ]; then
  SIGNING_TEAM="$(security find-certificate -c "$SIGNING_IDENTITY" -p | \
    openssl x509 -noout -subject -nameopt sep_multiline | \
    sed -n 's/^[[:space:]]*OU[[:space:]]*=[[:space:]]*//p')"
fi
BUILD_LOG="$(mktemp -t mactool-build)"
echo "==> Building $CONFIG (log: $BUILD_LOG)"
if ! xcodebuild -project MacTool.xcodeproj -scheme MacTool -configuration "$CONFIG" \
  -destination 'platform=macOS' -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$SIGNING_IDENTITY" DEVELOPMENT_TEAM="$SIGNING_TEAM" \
  CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES build > "$BUILD_LOG" 2>&1; then
  tail -80 "$BUILD_LOG"
  exit 1
fi

APP="$DERIVED_DATA/Build/Products/$CONFIG/MacTool.app"
codesign --verify --deep --strict "$APP"
mkdir -p "$INSTALL_DIR"
STAGING="$(mktemp -d "$INSTALL_DIR/.mactool-install.XXXXXX")"
trap 'rmdir "$STAGING" 2>/dev/null || true' EXIT
ditto "$APP" "$STAGING/MacTool.app"
# Keep the prior app recoverable; do not overlay a bundle with stale resources.
BACKUP="$(mktemp -d -t mactool-previous)"
pkill -x MacTool 2>/dev/null || true
if [ -d "$INSTALL_DIR/MacTool.app" ]; then
  mv "$INSTALL_DIR/MacTool.app" "$BACKUP/MacTool.app"
fi
if ! mv "$STAGING/MacTool.app" "$INSTALL_DIR/MacTool.app"; then
  if [ -d "$BACKUP/MacTool.app" ]; then
    mv "$BACKUP/MacTool.app" "$INSTALL_DIR/MacTool.app"
  fi
  exit 1
fi
open -a "$INSTALL_DIR/MacTool.app" --args --show-settings
echo "MacTool installed: $INSTALL_DIR/MacTool.app"
echo "Previous version, if present: $BACKUP"
