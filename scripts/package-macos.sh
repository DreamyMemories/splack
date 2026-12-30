#!/bin/sh
# Build a release ZIP and disk image, optionally labelled with the Git commit for CI.
set -eu
cd "$(dirname "$0")/.."
suffix=${1:-}
case "$suffix" in
    *[!0-9a-f]*) echo "Expected a Git commit in hexadecimal" >&2; exit 2 ;;
esac

mkdir -p .build
logs=$(mktemp -d .build/package-logs.XXXXXXXX)
stage=
cleanup() {
    if [ -n "$stage" ]; then rm -rf "$stage"; fi
    rm -rf "$logs"
}
trap cleanup EXIT

# Tests only touch .build/fixtures.* and .build/updater-tests.*; build.sh only
# touches Blood, .build/helpers, .build/bundle.* and Splack.app. Run them together.
sh scripts/test-helpers.sh > "$logs/test-helpers.log" 2>&1 &
tests_pid=$!
sh build.sh > "$logs/build.log" 2>&1 &
build_pid=$!
status=0
if ! wait "$tests_pid"; then
    echo "Helper tests failed:" >&2
    cat "$logs/test-helpers.log" >&2
    status=1
fi
if ! wait "$build_pid"; then
    echo "Build failed:" >&2
    cat "$logs/build.log" >&2
    status=1
fi
if [ "$status" -ne 0 ]; then exit 1; fi

version=$(plutil -extract CFBundleShortVersionString raw resources/Info.plist)
base="Splack-$version${suffix:+-$suffix}-macos-arm64"
name=$base.zip
mkdir -p dist
stage=$(mktemp -d .build/archive.XXXXXXXX)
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
