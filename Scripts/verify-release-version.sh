#!/bin/bash
# 发布版本校验：确保「被打包的版本」与「仓库状态」一致。
#
# 校验项：
#   1. project.yml 的 MARKETING_VERSION 与 HEAD 上的 git tag 一致（允许 v 前缀，
#      版本号支持 semver 预发布段，如 1.1.0-beta.1）；
#   2. 传入 --app 时，App bundle 的 CFBundleShortVersionString 与 MARKETING_VERSION 一致。
#
# 用法：
#   Scripts/verify-release-version.sh [--require-tag] [--app /path/to/MacTool.app]
#
#   --require-tag  正式发布使用：HEAD 必须位于 v<版本号> 的 tag 上，否则报错。
#                  本地测试包不带该参数：HEAD 无 tag 时仅提示，tag 不一致仍报错。
#   --app <path>   额外校验已构建 App 的 bundle 版本。
#
# 退出码：0 通过；1 版本不一致或缺少必需信息；2 参数错误。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SPEC="${MACTOOL_PROJECT_SPEC:-$ROOT/project.yml}"
REQUIRE_TAG=false
APP_PATH=""

usage() {
  /bin/cat <<'EOF'
用法: Scripts/verify-release-version.sh [--require-tag] [--app /path/to/MacTool.app]
  --require-tag  HEAD 必须位于 v<版本号> tag 上（正式发布使用）
  --app <path>   同时校验 App bundle 的 CFBundleShortVersionString
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --require-tag) REQUIRE_TAG=true ;;
    --app)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      APP_PATH="$2"
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

fail() {
  echo "错误：$1" >&2
  shift
  for line in "$@"; do echo "  $line" >&2; done
  exit 1
}

[ -f "$SPEC" ] || fail "找不到 project.yml：$SPEC"

# 只读取 MARKETING_VERSION 这一行，避免依赖 YAML 解析器。
VERSION="$(/usr/bin/sed -nE 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"?([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?)"?[[:space:]]*$/\1/p' "$SPEC" | /usr/bin/head -n 1)"
[ -n "$VERSION" ] || fail "无法从 $SPEC 读取 MARKETING_VERSION"

# 正式版 1.1.0 与预发布版 1.1.0-beta.1 均可；两段版本号仍会被拒绝。
SEMVER_RE='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'
printf '%s\n' "$VERSION" | /usr/bin/grep -Eq "$SEMVER_RE" || fail \
  "MARKETING_VERSION 不是合法 semver（形如 1.1.0 或 1.1.0-beta.1）" \
  "当前值: $VERSION"

EXPECTED_TAG="v$VERSION"

if [ -n "$APP_PATH" ]; then
  [ -d "$APP_PATH/Contents" ] || fail "App bundle 不存在：$APP_PATH"
  APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)"
  [ -n "$APP_VERSION" ] || fail "无法读取 App bundle 版本：$APP_PATH"
  [ "$APP_VERSION" = "$VERSION" ] || fail "App bundle 版本与 project.yml 不一致" \
    "project.yml MARKETING_VERSION: $VERSION" \
    "App bundle 版本: $APP_VERSION" \
    "请重新执行 xcodegen generate 并构建，或把 MARKETING_VERSION 更新为 ${APP_VERSION}。"
fi

if ! GIT_DIR="$(git -C "$ROOT" rev-parse --git-dir 2>/dev/null)"; then
  if "$REQUIRE_TAG"; then
    fail "当前目录不是 git 仓库，无法校验发布 tag：$ROOT"
  fi
  echo "提示：当前目录不是 git 仓库，跳过 tag 校验（MARKETING_VERSION ${VERSION}）。"
  echo "版本校验通过：$VERSION"
  exit 0
fi

TAGS="$(git -C "$ROOT" tag --points-at HEAD 2>/dev/null || true)"
MATCHED_TAG=""
VERSION_TAGS=""
while IFS= read -r tag; do
  [ -n "$tag" ] || continue
  normalized="${tag#v}"
  printf '%s\n' "$normalized" | /usr/bin/grep -Eq "$SEMVER_RE" || continue
  VERSION_TAGS="${VERSION_TAGS}${VERSION_TAGS:+, }$tag"
  if [ "$normalized" = "$VERSION" ]; then MATCHED_TAG="$tag"; fi
done <<EOF
$TAGS
EOF

if [ -n "$MATCHED_TAG" ]; then
  echo "版本校验通过：tag $MATCHED_TAG == project.yml MARKETING_VERSION $VERSION"
  exit 0
fi

if [ -n "$VERSION_TAGS" ]; then
  fail "git tag 与 project.yml 版本不一致" \
    "project.yml MARKETING_VERSION: ${VERSION}（期望 tag: ${EXPECTED_TAG}）" \
    "HEAD 上的版本 tag: $VERSION_TAGS" \
    "请更新 project.yml 的 MARKETING_VERSION，或在 $EXPECTED_TAG 对应的提交上重新打包。"
fi

if "$REQUIRE_TAG"; then
  fail "HEAD 没有版本 tag，正式发布必须在 $EXPECTED_TAG 上执行" \
    "当前 HEAD: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)" \
    "请先打 tag：git tag -a $EXPECTED_TAG -m \"MacTool $VERSION\"。"
fi

echo "提示：HEAD 没有版本 tag，跳过 tag 校验（本地测试包，MARKETING_VERSION ${VERSION}）。"
echo "版本校验通过：$VERSION"
