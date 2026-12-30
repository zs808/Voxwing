#!/bin/bash
# Install only an already verified build. Keep the previous app for rollback.
set -euo pipefail
cd "$(dirname "$0")/.."
target="${VOXWING_APPLICATIONS:-/Applications}"
[[ -d "$target" && -w "$target" ]] || { echo "Set VOXWING_APPLICATIONS to a writable Applications directory." >&2; exit 1; }
[[ -f dist/Voxwing-macOS-arm64.zip ]] || scripts/build.sh
dest="$target/Voxwing.app"
temp="$(mktemp -d "$target/.voxwing-install.XXXXXXXX")"
trap 'rm -rf "$temp"' EXIT
scripts/verify-bundle.sh --unpack "$temp/new"
if [[ -e "$dest" || "${VOXWING_NO_OPEN:-0}" != 1 ]] && pgrep -x Voxwing >/dev/null; then
    echo "Finish any recording and quit Voxwing before replacing it." >&2
    exit 1
fi
if [[ -e "$dest" || -L "$dest" ]]; then
    [[ ! -L "$dest" && "$(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist")" == com.robinvivant.Voxwing ]] || {
        echo "The target is not a Voxwing app. Leaving it unchanged." >&2; exit 1
    }
fi
if [[ -d "$dest" ]]; then
    mkdir -p .build
    backup="$(mktemp -d "$PWD/.build/previous.XXXXXXXX")/Voxwing.app.zip"
    ditto -c -k --sequesterRsrc --keepParent "$dest" "$backup"
    unzip -tq "$backup"
    echo "Previous app saved in $backup"
    if pgrep -x Voxwing >/dev/null; then
        echo "Quit Voxwing before replacing it." >&2
        exit 1
    fi
    mv "$dest" "$temp/previous.app"
fi
if ! mv "$temp/new/Voxwing.app" "$dest"; then
    if [[ -d "$temp/previous.app" && ! -e "$dest" ]]; then mv "$temp/previous.app" "$dest"; fi
    exit 1
fi
codesign --verify --deep --strict "$dest"
echo "Installed $dest"
if [[ "${VOXWING_NO_OPEN:-0}" != 1 ]]; then
    env -i HOME="$HOME" USER="$USER" LOGNAME="$LOGNAME" PATH=/usr/bin:/bin /usr/bin/open -a "$dest"
fi
