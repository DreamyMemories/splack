#!/bin/sh
# Sign a packaged release on a maintainer's Mac. It works offline and publishes nothing.
# Usage: sh scripts/sign-release.sh create-key | public-key | sign ZIP [TEAM] | verify JSON ZIP
set -eu
root=$(cd "$(dirname "$0")/.." && pwd -P)
umask 077
mkdir -p "$root/.build"
dir=$(mktemp -d "$root/.build/sign.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
for source in "$root"/src/helpers/updater/*.swift; do
    case "$source" in */main.swift) continue ;; esac
    cp "$source" "$dir/"
done
cp "$root"/scripts/release/*.swift "$dir/"
# Compile each time, so the pinned key always comes from this checkout.
swiftc -swift-version 6 -target arm64-apple-macosx15.0 -suppress-warnings "$dir"/*.swift -o "$dir/sign-release"
"$dir/sign-release" "$@"
