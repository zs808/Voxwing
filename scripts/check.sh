#!/bin/bash
# Keep local release checks and CI on the same path. No account or model required.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/check-source.py
git diff --cached --check
shellcheck scripts/*.sh
swift build --product voxwing-mcp --disable-automatic-resolution -Xswiftc -warnings-as-errors
FINCHAUDIO_TEST_LONG=1 VOXWING_MCP_TEST=1 VOXWING_LOOPBACK_TEST=1 \
    swift test --disable-automatic-resolution -Xswiftc -warnings-as-errors
scripts/build.sh
for copy in dist/Voxwing.app .build/Native/Build/Products/Release/Voxwing.app; do
    [[ ! -e "$copy" ]] || { echo "Unexpected build copy at $copy" >&2; exit 1; }
done
scripts/test-bundle-guards.sh
(cd dist && shasum -a 256 -c Voxwing-macOS-arm64.zip.sha256)
stage="$(mktemp -d "$PWD/.build/install-test.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto -x -k dist/Voxwing-macOS-arm64.zip "$stage/unpacked"
scripts/verify-bundle.sh "$stage/unpacked/Voxwing.app"
VOXWING_APPLICATIONS="$stage" VOXWING_NO_OPEN=1 scripts/install.sh
diff -qr "$stage/Voxwing.app" "$stage/unpacked/Voxwing.app"
