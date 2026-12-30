#!/bin/bash
# Build the app from the locked Swift package and the XcodeGen project.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -m)" == arm64 ]] || { echo "Use a native Apple silicon shell." >&2; exit 1; }
command -v xcodegen >/dev/null || { echo "Install XcodeGen with brew install xcodegen." >&2; exit 1; }
bash scripts/prepare-voice-runtime.sh
xcodegen generate
root="$PWD"
derived="$root/.build/Native"
mkdir -p .build dist
stage="$(mktemp -d "$root/.build/release.XXXXXXXX")"
cleanup() {
    # Xcode registers the unsigned product with Launch Services even in DerivedData.
    local app="$stage/Products/Voxwing.app"
    if [[ -d "$app" ]]; then
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
            -u "$app" >/dev/null 2>&1 || true
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
common=(-project Voxwing.xcodeproj -scheme Voxwing -configuration Release -destination 'generic/platform=macOS'
        -derivedDataPath "$derived" ARCHS=arm64 ONLY_ACTIVE_ARCH=NO)
# Xcode resolves the local package independently of the command-line Swift build.
# Check the actual dependency revision before building or signing either executable.
xcodebuild "${common[@]}" -resolvePackageDependencies
pin="$(plutil -extract pins.0.state.revision raw Package.resolved)"
resolved="$(git -C "$derived/SourcePackages/checkouts/FluidAudio" rev-parse HEAD)"
[[ "$resolved" == "$pin" ]] || { echo "FluidAudio does not match Package.resolved." >&2; exit 1; }
common+=(-skipPackageUpdates)
if [[ "${VOXWING_EXPORT_DEVELOPER_ID:-0}" == 1 || "${VOXWING_NOTARIZE:-0}" == 1 ]]; then
    [[ "${DEVELOPMENT_TEAM:-}" =~ ^[A-Z0-9]{10}$ ]] || { echo "Set DEVELOPMENT_TEAM for Developer ID export." >&2; exit 1; }
    archive="$stage/Voxwing.xcarchive"
    if [[ "${VOXWING_NOTARIZE:-0}" == 1 ]]; then
        # Xcode saves the notary submission receipt inside the archive.
        archive="$(mktemp -d "$root/.build/notarize.XXXXXXXX")/Voxwing.xcarchive"
    fi
    xcodebuild "${common[@]}" -archivePath "$archive" DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
        -allowProvisioningUpdates archive
    options="$stage/ExportOptions.plist"
    plutil -create xml1 "$options"
    plutil -insert method -string developer-id "$options"
    plutil -insert signingStyle -string automatic "$options"
    plutil -insert teamID -string "$DEVELOPMENT_TEAM" "$options"
    if [[ "${VOXWING_NOTARIZE:-0}" == 1 ]]; then
        plutil -insert destination -string upload "$options"
        xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$options" -allowProvisioningUpdates
        echo "Submitted to Apple. When accepted, run:"
        printf 'scripts/package-release.sh %q\n' "$archive"
        exit 0
    fi
    xcodebuild -exportArchive -archivePath "$archive" -exportPath "$stage/export" \
        -exportOptionsPlist "$options" -allowProvisioningUpdates
    product="$stage/export/Voxwing.app"
    codesign --verify -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$product"
else
    xcodebuild "${common[@]}" CONFIGURATION_BUILD_DIR="$stage/Products" CODE_SIGNING_ALLOWED=NO build
    product="$stage/Products/Voxwing.app"
    codesign --force --sign - --options runtime "$product/Contents/MacOS/voxwing-mcp"
    codesign --force --sign - --options runtime --entitlements App/Voxwing.entitlements "$product"
fi
scripts/verify-bundle.sh "$product"
zipname=Voxwing-macOS-arm64.zip
ditto -c -k --sequesterRsrc --keepParent "$product" "$stage/$zipname"
mv "$stage/$zipname" dist/
(cd dist && shasum -a 256 "$zipname" > "$zipname.sha256")
echo "Built dist/$zipname and dist/$zipname.sha256"
