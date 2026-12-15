#!/usr/bin/env bash
#
# bundle-node-runtime.sh — 将 Node.js 二进制内置进 MacTool.app（可选，发行版）。
#
# 复制目标 Node 到 <App>/Contents/Resources/runtime/node：宿主
# NodeRuntimeLocator 按「内置路径 -> MACTOOL_NODE_BIN -> Homebrew Node」
# 顺序定位，内置缺失时自动回落。复制前校验 Node 架构覆盖 .app 内全部
# 可执行文件架构（universal 应用要求 universal Node），复制后 chmod 0755
# 并复核架构；--codesign 时对内置二进制签名（缺省 ad-hoc 身份 "-"，
# 可用 --identity 或 CODESIGN_IDENTITY 指定）。
#
# 用法：
#   Scripts/bundle-node-runtime.sh <MacTool.app 路径> [--node <node路径>]
#                                  [--dry-run] [--codesign [--identity <身份>]]
#
# 环境变量：
#   MACTOOL_NODE_BIN      未传 --node 时的 Node 路径 fallback
#   CODESIGN_IDENTITY     --codesign 的签名身份（缺省 ad-hoc "-"）
#
# --dry-run 仅探测与校验并打印将执行的动作，不修改 .app。
# 注意：Homebrew 的 node 为指向 Cellar 的符号链接，本脚本以 cp -L 复制
# 目标二进制本质；发行内置前请确认所选 Node 为自包含可执行文件。

set -euo pipefail

APP_PATH=""
NODE_PATH=""
DRY_RUN=0
DO_CODESIGN=0
IDENTITY="${CODESIGN_IDENTITY:--}"

usage() {
  cat <<'EOF'
用法：Scripts/bundle-node-runtime.sh <MacTool.app 路径> [--node <node路径>]
                                     [--dry-run] [--codesign [--identity <身份>]]

  <MacTool.app 路径>   目标应用包（第一个位置参数，必传）
  --node <node路径>    指定要内置的 Node 可执行文件（缺省探测：
                       $MACTOOL_NODE_BIN -> PATH 中的 node -> Homebrew 常见路径）
  --dry-run            仅探测/校验并打印动作，不修改应用包
  --codesign           复制后对内置 Node 执行 codesign（缺省 ad-hoc "-"）
  --identity <身份>    签名身份（等价 --codesign 且指定身份）
  -h, --help           显示本帮助
EOF
}

fail() {
  echo "bundle-node-runtime: FAIL: $*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --node)
      [ $# -ge 2 ] || { echo "bundle-node-runtime: --node 缺少参数值" >&2; exit 2; }
      NODE_PATH="$2"; shift 2 ;;
    --node=*) NODE_PATH="${1#--node=}"; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --codesign) DO_CODESIGN=1; shift ;;
    --identity)
      [ $# -ge 2 ] || { echo "bundle-node-runtime: --identity 缺少参数值" >&2; exit 2; }
      IDENTITY="$2"; DO_CODESIGN=1; shift 2 ;;
    --identity=*) IDENTITY="${1#--identity=}"; DO_CODESIGN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --*) echo "bundle-node-runtime: 未知选项：$1" >&2; usage >&2; exit 2 ;;
    *)
      [ -z "$APP_PATH" ] || { echo "bundle-node-runtime: 多余位置参数：$1" >&2; usage >&2; exit 2; }
      APP_PATH="$1"; shift ;;
  esac
done

[ -n "$APP_PATH" ] || { usage >&2; exit 2; }
APP_PATH="${APP_PATH%/}"

# 探测 Node：--node -> 环境变量 -> PATH -> well-known 路径。
resolve_node() {
  if [ -n "$NODE_PATH" ]; then
    return 0
  fi
  if [ -n "${MACTOOL_NODE_BIN:-}" ]; then
    NODE_PATH="$MACTOOL_NODE_BIN"
    return 0
  fi
  if command -v node >/dev/null 2>&1; then
    NODE_PATH="$(command -v node)"
    return 0
  fi
  local candidate
  for candidate in /opt/homebrew/bin/node /usr/local/bin/node /usr/bin/node; do
    if [ -x "$candidate" ]; then
      NODE_PATH="$candidate"
      return 0
    fi
  done
  return 1
}

resolve_node || fail "找不到可用 Node 二进制（请用 --node 指定、设置 MACTOOL_NODE_BIN 或先安装 Node.js）"
[ -f "$NODE_PATH" ] && [ -x "$NODE_PATH" ] || fail "Node 路径不是可执行普通文件：$NODE_PATH"

# 定位应用主可执行文件（Contents/MacOS 下第一个普通可执行文件）。
[ -d "$APP_PATH/Contents/MacOS" ] || fail "不是有效 .app（缺少 Contents/MacOS）：$APP_PATH"
APP_BIN=""
for candidate in "$APP_PATH"/Contents/MacOS/*; do
  [ -f "$candidate" ] && [ -x "$candidate" ] || continue
  APP_BIN="$candidate"
  break
done
[ -n "$APP_BIN" ] || fail ".app 内无可执行文件：$APP_PATH/Contents/MacOS"

command -v lipo >/dev/null 2>&1 || fail "未找到 lipo，无法校验架构"

APP_ARCHES="$(lipo -archs "$APP_BIN")"
NODE_ARCHES="$(lipo -archs "$NODE_PATH")"

# 架构覆盖校验：应用每一个架构都必须被 Node 覆盖。
assert_arches_covered() {
  local have="$1" arch
  for arch in $APP_ARCHES; do
    case " $have " in
      *" $arch "*) ;;
      *) fail "架构不匹配：应用包含 ${arch}，但候选二进制架构为 [$have]" ;;
    esac
  done
}
assert_arches_covered "$NODE_ARCHES"

DEST_DIR="$APP_PATH/Contents/Resources/runtime"
DEST_PATH="$DEST_DIR/node"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "[dry-run] 应用        : $APP_PATH"
  echo "[dry-run] 应用可执行  : ${APP_BIN}（架构：${APP_ARCHES}）"
  echo "[dry-run] Node 源     : ${NODE_PATH}（架构：${NODE_ARCHES}）"
  echo "[dry-run] 将复制      : $NODE_PATH -> $DEST_PATH"
  echo "[dry-run] 将执行      : chmod 0755 $DEST_PATH"
  if [ "$DO_CODESIGN" -eq 1 ]; then
    echo "[dry-run] 将执行      : codesign --force --sign $IDENTITY $DEST_PATH"
  fi
  echo "[dry-run] 校验通过，架构覆盖完整；未修改任何文件。"
  exit 0
fi

mkdir -p "$DEST_DIR"
cp -L "$NODE_PATH" "$DEST_PATH"
chmod 0755 "$DEST_PATH"
[ -f "$DEST_PATH" ] && [ -x "$DEST_PATH" ] || fail "内置后不可执行：$DEST_PATH"

DEST_ARCHES="$(lipo -archs "$DEST_PATH")"
assert_arches_covered "$DEST_ARCHES"

if [ "$DO_CODESIGN" -eq 1 ]; then
  echo "--- codesign 内置 Node（身份：${IDENTITY}）"
  codesign --force --sign "$IDENTITY" "$DEST_PATH"
fi

echo "==> bundle-node-runtime: OK"
echo "    Node        : ${NODE_PATH}（架构：${NODE_ARCHES}）"
echo "    内置位置    : ${DEST_PATH}（架构：${DEST_ARCHES}，0755）"
