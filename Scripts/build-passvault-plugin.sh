#!/usr/bin/env bash
# Build the PassVault plugin: Rust core (pv-ffi staticlib + pwb helper)
# for arm64 + x86_64, then the Swift plugin app, packaged as an
# installable .mactool-plugin directory + zip.
#
# Outputs in dist/passvault-plugin/ (override with --output):
#   passvault.mactool-plugin/ and passvault.mactool-plugin.zip
# The Rust build needs both Apple targets; on this machine the default
# `rustc` may be Homebrew's (single-arch sysroot), so a rustup stable
# toolchain cargo is preferred when present. Override the passvault
# checkout with PASSVAULT_DIR.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASSVAULT_DIR="${PASSVAULT_DIR:-$ROOT/../passvault}"
CONFIG="Release"
OUTPUT="$ROOT/dist/passvault-plugin"
DERIVED="${MACTOOL_PASSVAULT_DERIVED_DATA:-$ROOT/build/PassVaultPlugin}"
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

# --- Rust core ------------------------------------------------------------
LIB_DIR="$ROOT/Plugins/PassVault/Lib"
mkdir -p "$LIB_DIR"
CARGO_PROFILE="release"
if [ "$CONFIG" = "Debug" ]; then CARGO_PROFILE="debug"; fi
cd "$PASSVAULT_DIR"
RUSTUP_STABLE_BIN=""
for d in "$HOME"/.rustup/toolchains/stable-*/bin; do
  if [ -x "$d/cargo" ]; then RUSTUP_STABLE_BIN="$d"; break; fi
done
if [ -n "$RUSTUP_STABLE_BIN" ] && command -v rustup >/dev/null 2>&1; then
  rustup target add aarch64-apple-darwin x86_64-apple-darwin >/dev/null 2>&1 || true
  export PATH="$RUSTUP_STABLE_BIN:$PATH"
fi
# 与 MacTool 宿主一致的最低系统版本；不固定时 Rust/C 对象会按本机
# SDK 标记更高的 minos，导致低版本系统上无法加载。
for target in aarch64-apple-darwin x86_64-apple-darwin; do
  MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --profile "$CARGO_PROFILE" -p pv-ffi -p pv-pwb --target "$target"
done
lipo -create \
  "$PASSVAULT_DIR/target/aarch64-apple-darwin/$CARGO_PROFILE/libpv_ffi.a" \
  "$PASSVAULT_DIR/target/x86_64-apple-darwin/$CARGO_PROFILE/libpv_ffi.a" \
  -output "$LIB_DIR/libpv_ffi.a"
lipo -create \
  "$PASSVAULT_DIR/target/aarch64-apple-darwin/$CARGO_PROFILE/pwb" \
  "$PASSVAULT_DIR/target/x86_64-apple-darwin/$CARGO_PROFILE/pwb" \
  -output "$LIB_DIR/pwb"
chmod +x "$LIB_DIR/pwb"
cd "$ROOT"

# --- Swift plugin app + plugin tool ----------------------------------------
xcodegen generate
xcodebuild -project MacTool.xcodeproj -scheme MacToolPassVaultPlugin -configuration "$CONFIG" \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  ONLY_ACTIVE_ARCH=NO 'ARCHS=arm64 x86_64' CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES build > "$OUTPUT/build.log" 2>&1
xcodebuild -project MacTool.xcodeproj -scheme MacToolPluginTool -configuration "$CONFIG" \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  ONLY_ACTIVE_ARCH=NO 'ARCHS=arm64 x86_64' CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES build >> "$OUTPUT/build.log" 2>&1
TOOL="$DERIVED/Build/Products/$CONFIG/MacToolPluginTool.app/Contents/MacOS/MacToolPluginTool"

PRODUCT="MacToolPassVaultPlugin"
STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
source="$STAGING/passvault"
destination="$OUTPUT/passvault.mactool-plugin"
if [ -e "$destination" ]; then
  echo "Output already exists; choose a new --output directory: $destination" >&2
  exit 2
fi
mkdir -p "$source"
app="$DERIVED/Build/Products/$CONFIG/$PRODUCT.app"
ditto "$app" "$source/$PRODUCT.app"
"$app/Contents/MacOS/$PRODUCT" --print-manifest > "$source/manifest.json"
"$TOOL" validate "$source"
lipo "$app/Contents/MacOS/$PRODUCT" -verify_arch arm64
lipo "$app/Contents/MacOS/$PRODUCT" -verify_arch x86_64
lipo "$source/$PRODUCT.app/Contents/Resources/pwb" -verify_arch arm64
lipo "$source/$PRODUCT.app/Contents/Resources/pwb" -verify_arch x86_64
"$TOOL" package "$source" "$destination" --arch macos-universal
"$TOOL" verify "$destination"
ditto -c -k --keepParent "$destination" "$OUTPUT/passvault.mactool-plugin.zip"
echo "Ready: $destination"
