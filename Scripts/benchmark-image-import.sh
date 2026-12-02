#!/bin/bash
# Release-only, real-window import responsiveness and lease-lifetime check.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
mkdir -p DerivedData/acceptance
LOG="$ROOT/DerivedData/acceptance/image-import-release.log"
xcodegen generate --spec project.yml
# Test hosts need injection/debug entitlements; these overrides apply only to
# this test build, never the distributable Release app.
if xcodebuild -project MacTool.xcodeproj -scheme MacTool -configuration Release \
  -destination "platform=macOS,arch=$(uname -m)" ONLY_ACTIVE_ARCH=YES -derivedDataPath ./DerivedData/ImportBenchmark \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- ENABLE_TESTABILITY=YES \
  ENABLE_HARDENED_RUNTIME=NO CODE_SIGN_INJECT_BASE_ENTITLEMENTS=YES \
  -parallel-testing-enabled NO -only-testing:MacToolCoreTests/ImageImportResponsivenessTests \
  test > "$LOG" 2>&1; then
  grep -E 'Executed [0-9]+ test|TEST SUCCEEDED' "$LOG"
  echo "指标：$ROOT/DerivedData/acceptance/image-import-responsiveness.json"
else
  tail -n 60 "$LOG" >&2
  exit 1
fi
