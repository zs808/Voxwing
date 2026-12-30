#!/bin/bash
set -euo pipefail
if [[ $# == 0 || "$1" == --unpack ]]; then
    archive="$(cd "$(dirname "$0")/.." && pwd)/dist/Voxwing-macOS-arm64.zip"
    if [[ $# == 0 ]]; then
        unpack="$(mktemp -d)"
        trap 'rm -rf "$unpack"' EXIT
    else
        unpack="${2:?Provide a new directory for the verified app}"
        mkdir "$unpack"
    fi
    (cd "$(dirname "$archive")" && shasum -a 256 -c Voxwing-macOS-arm64.zip.sha256)
    ditto -x -k "$archive" "$unpack"
    app="$unpack/Voxwing.app"
else
    app="$1"
fi
[[ -d "$app" && ! -L "$app" ]] || { echo "Expected a Voxwing app bundle." >&2; exit 1; }
contents="$app/Contents"
codesign --verify --deep --strict --verbose=2 "$app"
for binary in Voxwing voxwing-mcp; do
    file="$contents/MacOS/$binary"
    [[ -x "$file" && "$(lipo -archs "$file")" == arm64 ]] || { echo "Expected arm64 $binary" >&2; exit 1; }
    codesign --verify --strict "$file"
    signature="$(codesign -dv --verbose=4 "$file" 2>&1)"
    grep -E '^CodeDirectory .*flags=.*[(,]runtime[,)]' <<< "$signature" >/dev/null || {
        echo "Missing hardened runtime for $binary" >&2; exit 1;
    }
done
test -s "$contents/Resources/AppIcon.icns"
test -s "$contents/Resources/Assets.car"
test -s "$contents/Resources/Licenses/Optional Models.txt"
exports="$(nm -gU "$contents/MacOS/Voxwing")"
for name in CreateSpeakerEmbeddingExtractor SpeakerEmbeddingExtractorDim DestroySpeakerEmbeddingExtractor \
    SpeakerEmbeddingExtractorCreateStream OnlineStreamAcceptWaveform OnlineStreamInputFinished \
    SpeakerEmbeddingExtractorIsReady SpeakerEmbeddingExtractorComputeEmbedding \
    SpeakerEmbeddingExtractorDestroyEmbedding DestroyOnlineStream; do
    grep -F " _SherpaOnnx$name" <<< "$exports" >/dev/null || { echo "Missing voice runtime symbol $name"; exit 1; }
done
for label in Voxwing FluidAudio VBx fastcluster sherpa-onnx ONNXRuntime ONNXRuntime-ThirdParty; do
    test -s "$contents/Resources/Licenses/$label.txt"
done
plutil -lint "$contents/Info.plist" "$contents/Resources/PrivacyInfo.xcprivacy"
[[ "$(plutil -extract CFBundleIdentifier raw "$contents/Info.plist")" == com.robinvivant.Voxwing ]] || {
    echo "Unexpected bundle identifier." >&2; exit 1;
}
for key in NSMicrophoneUsageDescription NSAudioCaptureUsageDescription NSCalendarsFullAccessUsageDescription; do
    plutil -extract "$key" raw "$contents/Info.plist" >/dev/null
done
plist="$(mktemp)"
trap 'rm -f "$plist"' EXIT
codesign -d --xml --entitlements - "$app" >"$plist" 2>/dev/null
plutil -lint -s "$plist"
for key in com.apple.security.device.audio-input com.apple.security.personal-information.calendars; do
    [[ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist")" == true ]] || {
        echo "Missing required entitlement $key" >&2; exit 1;
    }
done
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.get-task-allow' "$plist" 2>/dev/null || true)" == true ]]; then
    echo "Debug entitlement found in release app." >&2
    exit 1
fi
models="$(find "$app" \( -iname '*.mlmodelc' -o -iname '*.mlmodel' -o -iname '*.mlpackage' -o -iname '*.gguf' \
    -o -iname '*.safetensors' -o -iname '*.onnx' -o -iname '*.tflite' \) -print)"
if [[ -n "$models" ]]; then
    echo "Model files found in app bundle." >&2
    exit 1
fi
"$contents/MacOS/voxwing-mcp" --version
echo "Verified signed arm64 app and helper."
