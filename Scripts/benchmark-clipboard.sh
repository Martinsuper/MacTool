#!/bin/bash
# Clipboard performance benchmark (PASI-103).
#
# Seeds a 5000 entry library (1000 image entries), measures FTS5 search latency,
# the per-copy capture cost before/after the listener rework, adaptive polling
# latency and the cost of one pasteboard poll. Prints a markdown table suitable
# for a pull request.
#
# Usage: Scripts/benchmark-clipboard.sh [output.md]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${1:-$ROOT/docs/clipboard-benchmark.md}"
LOG="$(mktemp -t mactool-benchmark)"
trap 'rm -f "$LOG"' EXIT

cd "$ROOT"
xcodegen generate --spec project.yml
set +e
xcodebuild -project MacTool.xcodeproj -scheme MacTool \
  -destination 'platform=macOS' -derivedDataPath ./DerivedData \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="-" -parallel-testing-enabled NO \
  -only-testing:MacToolCoreTests/ClipboardPerformanceTests test >"$LOG" 2>&1
STATUS=$?
set -e
grep -E 'BENCHMARK|error:|Test Case.*failed' "$LOG" || true
[ "$STATUS" -eq 0 ] || { echo "Benchmark tests failed (exit $STATUS)" >&2; exit "$STATUS"; }

{
  echo "# 剪贴板性能基准"
  echo
  echo "由 \`Scripts/benchmark-clipboard.sh\` 生成，$(date '+%Y-%m-%d %H:%M %Z')，"
  echo "设备：$(sysctl -n machdep.cpu.brand_string 2>/dev/null || uname -m)，$(sw_vers -productVersion)，Xcode $(xcodebuild -version | head -1 | awk '{print $2}')。"
  echo
  echo "| 指标 | 结果 |"
  echo "| --- | --- |"
  grep -E 'BENCHMARK' "$LOG" | sed -E 's/^BENCHMARK ([^:]+): (.*)$/| \1 | \2 |/'
} >"$OUTPUT"

echo
echo "Wrote $OUTPUT"
