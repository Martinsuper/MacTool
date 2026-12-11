#!/usr/bin/env bash
# 清理本地构建产物与已合并分支（dist/、根目录发布包、陈旧分支）。
#
# 默认仅预览（dry-run）：列出将删除的对象与体积，不动任何文件。
# 加 --apply 才真正删除；已合并分支用 `git branch -d`（安全删除，
# 未合并自动拒绝），且跳过当前分支与 worktree 检出中的分支。
# 用法：Scripts/clean-local-artifacts.sh [--apply]
set -euo pipefail

APPLY=0
[ "${1:-}" = "--apply" ] && APPLY=1

cd "$(git rev-parse --show-toplevel)"

echo "== dist/ 陈旧构建目录（每组保留版本最大者） =="
# dist 下同前缀多版本目录（native-plugins-2.0.x / passvault-plugin-1.0.x …）
for prefix in $(find dist -maxdepth 1 -type d -name '*-[0-9]*' -exec basename {} \; | sed -E 's/-[0-9].*$//' | sort -u); do
  dirs=$(find dist -maxdepth 1 -type d -name "${prefix}-[0-9]*" | sort)
  keep=$(echo "$dirs" | tail -1)
  for d in $dirs; do
    [ "$d" = "$keep" ] && continue
    size=$(du -sh "$d" | cut -f1)
    if [ "$APPLY" = 1 ]; then rm -rf "$d"; echo "删除 $d ($size)"; else echo "将删除 $d ($size)（保留 ${keep}）"; fi
  done
done

echo "== 根目录旧版本发布包（保留最新版本 dmg/zip/SHA256SUMS） =="
latest=$(ls MacTool-*.dmg 2>/dev/null | sed -E 's/MacTool-([0-9]+\.[0-9]+\.[0-9]+).*/\1/' | sort -V | tail -1)
[ -n "$latest" ] && echo "保留版本: $latest"
for f in MacTool-*.dmg MacTool-*.zip MacTool-*-SHA256SUMS.txt; do
  [ -e "$f" ] || continue
  case "$f" in
    *"-$latest-"*|*"-$latest."*) continue ;;
  esac
  size=$(du -sh "$f" | cut -f1)
  if [ "$APPLY" = 1 ]; then rm -f "$f"; echo "删除 $f ($size)"; else echo "将删除 $f ($size)"; fi
done

echo "== 已合并到 main 的本地分支（当前分支与 worktree 分支除外） =="
current=$(git branch --show-current)
worktree_branches=$(git worktree list --porcelain | awk '/^branch /{sub("refs/heads/","",$2); print $2}' | tr '\n' ' ')
for b in $(git branch --merged main --format='%(refname:short)'); do
  [ "$b" = "main" ] && continue
  [ "$b" = "$current" ] && continue
  case " $worktree_branches " in *" $b "*) echo "跳过（worktree 检出中）: $b"; continue ;; esac
  if [ "$APPLY" = 1 ]; then git branch -d "$b"; else echo "将删除已合并分支: $b"; fi
done

[ "$APPLY" = 0 ] && echo "（预览模式；加 --apply 执行删除）"
exit 0
