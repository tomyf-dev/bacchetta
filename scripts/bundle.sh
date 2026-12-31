#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

swift build -c release
bin=$(swift build -c release --show-bin-path)
app="$PWD/.build/Bacchetta.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers"
install -m 755 "$bin/BacchettaMenu" "$app/Contents/MacOS/BacchettaMenu"
install -m 755 "$bin/bacchetta" "$app/Contents/Helpers/bacchetta"
install -m 644 scripts/info.plist "$app/Contents/Info.plist"
strip -S "$app/Contents/MacOS/BacchettaMenu" "$app/Contents/Helpers/bacchetta"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --identifier dev.tomyf.bacchetta.cli "$app/Contents/Helpers/bacchetta"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
