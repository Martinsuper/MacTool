#!/bin/bash
# Self-contained regression checks for Scripts/verify-release-version.sh.
# Uses throwaway git repositories so no tag or branch in the real checkout is
# touched. PASI-127 L2.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="$ROOT/Scripts/verify-release-version.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/mactool-version-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
FAILED=0

# Sets REPO_PATH to a fresh repo. Never run inside a command substitution: the
# counter and the reported path must survive in the parent shell.
make_repo() {
  local name="$1" version="$2" tag="${3:-}"
  local dir="$TMP/$name"
  mkdir -p "$dir/Scripts"
  cp "$SOURCE" "$dir/Scripts/verify-release-version.sh"
  printf 'settings:\n  base:\n    MARKETING_VERSION: "%s"\n' "$version" >"$dir/project.yml"
  git -C "$dir" init -q
  git -C "$dir" add -A
  git -C "$dir" -c user.email=version-test@example.invalid -c user.name=version-test commit -qm init >/dev/null
  if [ -n "$tag" ]; then git -C "$dir" tag "$tag" >/dev/null; fi
  REPO_PATH="$dir"
}

make_app() {
  local version="$1" path="$2"
  mkdir -p "$path/Contents"
  /bin/cat >"$path/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>$version</string></dict></plist>
EOF
}

expect_status() {
  local expected="$1" label="$2"
  shift 2
  local output status
  set +e
  output="$("$@" 2>&1)"
  status=$?
  set -e
  if [ "$status" -eq "$expected" ]; then
    echo "PASS  $label (exit $status)"
  else
    echo "FAIL  $label (expected $expected, got $status)"
    printf '%s\n' "$output"
    FAILED=1
  fi
}

make_repo beta '1.1.0-beta.1'
BETA="$REPO_PATH"
make_repo beta-tagged '1.1.0-beta.1' 'v1.1.0-beta.1'
BETA_TAGGED="$REPO_PATH"
make_repo stable-tagged '1.1.0' 'v1.1.0'
STABLE_TAGGED="$REPO_PATH"
make_repo wrong-tag '1.1.0' 'v1.1.0-beta.1'
WRONG_TAG="$REPO_PATH"
make_repo bad-tag '1.1.0-beta.1' 'v1.1'
BAD_TAG="$REPO_PATH"
make_repo two-part '1.1' 'v1.1'
TWO_PART="$REPO_PATH"

make_app '1.1.0-beta.1' "$TMP/app-match.app"
make_app '1.1.0' "$TMP/app-mismatch.app"

VERIFY="$BETA/Scripts/verify-release-version.sh"
expect_status 0 'local build without a tag' "$VERIFY"
expect_status 1 'require-tag without a tag' "$VERIFY" --require-tag

VERIFY="$BETA_TAGGED/Scripts/verify-release-version.sh"
expect_status 0 'prerelease tag accepted' "$VERIFY" --require-tag
expect_status 0 'app bundle version matches prerelease' "$VERIFY" --require-tag --app "$TMP/app-match.app"
expect_status 1 'app bundle version mismatch rejected' "$VERIFY" --require-tag --app "$TMP/app-mismatch.app"

VERIFY="$STABLE_TAGGED/Scripts/verify-release-version.sh"
expect_status 0 'stable release tag still accepted' "$VERIFY" --require-tag

VERIFY="$WRONG_TAG/Scripts/verify-release-version.sh"
expect_status 1 'stable version cannot use a beta tag' "$VERIFY" --require-tag

VERIFY="$BAD_TAG/Scripts/verify-release-version.sh"
expect_status 1 'non-semver tag is ignored' "$VERIFY" --require-tag

VERIFY="$TWO_PART/Scripts/verify-release-version.sh"
expect_status 1 'two-part version is rejected' "$VERIFY"

[ "$FAILED" -eq 0 ] || { echo "Version verification regression failed" >&2; exit 1; }
echo "All version verification checks passed"
