#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
identity="${SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    identity=$(security find-identity -v -p codesigning | awk '/"Apple Development: / {print $2}')
    if [[ ! "$identity" =~ ^[A-Fa-f0-9]{40}$ ]]; then
        echo "Expected one valid Apple Development identity. Configure Xcode or set SIGN_IDENTITY explicitly." >&2
        exit 1
    fi
fi
swift build --disable-sandbox -c release
bin="$(swift build --disable-sandbox -c release --show-bin-path)"
stage=$(mktemp -d .build/sign.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/Dictate.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/Dictate" "$app/Contents/MacOS/Dictate"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
swift Scripts/Icon.swift .build/Dictate.iconset
iconutil -c icns .build/Dictate.iconset -o "$app/Contents/Resources/Dictate.icns"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign "$identity" --timestamp=none "$app"
codesign --verify --strict --verbose "$app"
ditto "$app" Dictate.app
codesign --verify --strict --verbose Dictate.app
