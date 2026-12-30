#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
bin=${1:-Splack.app/Contents/MacOS}
mkdir -p "$bin" .build/helpers
# Stable input paths and incremental builds preserve Keychain access for unchanged helpers.
for helper in slack google; do
    set -- src/helpers/"$helper"/*.swift src/helpers/*.swift
    for source in scripts/build-helpers.sh "$@"; do
        if [ ! -x ".build/helpers/$helper" ] || [ "$source" -nt ".build/helpers/$helper" ]; then
            swiftc -target arm64-apple-macosx15.0 -O "$@" -o ".build/helpers/$helper.new"
            mv ".build/helpers/$helper.new" ".build/helpers/$helper"
            break
        fi
    done
    cp ".build/helpers/$helper" "$bin/$helper"
done
