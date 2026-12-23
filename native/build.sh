#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="${SUITING_APP:-../随听.app}"
flags=(-O)
if [[ "${SUITING_SILENT_TEST:-}" = 1 ]]; then
    flags+=("-DSILENT_UI_TEST")
fi
target="arm64-apple-macosx14.0"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# Build separately so a failed rebuild leaves the previous bundle intact.
targetApp="$app"
app="$scratch/随听.app"
mkdir -p "$scratch/Suiting.iconset" "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc -swift-version 5 -target "$target" Artwork.swift tools/Icon.swift -o "$scratch/make-icon"
"$scratch/make-icon" "$scratch/Suiting.iconset"
iconutil --convert icns "$scratch/Suiting.iconset" -o "$app/Contents/Resources/Suiting.icns"
swiftc -swift-version 5 -target "$target" "${flags[@]}" ./*.swift -o "$scratch/Suiting"
cp Info.plist "$app/Contents/"
# The public source build uses the built-in drawn covers and headphone icons.
swiftc -O -swift-version 5 -target "$target" MusicPreview.swift tools/Opening.swift -o "$scratch/opening"
"$scratch/opening" "$scratch/Opening.wav"
cp "$scratch/Opening.wav" "$app/Contents/Resources/Opening.wav"
if [[ "${SUITING_SILENT_TEST:-}" = 1 ]]; then
    plutil -replace CFBundleIdentifier -string local.suiting.Test "$app/Contents/Info.plist"
    plutil -replace CFBundleName -string SuitingTest "$app/Contents/Info.plist"
    plutil -replace CFBundleDisplayName -string SuitingTest "$app/Contents/Info.plist"
fi
mv "$scratch/Suiting" "$app/Contents/MacOS/Suiting"
codesign --force -s - "$app"
codesign --verify --strict "$app"
# Never merge old model workers or other stale payloads into the signed app.
mkdir -p "$(dirname "$targetApp")"
if [[ -L "$targetApp" || "$targetApp" != *.app ]]; then
    echo "请指定 .app 输出路径。" >&2
    exit 1
fi
if [[ -e "$targetApp" ]]; then
    backup=$(mktemp -d "$targetApp.previous.XXXXXXXX")
    mv "$targetApp" "$backup/"
    echo "旧版应用已保留在 $backup" >&2
fi
mv "$app" "$targetApp"
