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
# 剔除构建机路径：Rust panic 位置会把 $HOME/.cargo 与仓库绝对路径编进二进制，
# release 包随之泄露构建机用户名；映射为中性前缀并在产物后复检。
# 注意不能用 --remap-path-prefix=$HOME=/home 兜底映射：会破坏 proc-macro 的
# --extern 路径解析（实测 const-random E0463），只映射已知的两个前缀。
# vendored OpenSSL 的 ENGINESDIR 等常量以其安装目录绝对路径写入、不受 rustc
# 映射影响，是产物中仅存的构建路径残留（目标目录内路径，无源码信息），守护规则豁免。
export RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=$PASSVAULT_DIR=/src --remap-path-prefix=$HOME/.cargo=/cargo"
# 与 MacTool 宿主一致的最低系统版本；不固定时 Rust/C 对象会按本机
# SDK 标记更高的 minos，导致低版本系统上无法加载。
for target in aarch64-apple-darwin x86_64-apple-darwin; do
  # sync-s3 必须带上：插件的「启用同步（S3）」与配对码加入都走对象存储中继，
  # 缺了它 relay_from_config 直接报 "this build has no object-storage support"。
  # pv-ffi 本身没有 sync-s3 feature，用 namespaced 写法；同次构建里 pv-pwb 与
  # pv-ffi 共享 pv-sync，feature 统一后 pv-service 路径同样启用（已核对 cargo tree）。
  MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --profile "$CARGO_PROFILE" -p pv-ffi -p pv-pwb --features pv-pwb/sync-s3 --target "$target"
done
lipo -create \
  "$PASSVAULT_DIR/target/aarch64-apple-darwin/$CARGO_PROFILE/libpv_ffi.a" \
  "$PASSVAULT_DIR/target/x86_64-apple-darwin/$CARGO_PROFILE/libpv_ffi.a" \
  -output "$LIB_DIR/libpv_ffi.a"
lipo -create \
  "$PASSVAULT_DIR/target/aarch64-apple-darwin/$CARGO_PROFILE/pwb" \
  "$PASSVAULT_DIR/target/x86_64-apple-darwin/$CARGO_PROFILE/pwb" \
  -output "$LIB_DIR/pwb-rust"
# 回归护栏：两个产物都应包含 opendal（sync-s3 启用标志），缺失说明 feature 没带上，
# 打出的插件必然在 S3 中继/配对加入时失败，构建期直接拦下。
# 注意不能用 grep -q：pipefail 下 strings 被 SIGPIPE 杀掉会误判失败，须计数后判断。
for artifact in "$LIB_DIR/pwb-rust" "$LIB_DIR/libpv_ffi.a"; do
  hits="$(strings "$artifact" | grep -c opendal || true)"
  if [ "$hits" -eq 0 ]; then
    echo "error: $artifact lacks sync-s3 support (no opendal strings); check the --features pv-pwb/sync-s3 flag" >&2
    exit 1
  fi
  # 构建路径复检：Rust 源码路径（panic 位置）不得残留构建机路径；
  # vendored OpenSSL 的安装目录常量（…/target/…/openssl-sys-*/out/…）豁免，不含源码信息。
  leaks="$(strings "$artifact" | grep -c -e "$HOME/.cargo" -e "$PASSVAULT_DIR/crates" -e "$PASSVAULT_DIR/apps" || true)"
  if [ "$leaks" -ne 0 ]; then
    echo "error: $artifact embeds build-machine source paths; check RUSTFLAGS remap-path-prefix" >&2
    exit 1
  fi
done
# 包内 pwb 改为 tiny 启动器（Plugins/PassVault/Launcher/pwb_launcher.c）：
# Rust 核心只链进主二进制一份，启动器置环境标记后 exec 主二进制的
# pwb 模式（pv_pwb_main），argv/PID/父进程全透传。Rust pwb 本体
# （Lib/pwb-rust）仅供上方 sync-s3 护栏校验，不再进包。
clang -O2 -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
  -o "$LIB_DIR/pwb" "$ROOT/Plugins/PassVault/Launcher/pwb_launcher.c"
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
# strip 符号表减体积（实测两二进制合计约 −19 MB 未压缩）；
# 发生在 package 打包签名之前，staging 副本不靠既有签名执行，
# --print-manifest 跑的是构建产物原路径，不受影响。
strip "$source/$PRODUCT.app/Contents/MacOS/$PRODUCT" \
      "$source/$PRODUCT.app/Contents/Resources/pwb"
# strip 使既有 ad-hoc 签名失效（arm64 直接 SIGKILL），必须立即重签
# 并保留原 entitlements；Developer ID/公证流程后续在此换签名身份。
codesign --force --deep --sign - \
  --entitlements "$ROOT/Plugins/PassVault/Generated/MacToolPassVaultPlugin.entitlements" \
  "$source/$PRODUCT.app"
codesign --verify --deep "$source/$PRODUCT.app"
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
