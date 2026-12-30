#!/bin/sh
# Build a release ZIP and disk image, optionally labelled with the Git commit for CI.
set -eu
cd "$(dirname "$0")/.."
suffix=${1:-}
case "$suffix" in
    *[!0-9a-f]*) echo "Expected a Git commit in hexadecimal" >&2; exit 2 ;;
esac

sh scripts/test-helpers.sh
sh build.sh
version=$(plutil -extract CFBundleShortVersionString raw resources/Info.plist)
base="Splack-$version${suffix:+-$suffix}-macos-arm64"
name=$base.zip
mkdir -p dist
stage=$(mktemp -d .build/archive.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
ditto -c -k --norsrc --noextattr --noacl --keepParent Splack.app "$stage/$name"
ditto -x -k "$stage/$name" "$stage/unpacked"
app="$stage/unpacked/Splack.app"
sh scripts/verify-app.sh "$app"
# The disk image carries the exact bundle that came out of the ZIP.
sh scripts/package-dmg.sh "$app" "$stage/$base.dmg"
mv "$stage/$name" "$stage/$base.dmg" "$stage/$base.dmg.sha256" dist/
(
    cd dist
    shasum -a 256 "$name" > "$name.sha256"
    shasum -a 256 -c "$name.sha256"
)
