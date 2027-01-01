#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

opt_app=""
if [ "$#" -gt 0 ]; then
    [ "$#" -eq 1 ] && [ -n "${HOMEBREW_PREFIX:-}" ] && \
        [ "$1" = "$HOMEBREW_PREFIX/opt/bacchetta/libexec/Bacchetta.app" ] || exit 64
    opt_app=$1
    # Homebrew already sandboxes the build. macOS rejects a nested SwiftPM sandbox.
    set -- --disable-sandbox
fi
swift build "$@" -c release
bin=$(swift build "$@" -c release --show-bin-path)
app="$PWD/.build/Bacchetta.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers"
install -m 755 "$bin/BacchettaMenu" "$app/Contents/MacOS/BacchettaMenu"
install -m 755 "$bin/bacchetta" "$app/Contents/Helpers/bacchetta"
install -m 644 Sources/Menu/Info.plist "$app/Contents/Info.plist"
strip -S "$app/Contents/MacOS/BacchettaMenu" "$app/Contents/Helpers/bacchetta"
if [ -n "$opt_app" ]; then
    plutil -insert BacchettaOptApp -string "$opt_app" "$app/Contents/Info.plist"
fi
plutil -lint "$app/Contents/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")
if [ "$("$bin/bacchetta" --version)" != "$version" ]; then
    echo "The app and CLI versions differ" >&2
    exit 1
fi
codesign --force --sign - --identifier dev.tomyf.bacchetta.cli "$app/Contents/Helpers/bacchetta"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
