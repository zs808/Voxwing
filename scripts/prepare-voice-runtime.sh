#!/bin/bash
# Fetch only the pinned native runtime. Speaker models are separate user downloads.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/VoiceRuntime
cache=".build/VoiceRuntime"
name="sherpa-onnx-v2.0.4-osx-arm64-static-no-tts-lib"
digest=c59422852f4af8d8efbc797785b9e0c0b09c973b2fc01020b375f33b08e71d2c
archive="$cache/$name.tar.bz2"
verify() { printf "%s  %s\n" "$digest" "$1" | shasum -a 256 -c - >/dev/null; }
stage="$(mktemp -d "$cache/tmp.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
if ! [[ -f "$archive" ]] || ! verify "$archive"; then
    curl --fail --location --retry 3 --max-time 240 --proto '=https' \
        "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/$name.tar.bz2" -o "$stage/archive"
    verify "$stage/archive"
    mv "$stage/archive" "$archive"
fi
tar -xjf "$archive" -C "$stage"
# Keep hardened runtime library validation intact, including ad hoc local builds.
libtool -static -no_warning_for_no_symbols -o "$stage/libVoiceModels.a" "$stage/$name/lib/"*.a
mv "$stage/libVoiceModels.a" "$cache/libVoiceModels.a"
