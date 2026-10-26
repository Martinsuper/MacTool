#!/bin/bash
# Finalize a distribution copy: sign Mach-O files, nested bundles, then the app.
set -euo pipefail
APP="${1:?Usage: sign-release.sh /path/to/MacTool.app}"
[ -d "$APP/Contents" ] || { echo "Not an app bundle: $APP" >&2; exit 1; }
# Only operate on the staging copy. No bundle changes are allowed after signing.
xattr -cr "$APP"
while IFS= read -r -d '' file_path; do
  if /usr/bin/file -b "$file_path" | /usr/bin/grep -q 'Mach-O'; then
    codesign --force --sign - --timestamp=none --preserve-metadata=identifier,entitlements "$file_path"
  fi
done < <(find "$APP/Contents" -type f -print0)
while IFS= read -r -d '' bundle; do
  codesign --force --sign - --timestamp=none --preserve-metadata=identifier,entitlements "$bundle"
done < <(find "$APP/Contents" -depth -type d \( -name '*.framework' -o -name '*.app' -o -name '*.xpc' -o -name '*.appex' -o -name '*.bundle' \) -print0)
codesign --force --sign - --timestamp=none --preserve-metadata=identifier,entitlements "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
