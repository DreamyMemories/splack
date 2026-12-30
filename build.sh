#!/bin/sh
set -eu
cd "$(dirname "$0")"
export PATH="$HOME/.blood/bin:$PATH"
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
blood build --release --opt=z --lto=full -o "$app/MacOS/Splack"
sh scripts/build-helpers.sh "$app/MacOS"
# Strip symbols before signing; codesign writes a fresh signature after this.
for binary in Splack slack google links updater; do
    strip "$app/MacOS/$binary" 2>/dev/null
done
cp resources/Info.plist "$app/Info.plist"
cp resources/Splack.icns resources/Mark.png resources/BloodDrop.wav "$app/Resources/"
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
sh scripts/verify-app.sh "$stage/Splack.app"
if [ -e Splack.app ]; then mv Splack.app "$stage/old.app"; fi
if ! mv "$stage/Splack.app" Splack.app; then
    if [ -d "$stage/old.app" ]; then mv "$stage/old.app" Splack.app; fi
    exit 1
fi
