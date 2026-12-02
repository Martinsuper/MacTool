#!/usr/bin/env bash
# 固定 UI 冒烟入口：生成 Xcode 工程并以固定参数运行 MacToolUITests。
#
# 用法：
#   ./Scripts/run-ui-smoke.sh                              # 运行整个 MacToolUITests（含 OCR/上传用例）
#   ./Scripts/run-ui-smoke.sh testQuickPhraseManagement    # 仅运行某个用例
#   ./Scripts/run-ui-smoke.sh testOCRResultToolsEndToEnd   # OCR 三入口端到端
#   ./Scripts/run-ui-smoke.sh testUploadProgressAndHistoryEndToEnd
#   ./Scripts/run-ui-smoke.sh MacToolUITests/testQuickPhraseManagement
#
# 单用例会被规范化为 target/class/method 三段式；若实际执行 0 条则判定失败，
# 避免「未选中任何用例」被误报为通过。
#
# 环境变量：
#   DERIVED_DATA_PATH  覆盖 DerivedData 路径（默认 ./DerivedData）
#
# 固定参数：platform=macOS,arch=arm64、-parallel-testing-enabled NO。
# 不接入 CI，仅用于本机可重复执行的 UI 冒烟复验；日志与 xcresult 留档在
# DerivedData/ui-smoke-logs/ 下，并在标准输出打印通过/失败汇总。

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

SPEC="project.yml"
PROJECT="MacTool.xcodeproj"
SCHEME="MacTool"
DESTINATION="platform=macOS,arch=arm64"
DERIVED_DATA="${DERIVED_DATA_PATH:-./DerivedData}"
LOG_DIR="$DERIVED_DATA/ui-smoke-logs"
mkdir -p "$LOG_DIR"
TS="$(date +%Y%m%d-%H%M%S)"
LOG_FILE="$LOG_DIR/ui-smoke-$TS.log"
RESULT_BUNDLE="$LOG_DIR/ui-smoke-$TS.xcresult"

if [[ $# -gt 1 ]]; then
  echo "用法: $0 [testName|MacToolUITests/testName]" >&2
  exit 2
fi

TEST_CLASS="MacToolUITests"
if [[ $# -eq 1 && -n "${1:-}" ]]; then
  case "$1" in
    MacToolUITests/MacToolUITests/*) ONLY_TEST="$1" ;;
    MacToolUITests/*) ONLY_TEST="$TEST_CLASS/$1" ;;
    *) ONLY_TEST="$TEST_CLASS/MacToolUITests/$1" ;;
  esac
else
  ONLY_TEST="$TEST_CLASS"
fi

# 预检：记录 Automation Mode 授权状态。macOS 首次开启 UI 自动化需要交互式
# 授权（密码 / Touch ID）；无人值守时会以 "Timed out while enabling automation
# mode" 在会话初始化阶段超时（0 条用例执行），属于宿主环境阻塞而非用例失败。
if command -v automationmodetool >/dev/null 2>&1; then
  {
    echo "==> automationmodetool status"
    automationmodetool 2>&1 || true
  } | tee -a "$LOG_FILE"
fi

echo "==> xcodegen generate"
xcodegen generate --spec "$SPEC" 2>&1 | tee -a "$LOG_FILE"
GEN_STATUS=${PIPESTATUS[0]}
if [[ $GEN_STATUS -ne 0 ]]; then
  echo "结果: 失败（xcodegen generate 退出码 ${GEN_STATUS}）" >&2
  exit "$GEN_STATUS"
fi

echo "==> xcodebuild test -only-testing:$ONLY_TEST"
set +e
xcodebuild -project "$PROJECT" -scheme "$SCHEME" \
  -configuration Debug \
  -destination "$DESTINATION" \
  -derivedDataPath "$DERIVED_DATA" \
  -parallel-testing-enabled NO \
  -only-testing:"$ONLY_TEST" \
  -resultBundlePath "$RESULT_BUNDLE" \
  test 2>&1 | tee -a "$LOG_FILE"
TEST_STATUS=${PIPESTATUS[0]}
set -e

echo
echo "========== 运行汇总 =========="
echo "目标:   $ONLY_TEST"
echo "日志:   $LOG_FILE"
echo "结果包: $RESULT_BUNDLE"
grep -E "Executed [0-9]+ test" "$LOG_FILE" | tail -n 2 || true
EXECUTED="$(grep -Eo "Executed [0-9]+ test" "$LOG_FILE" | head -n 1 | grep -Eo "[0-9]+" || true)"
if [[ -z "$EXECUTED" || "$EXECUTED" -eq 0 ]]; then
  echo "结果: 失败（0 条用例执行，xcodebuild 退出码 ${TEST_STATUS}；未选中任何用例，不计为通过）"
  exit 1
fi
if [[ $TEST_STATUS -eq 0 ]]; then
  echo "结果: 通过（执行 $EXECUTED 条）"
else
  echo "结果: 失败（xcodebuild 退出码 ${TEST_STATUS}）"
fi
exit "$TEST_STATUS"
