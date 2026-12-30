#!/bin/sh
# Check a packaged Splack.app: signature, executables, architecture and minimum macOS.
set -eu
app=${1:?Usage: verify-app.sh path/to/Splack.app}
codesign --verify --deep --strict "$app"
test -s "$app/Contents/Resources/BloodDrop.wav"
for executable in Splack slack google links updater; do
    binary="$app/Contents/MacOS/$executable"
    test -x "$binary"
    lipo "$binary" -verify_arch arm64
    otool -l "$binary" | grep -Eq '^[[:space:]]*minos 15\.0$'
done
