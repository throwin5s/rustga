#!/bin/sh
# Builds the SwiftUI app into a signed .app bundle and runs it. The bundle is
# what lets macOS route the rustga-tracking: callback back here, which
# MangaBaka sign-in needs; a bare SwiftPM executable cannot receive it.
set -eu
cd "$(dirname "$0")/.."

cargo build -p rustga-ffi
swift build --package-path apple

app=apple/.build/Rustga.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp apple/MacAppInfo.plist "$app/Contents/Info.plist"
cp apple/.build/debug/Rustga "$app/Contents/MacOS/Rustga"
# Ad-hoc signing is enough for local use and keeps the Keychain item stable.
codesign --force --sign - "$app" >/dev/null

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app" >/dev/null 2>&1 || true
exec "$app/Contents/MacOS/Rustga"
