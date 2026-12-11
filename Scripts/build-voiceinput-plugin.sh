#!/usr/bin/env bash
# Build the VoiceInput plugin (Plugins/VoiceInput): the Swift plugin app,
# packaged as an installable .mactool-plugin directory + zip.
#
# Outputs in dist/voiceinput-plugin/ (override with --output):
#   voiceinput.mactool-plugin/ and voiceinput.mactool-plugin.zip
# Default is a Release universal build; --debug builds arm64 only for
# fast local verification.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="Release"
ARCHS="arm64 x86_64"
PKG_ARCH="macos-universal"
OUTPUT="$ROOT/dist/voiceinput-plugin"
DERIVED="${MACTOOL_VOICEINPUT_DERIVED_DATA:-$ROOT/build/VoiceInputPlugin}"
while [ $# -gt 0 ]; do
  case "$1" in
    --debug) CONFIG="Debug"; ARCHS="arm64"; PKG_ARCH="macos-arm64"; shift ;;
    --release) CONFIG="Release"; ARCHS="arm64 x86_64"; PKG_ARCH="macos-universal"; shift ;;
    --output) OUTPUT="$2"; shift 2 ;;
    *) echo "Usage: $0 [--debug|--release] [--output directory]" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
cd "$ROOT"
xcodegen generate
xcodebuild -project MacTool.xcodeproj -scheme VoiceInputPlugin -configuration "$CONFIG" \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  ONLY_ACTIVE_ARCH=NO "ARCHS=$ARCHS" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES build > "$OUTPUT/build.log" 2>&1
xcodebuild -project MacTool.xcodeproj -scheme MacToolPluginTool -configuration "$CONFIG" \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  ONLY_ACTIVE_ARCH=NO "ARCHS=$ARCHS" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES build >> "$OUTPUT/build.log" 2>&1
TOOL="$DERIVED/Build/Products/$CONFIG/MacToolPluginTool.app/Contents/MacOS/MacToolPluginTool"

PRODUCT="VoiceInputPlugin"
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
source="$STAGING/voiceinput"
destination="$OUTPUT/voiceinput.mactool-plugin"
if [ -e "$destination" ]; then
  echo "Output already exists; choose a new --output directory: ${destination}" >&2
  exit 2
fi
mkdir -p "$source"
app="$DERIVED/Build/Products/$CONFIG/$PRODUCT.app"
ditto "$app" "$source/$PRODUCT.app"
"$app/Contents/MacOS/$PRODUCT" --print-manifest > "$source/manifest.json"
"$TOOL" validate "$source"
lipo "$app/Contents/MacOS/$PRODUCT" -verify_arch arm64
if [ "$PKG_ARCH" = "macos-universal" ]; then
  lipo "$app/Contents/MacOS/$PRODUCT" -verify_arch x86_64
fi
"$TOOL" package "$source" "$destination" --arch "$PKG_ARCH"
"$TOOL" verify "$destination"
ditto -c -k --keepParent "$destination" "$OUTPUT/voiceinput.mactool-plugin.zip"
echo "Ready: $destination"
echo "Ready: $OUTPUT/voiceinput.mactool-plugin.zip"
