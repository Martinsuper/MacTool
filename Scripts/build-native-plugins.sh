#!/usr/bin/env bash
# Build four standalone native plugin apps and verified installable directories.
# The MacTool host app is deliberately not included in any plugin package.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="Release"
OUTPUT="$ROOT/dist/native-plugins"
DERIVED="${MACTOOL_PLUGIN_DERIVED_DATA:-$ROOT/build/NativePlugins}"
while [ $# -gt 0 ]; do
  case "$1" in
    --debug) CONFIG="Debug"; shift ;;
    --release) CONFIG="Release"; shift ;;
    --output) OUTPUT="$2"; shift 2 ;;
    *) echo "Usage: $0 [--debug|--release] [--output directory]" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
cd "$ROOT"
xcodegen generate
xcodebuild -project MacTool.xcodeproj -scheme NativePlugins -configuration "$CONFIG" \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  ONLY_ACTIVE_ARCH=NO 'ARCHS=arm64 x86_64' CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES build > "$OUTPUT/build.log" 2>&1
TOOL="$DERIVED/Build/Products/$CONFIG/MacToolPluginTool.app/Contents/MacOS/MacToolPluginTool"
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
while read -r kind product; do
  source="$STAGING/$kind"
  destination="$OUTPUT/$kind.mactool-plugin"
  if [ -e "$destination" ]; then
    echo "Output already exists; choose a new --output directory: $destination" >&2
    exit 2
  fi
  mkdir -p "$source"
  app="$DERIVED/Build/Products/$CONFIG/$product.app"
  ditto "$app" "$source/$product.app"
  "$app/Contents/MacOS/$product" --print-manifest > "$source/manifest.json"
  "$TOOL" validate "$source"
  lipo "$app/Contents/MacOS/$product" -verify_arch arm64
  lipo "$app/Contents/MacOS/$product" -verify_arch x86_64
  "$TOOL" package "$source" "$destination" --arch macos-universal
  "$TOOL" verify "$destination"
  ditto -c -k --keepParent "$destination" "$OUTPUT/$kind.mactool-plugin.zip"
  echo "Ready: $destination"
done <<'PLUGINS'
clipboard MacToolClipboardPlugin
screenshot MacToolScreenshotPlugin
launcher MacToolLauncherPlugin
scroll MacToolInputPlugin
PLUGINS
