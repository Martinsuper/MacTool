#!/usr/bin/env bash
# Build four standalone native plugin apps and verified installable directories.
# The MacTool host app is deliberately not included in any plugin package.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="Release"
ARCHS="arm64 x86_64"
PKG_ARCH="macos-universal"
OUTPUT="$ROOT/dist/native-plugins"
DERIVED="${MACTOOL_PLUGIN_DERIVED_DATA:-$ROOT/build/NativePlugins}"
while [ $# -gt 0 ]; do
  case "$1" in
    --debug) CONFIG="Debug"; shift ;;
    --release) CONFIG="Release"; shift ;;
    --arm64-only) ARCHS="arm64"; PKG_ARCH="macos-arm64"; shift ;;
    --output) OUTPUT="$2"; shift 2 ;;
    *) echo "Usage: $0 [--debug|--release] [--arm64-only] [--output directory]" >&2; exit 2 ;;
  esac
done
mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
cd "$ROOT"
xcodegen generate
xcodebuild -project MacTool.xcodeproj -scheme NativePlugins -configuration "$CONFIG" \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  ONLY_ACTIVE_ARCH=NO "ARCHS=$ARCHS" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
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
  if [ "$PKG_ARCH" = "macos-universal" ]; then
    lipo "$app/Contents/MacOS/$product" -verify_arch x86_64
  fi
  # Feature 隔离断言：产物只能包含自身 Feature 的控制器符号。
  # （依赖 project.yml 中各插件 Target 的 MACTOOL_FEATURE_* 编译条件
  # 与 Scripts/feature-file-guards.py 的文件守卫；任一其他控制器类名
  # 出现在 strings 输出中即失败，防止再次全量打包。）
  case "$kind" in
    clipboard) own=ClipboardController; others="ScreenshotController LauncherController ScrollController" ;;
    screenshot) own=ScreenshotController; others="ClipboardController LauncherController ScrollController" ;;
    launcher) own=LauncherController; others="ClipboardController ScreenshotController ScrollController" ;;
    scroll) own=ScrollController; others="ClipboardController ScreenshotController LauncherController" ;;
    *) echo "Unknown plugin kind: $kind" >&2; exit 2 ;;
  esac
  strings "$app/Contents/MacOS/$product" > "$STAGING/$kind.strings.txt"
  # Debug 构建把代码拆进 .debug.dylib，一并纳入隔离断言。
  for extra in "$app/Contents/MacOS/$product.debug.dylib"; do
    [ -f "$extra" ] && strings "$extra" >> "$STAGING/$kind.strings.txt"
  done
  if ! grep -q "$own" "$STAGING/$kind.strings.txt"; then
    echo "FAIL: $product 缺少自身控制器符号 $own（编译条件未生效？）" >&2
    exit 1
  fi
  for other in $others; do
    if grep -q "$other" "$STAGING/$kind.strings.txt"; then
      echo "FAIL: $product 混入了其他 Feature 的控制器符号 $other（全量打包回归）" >&2
      exit 1
    fi
  done
  "$TOOL" package "$source" "$destination" --arch "$PKG_ARCH"
  "$TOOL" verify "$destination"
  ditto -c -k --keepParent "$destination" "$OUTPUT/$kind.mactool-plugin.zip"
  echo "Ready: $destination"
done <<'PLUGINS'
clipboard MacToolClipboardPlugin
screenshot MacToolScreenshotPlugin
launcher MacToolLauncherPlugin
scroll MacToolInputPlugin
PLUGINS
