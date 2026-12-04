#!/bin/sh
# Builds the SwiftUI app into a signed .app bundle and runs it. The bundle is
# what lets macOS route the rustga-tracking: callback back here, which
# MangaBaka sign-in needs; a bare SwiftPM executable cannot receive it.
set -eu
cd "$(dirname "$0")/.."

cargo build -p rustga-ffi
swift build --package-path apple

# The Dock and the app switcher read an .icns; build one from the PNG kept in
# the repository when it is missing or stale.
icon=apple/AppIcon.icns
if [ ! -f "$icon" ] || [ apple/AppIcon.png -nt "$icon" ]; then
  iconset="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$iconset"
  for size in 16 32 128 256 512; do
    sips -z "$size" "$size" apple/AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -z $((size * 2)) $((size * 2)) apple/AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
  done
  # Keep going without an icon rather than failing the launch, but say so:
  # a silent failure leaves the Dock showing whatever icon it had before.
  if ! iconutil -c icns "$iconset" -o "$icon" >/dev/null 2>&1; then
    echo "warning: could not rebuild AppIcon.icns; the previous icon stays" >&2
  fi
  rm -rf "$(dirname "$iconset")"
fi

app=apple/.build/Rustga.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp apple/MacAppInfo.plist "$app/Contents/Info.plist"
if [ -f "$icon" ]; then
  cp "$icon" "$app/Contents/Resources/AppIcon.icns"
fi
cp apple/.build/debug/Rustga "$app/Contents/MacOS/Rustga"
# Ad-hoc signing is enough for local use and keeps the Keychain item stable.
codesign --force --sign - "$app" >/dev/null

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app" >/dev/null 2>&1 || true
# A terminal launch restores AppKit's saved session, which after a kill can
# say "no windows", leaving the app running with nothing on screen. Ignoring
# that state makes the launch always open its window; a normal launch from
# Finder or `open` is unaffected.
exec "$app/Contents/MacOS/Rustga" -ApplePersistenceIgnoreState YES
