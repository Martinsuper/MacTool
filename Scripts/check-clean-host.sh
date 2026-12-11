#!/usr/bin/env bash
# Check the built production host, including Debug's separate dylib.
set -euo pipefail
app="${1:?Usage: check-clean-host.sh /path/to/MacTool.app}"
if find "$app" -name '*Plugin.app' -o -name 'NativeFeatureRuntime*' | grep -q .; then
  echo 'Host contains a bundled feature plugin' >&2; exit 1
fi
symbols="$(mktemp)"
trap 'rm -f "$symbols"' EXIT
while IFS= read -r binary; do
  if file "$binary" | grep -q 'Mach-O'; then
    nm "$binary" 2>/dev/null | xcrun swift-demangle >> "$symbols"
  fi
done < <(find "$app/Contents/MacOS" -type f)
if grep -E 'NativeFeatureRuntime|ClipboardController|ScreenshotController|LauncherController|ScrollController' "$symbols"; then
  echo 'Business implementation linked into host' >&2; exit 1
fi
echo 'Clean host: no bundled feature apps or business symbols'
