#!/usr/bin/env bash
# 采样 MacTool 宿主与已激活插件进程的常驻内存(RSS)与空闲 CPU。
#
# 用途：为 docs/performance-budget.md 回填数值阈值（此前仅有计数门槛）。
# 方法：对匹配进程连续采样 N 次（默认 5 次、间隔 2 秒），输出每次的
# RSS(MB) 与 %CPU 及均值；%CPU 为瞬时值，空闲均值即空闲能耗近似。
# 前置：宿主与插件须已在本机运行（登录启动或手动启动均可），脚本只读。
# 用法：Scripts/sample-runtime-footprint.sh [--samples N] [--interval S]
set -euo pipefail

SAMPLES=5
INTERVAL=2
while [ $# -gt 0 ]; do
  case "$1" in
    --samples) SAMPLES="$2"; shift 2 ;;
    --interval) INTERVAL="$2"; shift 2 ;;
    *) echo "用法: $0 [--samples N] [--interval S]" >&2; exit 2 ;;
  esac
done

PATTERN='MacTool|MacToolClipboardPlugin|MacToolScreenshotPlugin|MacToolLauncherPlugin|MacToolInputPlugin|MacToolPassVaultPlugin|VoiceInputPlugin'
# 仅匹配正在运行的应用进程（排除构建工具与本脚本）。
pids=$(pgrep -fl "$PATTERN" | grep -E '/MacTool(\.app|[^ ]*Plugin\.app)' | awk '{print $1}' || true)
if [ -z "$pids" ]; then
  echo "未发现运行中的 MacTool/插件进程；请先启动应用（含目标插件）后重跑。" >&2
  exit 1
fi

echo "采样进程: $pids"
printf '%-28s %10s %8s\n' "进程" "RSS(MB)" "%CPU"
for pid in $pids; do
  comm=$(ps -o ucomm= -p "$pid" | tr -d ' ')
  rss_sum=0; cpu_sum=0; n=0
  for _ in $(seq 1 "$SAMPLES"); do
    read -r rss_kb cpu < <(ps -o rss=,%cpu= -p "$pid")
    rss_sum=$((rss_sum + rss_kb))
    cpu_sum=$(awk -v a="$cpu_sum" -v b="$cpu" 'BEGIN { printf "%.2f", a + b }')
    n=$((n + 1))
    sleep "$INTERVAL"
  done
  rss_mb=$(awk -v kb="$rss_sum" -v n="$n" 'BEGIN { printf "%.1f", kb / n / 1024 }')
  cpu_avg=$(awk -v s="$cpu_sum" -v n="$n" 'BEGIN { printf "%.2f", s / n }')
  printf '%-28s %10s %8s\n' "$comm" "$rss_mb" "$cpu_avg"
done
echo "（RSS/%CPU 为 ${SAMPLES} 次采样均值；回填阈值时注明机器、系统版本与采样时刻。）"
