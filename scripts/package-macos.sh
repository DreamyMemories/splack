#!/bin/sh
# Build a release archive, optionally labelled with the Git commit for CI.
set -eu
cd "$(dirname "$0")/.."
suffix=${1:-}
case "$suffix" in
    *[!0-9a-f]*) echo "Expected a Git commit in hexadecimal" >&2; exit 2 ;;
esac

sh scripts/test-helpers.sh
sh build.sh
version=$(plutil -extract CFBundleShortVersionString raw resources/Info.plist)
name="Splack-$version${suffix:+-$suffix}-macos-arm64.zip"
mkdir -p dist
stage=$(mktemp -d .build/archive.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
ditto -c -k --norsrc --noextattr --noacl --keepParent Splack.app "$stage/$name"
ditto -x -k "$stage/$name" "$stage/unpacked"
app="$stage/unpacked/Splack.app"
codesign --verify --deep --strict "$app"
for executable in Splack slack google; do
    binary="$app/Contents/MacOS/$executable"
    test -x "$binary"
    lipo "$binary" -verify_arch arm64
    otool -l "$binary" | grep -Eq '^[[:space:]]*minos 15\.0$'
done
mv "$stage/$name" dist/
(
    cd dist
    shasum -a 256 "$name" > "$name.sha256"
    shasum -a 256 -c "$name.sha256"
)
