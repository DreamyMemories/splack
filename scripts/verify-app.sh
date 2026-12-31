#!/bin/sh
# Check a packaged Splack.app: signature, executables, architecture and minimum macOS.
set -eu
app=${1:?Usage: verify-app.sh path/to/Splack.app}
codesign --verify --deep --strict "$app"
test -s "$app/Contents/Resources/BloodDrop.wav"
if [ -n "${SPLACK_GOOGLE_CLIENT_ID:-}" ]; then
    printf '%s' "$SPLACK_GOOGLE_CLIENT_ID" | cmp -s - "$app/Contents/Resources/GoogleClientID"
fi
notes="$app/Contents/Resources/WhatsNew.json"
info="$app/Contents/Info.plist"
test "$(plutil -extract version raw "$notes")" = "$(plutil -extract CFBundleShortVersionString raw "$info")"
test "$(plutil -extract build raw "$notes")" = "$(plutil -extract CFBundleVersion raw "$info")"
plutil -extract changes.0.title raw -expect string "$notes" >/dev/null
history="$app/Contents/Resources/ReleaseHistory.json"
plutil -extract 0.version raw -expect string "$history" >/dev/null
plutil -extract 0.build raw -expect integer "$history" >/dev/null
plutil -extract 0.changes.0.title raw -expect string "$history" >/dev/null
for executable in Splack slack google links updater; do
    binary="$app/Contents/MacOS/$executable"
    test -x "$binary"
    lipo "$binary" -verify_arch arm64
    otool -l "$binary" | grep -Eq '^[[:space:]]*minos 15\.0$'
done
