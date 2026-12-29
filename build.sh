#!/bin/sh
set -eu
cd "$(dirname "$0")"
export PATH="$HOME/.blood/bin:$PATH"
app=Splack.app/Contents
mkdir -p "$app/MacOS" "$app/Resources"
blood check
blood lint
blood test
blood build -o "$app/MacOS/Splack"
sh scripts/build-helpers.sh
cp resources/Info.plist "$app/Info.plist"
cp resources/Splack.icns resources/Mark.png "$app/Resources/"
mkdir -p "$app/Resources/notices/blood" "$app/Resources/docs"
cp notices/blood/* "$app/Resources/notices/blood/"
cp notices/README.md notices/LICENSE.* "$app/Resources/notices/"
cp docs/THEMES.md "$app/Resources/docs/"
identity=${SPLACK_SIGN_IDENTITY:--}
for helper in slack google; do
    codesign --force --options runtime --sign "$identity" --identifier "local.splack.desktop.$helper" "$app/MacOS/$helper"
done
codesign --force --options runtime --sign "$identity" Splack.app
codesign --verify --strict --deep Splack.app
