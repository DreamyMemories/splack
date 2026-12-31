#!/bin/sh
set -eu
cd "$(dirname "$0")"
export PATH="$HOME/.blood/bin:$PATH"
# Only a public Desktop client ID belongs in a distributable app. Reject
# pasted configuration files, secrets and multi-line values before building.
google_id=${SPLACK_GOOGLE_CLIENT_ID:-}
unset SPLACK_GOOGLE_CLIENT_ID
if [ -n "$google_id" ]; then
    prefix=${google_id%.apps.googleusercontent.com}
    case "$prefix" in
        ''|*[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-]*) valid=no ;;
        *) valid=yes ;;
    esac
    if [ "$valid" != yes ] || [ "$prefix" = "$google_id" ] || [ "${#prefix}" -gt 200 ]; then
        echo "SPLACK_GOOGLE_CLIENT_ID must be a Desktop client ID ending in .apps.googleusercontent.com." >&2
        exit 2
    fi
fi
blood check
blood lint
blood test
# Assemble a clean bundle every time. Leftover resources or executables
# from an older build must not be signed into a release.
mkdir -p .build
stage=$(mktemp -d .build/bundle.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app=$stage/Splack.app/Contents
mkdir -p "$app/MacOS" "$app/Resources"
blood build --release --opt=z --lto=full -o "$app/MacOS/Splack" > "$stage/blood-build.log" 2>&1 &
blood_pid=$!
sh scripts/build-helpers.sh "$app/MacOS" > "$stage/helpers-build.log" 2>&1 &
helpers_pid=$!
status=0
if ! wait "$blood_pid"; then
    echo "Blood build failed:" >&2
    cat "$stage/blood-build.log" >&2
    status=1
fi
if ! wait "$helpers_pid"; then
    echo "Helper build failed:" >&2
    cat "$stage/helpers-build.log" >&2
    status=1
fi
if [ "$status" -ne 0 ]; then exit 1; fi
# Strip symbols before signing; codesign writes a fresh signature after this.
for binary in Splack slack google links updater; do
    strip "$app/MacOS/$binary" 2>/dev/null
done
cp resources/Info.plist "$app/Info.plist"
cp resources/Splack.icns resources/Mark.png resources/BloodDrop.wav resources/ReleaseHistory.json "$app/Resources/"
if [ -n "$google_id" ]; then
    printf '%s' "$google_id" > "$app/Resources/GoogleClientID"
fi
plutil -insert build -integer "$(plutil -extract CFBundleVersion raw "$app/Info.plist")" \
    -o "$app/Resources/WhatsNew.json" resources/WhatsNew.json
mkdir -p "$app/Resources/notices/blood" "$app/Resources/docs"
cp notices/blood/* "$app/Resources/notices/blood/"
cp notices/README.md notices/LICENSE.* "$app/Resources/notices/"
cp docs/THEMES.md "$app/Resources/docs/"
identity=${SPLACK_SIGN_IDENTITY:--}
for helper in slack google links updater; do
    codesign --force --options runtime --sign "$identity" --identifier "local.splack.desktop.$helper" "$app/MacOS/$helper"
done
codesign --force --options runtime --sign "$identity" "$stage/Splack.app"
SPLACK_GOOGLE_CLIENT_ID="$google_id" sh scripts/verify-app.sh "$stage/Splack.app"
if [ -e Splack.app ]; then mv Splack.app "$stage/old.app"; fi
if ! mv "$stage/Splack.app" Splack.app; then
    if [ -d "$stage/old.app" ]; then mv "$stage/old.app" Splack.app; fi
    exit 1
fi
