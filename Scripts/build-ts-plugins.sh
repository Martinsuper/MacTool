#!/usr/bin/env bash
#
# build-ts-plugins.sh — 统一构建并打包所有 TypeScript 插件（W3 Track 3）。
#
# 流程：构建 SDK/TypeScript/sdk（依赖以 --no-package-lock 安装），对每个
# 目标插件执行 typecheck + build，再经 MacToolPluginTool 做
# validate -> package(--arch noarch) -> verify，产物输出到
# dist/ts-plugins/<plugin>.mactool-plugin.zip；--install-dev 时额外调用
# MacToolPluginTool install --dev 安装到本地插件数据目录。
#
# 用法：
#   Scripts/build-ts-plugins.sh [--examples] [--install-dev]
#                               [--data-dir <目录>] [--output <目录>]
#                               [<插件名> ...]
#
#   无参数    构建 TSPlugins/* 下的全部插件
#   --examples 同时构建 Examples/TSPlugins/* 下的标杆插件
#   <插件名>  仅构建指定名称（目录基名）的插件，可重复传入多个
#   --install-dev  打包后以 install --dev 覆盖安装到本地插件目录
#   --data-dir   --install-dev 的目标数据目录（缺省 ~/Library/Application Support/MacTool-Data）
#   --output     产物输出目录（缺省仓库 dist/ts-plugins）
#
# 环境变量：
#   MACTOOL_PLUGIN_TOOL   直接指定 MacToolPluginTool 可执行文件路径
#   MACTOOL_DERIVED_DATA  工具二进制所在 DerivedData（缺省 ./build/DerivedData，
#                         未找到工具时在该目录现构建）
#
# 无插件匹配时清晰提示并退出 0。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

INCLUDE_EXAMPLES=0
INSTALL_DEV=0
DATA_DIR="$HOME/Library/Application Support/MacTool-Data"
OUTPUT_DIR="$REPO_ROOT/dist/ts-plugins"
FILTER_NAMES=()

usage() {
  cat <<'EOF'
用法：Scripts/build-ts-plugins.sh [--examples] [--install-dev]
                                  [--data-dir <目录>] [--output <目录>]
                                  [<插件名> ...]

  无参数      构建 TSPlugins/* 下全部插件
  --examples  同时构建 Examples/TSPlugins/* 下标杆插件
  <插件名>    仅构建指定名称（目录基名）的插件，可多次传入
  --install-dev
              打包后执行 MacToolPluginTool install --dev 覆盖安装到本地插件目录
  --data-dir <目录>
              --install-dev 的目标数据目录（缺省 ~/Library/Application Support/MacTool-Data）
  --output <目录>
              产物输出目录（缺省 dist/ts-plugins）
  -h, --help  显示本帮助
EOF
}

fail() {
  echo "build-ts-plugins: FAIL: $*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --examples) INCLUDE_EXAMPLES=1; shift ;;
    --install-dev) INSTALL_DEV=1; shift ;;
    --data-dir)
      [ $# -ge 2 ] || { echo "build-ts-plugins: --data-dir 缺少参数值" >&2; exit 2; }
      DATA_DIR="$2"; shift 2 ;;
    --data-dir=*) DATA_DIR="${1#--data-dir=}"; shift ;;
    --output)
      [ $# -ge 2 ] || { echo "build-ts-plugins: --output 缺少参数值" >&2; exit 2; }
      OUTPUT_DIR="$2"; shift 2 ;;
    --output=*) OUTPUT_DIR="${1#--output=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    --*) echo "build-ts-plugins: 未知选项：$1" >&2; usage >&2; exit 2 ;;
    *) FILTER_NAMES+=("$1"); shift ;;
  esac
done

# 名称过滤：FILTER_NAMES 为空时不过滤。
matches_filter() {
  local name="$1" candidate
  [ "${#FILTER_NAMES[@]}" -eq 0 ] && return 0
  for candidate in "${FILTER_NAMES[@]}"; do
    [ "$candidate" = "$name" ] && return 0
  done
  return 1
}

# 收集目标插件目录（须含 package.json 与 manifest.json），以路径数组返回。
PLUGIN_DIRS=()
collect_from() {
  local base="$1" dir name
  [ -d "$base" ] || return 0
  for dir in "$base"/*/; do
    [ -d "$dir" ] || continue
    dir="${dir%/}"
    [ -f "$dir/package.json" ] || continue
    [ -f "$dir/manifest.json" ] || continue
    name="$(basename "$dir")"
    matches_filter "$name" || continue
    PLUGIN_DIRS+=("$dir")
  done
}

collect_from "$REPO_ROOT/TSPlugins"
if [ "$INCLUDE_EXAMPLES" -eq 1 ]; then
  collect_from "$REPO_ROOT/Examples/TSPlugins"
fi

if [ "${#PLUGIN_DIRS[@]}" -eq 0 ]; then
  echo "build-ts-plugins: 没有匹配的 TypeScript 插件（已查 TSPlugins/ 与 Examples/TSPlugins/，过滤条件：${FILTER_NAMES[*]:-无}），跳过构建。"
  exit 0
fi

command -v node >/dev/null 2>&1 || fail "未找到 node，请先安装 Node.js >= 20"
command -v npm >/dev/null 2>&1 || fail "未找到 npm"

# 依赖安装：目录缺 node_modules 时才安装；有提交 lock 的用 npm ci，
# 其余（含 SDK）使用 --no-package-lock，避免产生未跟踪的 package-lock.json。
ensure_deps() {
  local dir="$1"
  if [ -d "$dir/node_modules" ]; then
    echo "--- 依赖已就绪，跳过安装：$dir"
    return 0
  fi
  echo "--- 安装依赖：$dir"
  if [ -f "$dir/package-lock.json" ]; then
    (cd "$dir" && npm ci)
  else
    (cd "$dir" && npm install --no-package-lock)
  fi
}

# SDK 构建（--no-package-lock 口径）。
SDK_DIR="$REPO_ROOT/SDK/TypeScript/sdk"
echo "==> 构建 SDK：$SDK_DIR"
if [ -d "$SDK_DIR/node_modules" ]; then
  echo "--- 依赖已就绪，跳过安装：$SDK_DIR"
else
  (cd "$SDK_DIR" && npm install --no-package-lock)
fi
(cd "$SDK_DIR" && npm run build)
[ -f "$SDK_DIR/dist/index.mjs" ] || fail "SDK 构建后 dist/index.mjs 缺失"

# 定位 MacToolPluginTool：显式路径优先，其后依次查找 DerivedData 候选，
# 全部缺失时在缺省 DerivedData 中构建 Debug 工具。
TOOL_BIN=""
resolve_tool_bin() {
  local base cand
  if [ -n "${MACTOOL_PLUGIN_TOOL:-}" ] && [ -x "${MACTOOL_PLUGIN_TOOL}" ]; then
    TOOL_BIN="$MACTOOL_PLUGIN_TOOL"
    return 0
  fi
  for base in "${MACTOOL_DERIVED_DATA:-}" "$REPO_ROOT/build/DerivedData" "$REPO_ROOT/DerivedData"; do
    [ -n "$base" ] || continue
    case "$base" in
      /*) ;;
      *) base="$REPO_ROOT/$base" ;;
    esac
    for cand in \
      "$base/Build/Products/Debug/MacToolPluginTool.app/Contents/MacOS/MacToolPluginTool" \
      "$base/Build/Products/Debug/MacToolPluginTool" \
      "$base/Build/Products/Release/MacToolPluginTool.app/Contents/MacOS/MacToolPluginTool" \
      "$base/Build/Products/Release/MacToolPluginTool"; do
      if [ -x "$cand" ]; then
        TOOL_BIN="$cand"
        return 0
      fi
    done
  done
  TOOL_BIN=""
  return 1
}

if ! resolve_tool_bin; then
  DERIVED_DATA="${MACTOOL_DERIVED_DATA:-$REPO_ROOT/build/DerivedData}"
  case "$DERIVED_DATA" in
    /*) ;;
    *) DERIVED_DATA="$REPO_ROOT/$DERIVED_DATA" ;;
  esac
  echo "==> 未找到 MacToolPluginTool，构建到 $DERIVED_DATA"
  xcodegen generate --spec project.yml
  xcodebuild -project MacTool.xcodeproj -scheme MacToolPluginTool \
    -configuration Debug -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED_DATA" build
  resolve_tool_bin || fail "构建后仍未找到 MacToolPluginTool"
fi
echo "--- MacToolPluginTool: $TOOL_BIN"

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/mactool-ts-build.XXXXXX")"
trap 'rm -rf "$TMP_WORK"' EXIT

BUILT_COUNT=0
for plugin_dir in "${PLUGIN_DIRS[@]}"; do
  name="$(basename "$plugin_dir")"
  echo "==> 构建插件：${name}（${plugin_dir}）"
  ensure_deps "$plugin_dir"
  (cd "$plugin_dir" && npm run typecheck && npm run build)

  echo "--- [$name] validate"
  "$TOOL_BIN" validate "$plugin_dir"

  # 打包暂存副本：排除构建期依赖 node_modules（SDK 已由 esbuild 打进 dist）。
  stage="$TMP_WORK/stage-$name"
  pkg_dir="$TMP_WORK/$name.mactool-plugin"
  rm -rf "$stage" "$pkg_dir"
  mkdir -p "$stage"
  rsync -a --exclude 'node_modules/' --exclude '.DS_Store' "$plugin_dir/" "$stage/"

  echo "--- [$name] package（noarch）"
  "$TOOL_BIN" package "$stage" "$pkg_dir" --arch noarch

  echo "--- [$name] verify"
  "$TOOL_BIN" verify "$pkg_dir"

  zip_path="$OUTPUT_DIR/$name.mactool-plugin.zip"
  rm -f "$zip_path"
  ditto -c -k --keepParent "$pkg_dir" "$zip_path"
  echo "    Ready: $zip_path"

  if [ "$INSTALL_DEV" -eq 1 ]; then
    echo "--- [$name] install --dev -> $DATA_DIR"
    "$TOOL_BIN" install "$zip_path" --data-dir "$DATA_DIR" --dev
  fi
  BUILT_COUNT=$((BUILT_COUNT + 1))
done

echo "==> build-ts-plugins: 完成，共构建 $BUILT_COUNT 个插件，产物位于 $OUTPUT_DIR"
