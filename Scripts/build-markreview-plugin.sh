#!/usr/bin/env bash
# Build the MarkReview plugin (Plugins/MarkReview): first the frontend
# (vite build -> Plugins/MarkReview/Web/dist, bundled as a folder resource),
# then the Swift plugin app, packaged as an installable .mactool-plugin
# directory + zip. Structure mirrors Scripts/build-voiceinput-plugin.sh
# with the frontend step prepended.
#
# Outputs in dist/markreview-plugin/ (override with --output):
#   markreview.mactool-plugin/ and markreview.mactool-plugin.zip
# Default is a Release universal build; --debug builds arm64 only for
# fast local verification.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="Release"
ARCHS="arm64 x86_64"
PKG_ARCH="macos-universal"
OUTPUT="$ROOT/dist/markreview-plugin"
DERIVED="${MACTOOL_MARKREVIEW_DERIVED_DATA:-$ROOT/build/MarkReviewPlugin}"
while [ $# -gt 0 ]; do
  case "$1" in
    --debug) CONFIG="Debug"; ARCHS="arm64"; PKG_ARCH="macos-arm64"; shift ;;
    --release) CONFIG="Release"; ARCHS="arm64 x86_64"; PKG_ARCH="macos-universal"; shift ;;
    --output)
      if [ -z "${2:-}" ]; then
        echo "error: --output 需要目录参数" >&2
        exit 2
      fi
      OUTPUT="$2"; shift 2 ;;
    *) echo "Usage: $0 [--debug|--release] [--output directory]" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
# 输出目标前置检查（失败时机前移，避免整轮构建后才发现，m17）。
if [ -e "$OUTPUT/markreview.mactool-plugin" ]; then
  echo "Output already exists; choose a new --output directory: $OUTPUT/markreview.mactool-plugin" >&2
  exit 2
fi

# --- Frontend (Plugins/MarkReview/Web): vite build -> dist/ ----------------
WEB_DIR="$ROOT/Plugins/MarkReview/Web"
if [ ! -f "$WEB_DIR/package.json" ]; then
  echo "error: missing $WEB_DIR/package.json (frontend sources not transplanted)" >&2
  exit 1
fi
cd "$WEB_DIR"
# 总是干净安装（lockfile 漂移时在此失败，避免用旧依赖静默构建，m17）。
npm ci
npm run build
cd "$ROOT"

# --- Swift plugin app + plugin tool ----------------------------------------
xcodegen generate
if ! xcodebuild -project MacTool.xcodeproj -scheme MacToolMarkReviewPlugin -configuration "$CONFIG" \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  ONLY_ACTIVE_ARCH=NO "ARCHS=$ARCHS" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES build > "$OUTPUT/build.log" 2>&1; then
  echo "error: MacToolMarkReviewPlugin build failed; last log lines:" >&2
  tail -30 "$OUTPUT/build.log" >&2
  exit 1
fi
if ! xcodebuild -project MacTool.xcodeproj -scheme MacToolPluginTool -configuration "$CONFIG" \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  ONLY_ACTIVE_ARCH=NO "ARCHS=$ARCHS" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES build >> "$OUTPUT/build.log" 2>&1; then
  echo "error: MacToolPluginTool build failed; last log lines:" >&2
  tail -30 "$OUTPUT/build.log" >&2
  exit 1
fi
TOOL="$DERIVED/Build/Products/$CONFIG/MacToolPluginTool.app/Contents/MacOS/MacToolPluginTool"

PRODUCT="MacToolMarkReviewPlugin"
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
source="$STAGING/markreview"
destination="$OUTPUT/markreview.mactool-plugin"
mkdir -p "$source"
app="$DERIVED/Build/Products/$CONFIG/$PRODUCT.app"
ditto "$app" "$source/$PRODUCT.app"
codesign --verify --deep "$source/$PRODUCT.app"
"$app/Contents/MacOS/$PRODUCT" --print-manifest > "$source/manifest.json"
"$TOOL" validate "$source"
lipo "$app/Contents/MacOS/$PRODUCT" -verify_arch arm64
if [ "$PKG_ARCH" = "macos-universal" ]; then
  lipo "$app/Contents/MacOS/$PRODUCT" -verify_arch x86_64
fi
"$TOOL" package "$source" "$destination" --arch "$PKG_ARCH"
"$TOOL" verify "$destination"
ditto -c -k --keepParent "$destination" "$OUTPUT/markreview.mactool-plugin.zip"
echo "Ready: $destination"
echo "Ready: $OUTPUT/markreview.mactool-plugin.zip"
