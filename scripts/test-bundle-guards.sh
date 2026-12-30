#!/bin/bash
# Test negative cases on freshly signed, disposable copies. Never modify the source app.
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d .build/bundle-check.XXXXXX)"
trap 'rm -rf "$temp"' EXIT
scripts/verify-bundle.sh --unpack "$temp/unpacked"
app="$temp/unpacked/Voxwing.app"
expect_rejection() {
    if scripts/verify-bundle.sh "$app" >"$temp/result" 2>&1 || ! grep -F "$1" "$temp/result" >/dev/null; then
        cat "$temp/result" >&2
        echo "Expected rejection for $1." >&2
        exit 1
    fi
    echo "Verified rejection for $1."
}
plutil -create xml1 "$temp/empty.plist"
plutil -insert test -bool YES "$temp/empty.plist"
codesign --force --sign - --options runtime --entitlements "$temp/empty.plist" "$app"
expect_rejection "Missing required entitlement"
cp App/Voxwing.entitlements "$temp/debug.plist"
/usr/libexec/PlistBuddy -c 'Add :com.apple.security.get-task-allow bool true' "$temp/debug.plist"
codesign --force --sign - --options runtime --entitlements "$temp/debug.plist" "$app"
expect_rejection "Debug entitlement"
touch "$app/Contents/Resources/unwanted.gguf"
codesign --force --sign - --options runtime --entitlements App/Voxwing.entitlements "$app"
expect_rejection "Model files found"
codesign --force --sign - --entitlements App/Voxwing.entitlements "$app"
expect_rejection "Missing hardened runtime"
