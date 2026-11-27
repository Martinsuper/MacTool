#!/bin/bash
# Finalize a distribution copy: sign Mach-O files, nested bundles, then the app.
set -euo pipefail
APP="${1:?Usage: sign-release.sh /path/to/MacTool.app}"
[ -d "$APP/Contents" ] || { echo "Not an app bundle: $APP" >&2; exit 1; }
IDENTITY="${MACTOOL_SIGNING_IDENTITY:--}"
SIGN_ARGS=(--force --sign "$IDENTITY")
if [ "$IDENTITY" = - ]; then
  SIGN_ARGS+=(--timestamp=none)
else
  SIGN_ARGS+=(--timestamp --options runtime)
  if [ -n "${MACTOOL_SIGNING_KEYCHAIN:-}" ]; then
    SIGN_ARGS+=(--keychain "$MACTOOL_SIGNING_KEYCHAIN")
  fi
fi

sign() {
  codesign "${SIGN_ARGS[@]}" --preserve-metadata=identifier,entitlements "$1"
  if [ "$IDENTITY" != - ] && codesign -d --entitlements :- "$1" 2>/dev/null \
      | /usr/bin/grep -q '<key>com.apple.security.get-task-allow</key>'; then
    echo "Release code contains a debug entitlement: $1" >&2
    exit 1
  fi
}

xattr -cr "$APP"
while IFS= read -r -d '' file_path; do
  if /usr/bin/file -b "$file_path" | /usr/bin/grep -q 'Mach-O'; then
    sign "$file_path"
  fi
done < <(find "$APP/Contents" -type f -print0)
while IFS= read -r -d '' bundle; do
  sign "$bundle"
done < <(find "$APP/Contents" -depth -type d \( -name '*.framework' -o -name '*.app' -o -name '*.xpc' -o -name '*.appex' -o -name '*.bundle' \) -print0)
sign "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
