#!/bin/bash
# Render the isolated example library. ScreenCaptureKit sees only Voxwing itself.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v magick >/dev/null || { echo "Install ImageMagick with brew install imagemagick." >&2; exit 1; }
xcodegen generate
mkdir -p .build
stage="$(mktemp -d "$PWD/.build/examples.XXXXXX")"
app="$stage/Products/Voxwing.app"
cleanup() {
    if [[ -d "$app" ]]; then
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
            -u "$app" >/dev/null 2>&1 || true
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
xcodebuild -project Voxwing.xcodeproj -scheme Voxwing -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/Native \
    CONFIGURATION_BUILD_DIR="$stage/Products" CODE_SIGNING_ALLOWED=NO build
output="${1:-dist/screenshots}"
mkdir -p "$output"
open -n -W --env "VOXWING_PREVIEW_OUTPUT=$stage" --stdout "$stage/output" --stderr "$stage/errors" \
    "$app" --args --demo --render-examples -ApplePersistenceIgnoreState YES
if [[ -f "$stage/output" ]]; then cat "$stage/output"; fi
test -f "$stage/result" || { echo "Leave the Mac unlocked while rendering examples." >&2; exit 1; }
for name in summary-dark summary-light transcript speaker tasks ask menu settings welcome record named live; do
    target="$output/screenshot-macos-$name.png"
    sips --matchTo '/System/Library/ColorSync/Profiles/sRGB Profile.icc' "$stage/$name.png" --out "$stage/srgb.png" >/dev/null
    magick "$stage/srgb.png" -strip -define png:exclude-chunk=time -define png:compression-level=9 "$target"
    echo "Rendered $target"
done
