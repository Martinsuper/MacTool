#!/bin/bash
# 一键：生成工程 → 编译 → 校验签名 → 安装到本机 → 启动。
#
# 用法:
#   ./build-and-run.sh                 # Debug 构建并启动（默认）
#   ./build-and-run.sh --release       # Release 构建并启动
#   ./build-and-run.sh --debug         # 显式 Debug
#   ./build-and-run.sh --no-launch     # 只构建安装，不启动
#   ./build-and-run.sh --clean         # 先清 DerivedData 再构建
#   ./build-and-run.sh --test          # 构建后跑单元测试，再安装启动
#   ./build-and-run.sh Debug           # 兼容旧用法：首参为配置名
#
# 可用环境变量:
#   MACTOOL_DERIVED_DATA       默认 ./DerivedData
#   MACTOOL_INSTALL_DIR        默认 /Applications
#   MACTOOL_SIGNING_IDENTITY   默认 "-"（临时签名）；填证书名则用正式签名
#   MACTOOL_DEVELOPMENT_TEAM   签名 Team ID（有证书时可自动推导）
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="Debug"
LAUNCH=1
CLEAN=0
RUN_TESTS=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    --release) CONFIG="Release" ;;
    --debug) CONFIG="Debug" ;;
    --no-launch) LAUNCH=0 ;;
    --clean) CLEAN=1 ;;
    --test) RUN_TESTS=1 ;;
    Debug|Release) CONFIG="$1" ;;  # 兼容旧用法
    *) echo "未知参数: $1（用 --help 查看用法）" >&2; exit 2 ;;
  esac
  shift
done

DERIVED_DATA="${MACTOOL_DERIVED_DATA:-./DerivedData}"
INSTALL_DIR="${MACTOOL_INSTALL_DIR:-/Applications}"
APP_NAME="MacTool"
START_TIME=$(date +%s)
step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
fail() { printf '\n\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

# ---- 1. 工具检查 ----------------------------------------------------------
command -v xcodebuild >/dev/null 2>&1 || fail "未找到 xcodebuild，请先安装 Xcode 并执行: sudo xcode-select -s /Applications/Xcode.app"
if ! command -v xcodegen >/dev/null 2>&1; then
  step "未找到 xcodegen，尝试通过 Homebrew 安装"
  command -v brew >/dev/null 2>&1 || fail "未找到 xcodegen 和 Homebrew。请先执行: brew install xcodegen"
  brew install xcodegen
fi

# ---- 1b. Extension Host 构建（生成共享 dist/host.mjs 供资源打包） ----------
EXT_HOST_DIR="Runtime/ExtensionHost"
if [ -f "$EXT_HOST_DIR/package.json" ] && command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
  step "构建 Extension Host (npm run build)"
  if [ ! -d "$EXT_HOST_DIR/node_modules" ]; then
    if [ -f "$EXT_HOST_DIR/package-lock.json" ]; then
      (cd "$EXT_HOST_DIR" && npm ci)
    else
      (cd "$EXT_HOST_DIR" && npm install --no-package-lock)
    fi
  fi
  (cd "$EXT_HOST_DIR" && npm run build)
fi

# ---- 2. 生成工程 ----------------------------------------------------------
step "生成 Xcode 工程 (project.yml)"
xcodegen generate --spec project.yml

# ---- 3. 签名配置 ----------------------------------------------------------
# 临时签名 ("-") 适合本地预览；正式签名能稳定保留系统权限授权。
# 不要在仓库里硬编码任何证书或私钥。
# 默认优先用本机钥匙串里的代码签名证书：adhoc 签名的 DR 是纯 cdhash，
# 每次构建二进制哈希都变，TCC（蓝牙/辅助功能等）会当成新应用反复弹授权；
# 证书签名的 DR 由证书+identifier 构成、跨构建稳定，授权一次即可。
# MACTOOL_SIGNING_IDENTITY 显式指定时以其为准（传 "-" 强制 adhoc）。
if [ -z "${MACTOOL_SIGNING_IDENTITY:-}" ]; then
  AUTO_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | \
    sed -n 's/.*"\([^"]*\)".*/\1/p' | head -n 1)"
  if [ -n "$AUTO_IDENTITY" ]; then
    SIGNING_IDENTITY="$AUTO_IDENTITY"
    echo "    使用本机证书签名: $SIGNING_IDENTITY"
  else
    SIGNING_IDENTITY="-"
  fi
else
  SIGNING_IDENTITY="$MACTOOL_SIGNING_IDENTITY"
fi
SIGNING_TEAM="${MACTOOL_DEVELOPMENT_TEAM:-}"
if [ "$SIGNING_IDENTITY" != "-" ] && [ -z "$SIGNING_TEAM" ]; then
  SIGNING_TEAM="$(security find-certificate -c "$SIGNING_IDENTITY" -p 2>/dev/null | \
    openssl x509 -noout -subject -nameopt sep_multiline 2>/dev/null | \
    sed -n 's/^[[:space:]]*OU[[:space:]]*=[[:space:]]*//p')" || true
fi

# ---- 4. 编译 --------------------------------------------------------------
[ "$CLEAN" -eq 1 ] && { step "清理 $DERIVED_DATA"; rm -rf "$DERIVED_DATA"; }

BUILD_LOG="$(mktemp -t mactool-build)"
step "编译 ${CONFIG}（日志: ${BUILD_LOG}）"
if ! xcodebuild -project MacTool.xcodeproj -scheme MacTool -configuration "$CONFIG" \
  -destination 'platform=macOS' -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$SIGNING_IDENTITY" DEVELOPMENT_TEAM="$SIGNING_TEAM" \
  "MACTOOL_PLUGIN_PUBLIC_KEY_HEX=${MACTOOL_PLUGIN_PUBLIC_KEY_HEX:-}" \
  CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES build > "$BUILD_LOG" 2>&1; then
  # 只回显真正的错误行，避免刷屏
  grep -E "(error:|BUILD FAILED)" "$BUILD_LOG" | head -40 >&2 || tail -80 "$BUILD_LOG" >&2
  fail "编译失败，完整日志: $BUILD_LOG"
fi
echo "    编译完成"

# ---- 5. 测试（可选） ------------------------------------------------------
if [ "$RUN_TESTS" -eq 1 ]; then
  step "运行 MacToolCoreTests"
  xcodebuild -project MacTool.xcodeproj -scheme MacTool -configuration "$CONFIG" \
    -destination 'platform=macOS' -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$SIGNING_IDENTITY" DEVELOPMENT_TEAM="$SIGNING_TEAM" \
    -only-testing:MacToolCoreTests test >/dev/null 2>&1 || fail "单元测试失败"
  echo "    测试通过"
fi

# ---- 6. 校验产物 ----------------------------------------------------------
APP="$DERIVED_DATA/Build/Products/$CONFIG/$APP_NAME.app"
[ -d "$APP" ] || fail "未找到构建产物: $APP"
step "校验签名"
codesign --verify --deep --strict "$APP" || fail "签名校验失败: $APP"

# ---- 7. 安装 --------------------------------------------------------------
mkdir -p "$INSTALL_DIR" 2>/dev/null || true
[ -w "$INSTALL_DIR" ] || fail "无写入权限: $INSTALL_DIR
  可选方案：用 MACTOOL_INSTALL_DIR=~/Applications ./build-and-run.sh，或用 sudo 运行。"

TARGET="$INSTALL_DIR/$APP_NAME.app"
STAGING="$(mktemp -d "$INSTALL_DIR/.mactool-install.XXXXXX")"
BACKUP="$(mktemp -d -t mactool-previous)"
cleanup() { rmdir "$STAGING" 2>/dev/null || true; }
trap cleanup EXIT

step "安装到 $TARGET"
ditto "$APP" "$STAGING/$APP_NAME.app"
# 先退出旧进程，再替换并备份旧版本，避免资源残留或回滚失败。
pkill -x "$APP_NAME" 2>/dev/null || true
sleep 0.3
if [ -d "$TARGET" ]; then
  mv "$TARGET" "$BACKUP/$APP_NAME.app"
fi
if ! mv "$STAGING/$APP_NAME.app" "$TARGET"; then
  [ -d "$BACKUP/$APP_NAME.app" ] && mv "$BACKUP/$APP_NAME.app" "$TARGET"
  fail "安装失败，已尝试恢复上一版本"
fi

# ---- 8. 启动 --------------------------------------------------------------
if [ "$LAUNCH" -eq 1 ]; then
  step "启动 $APP_NAME"
  open -a "$TARGET" --args --show-settings
fi

ELAPSED=$(( $(date +%s) - START_TIME ))
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$TARGET/Contents/Info.plist" 2>/dev/null || echo '?')"
printf '\n\033[1;32m✓ 完成\033[0m  %s %s (%s)  用时 %ss\n' \
  "$APP_NAME" "$VERSION" "$CONFIG" "$ELAPSED"
printf '  应用位置: %s\n' "$TARGET"
printf '  上一版本: %s\n' "$BACKUP"
