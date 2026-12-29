#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
bin=Splack.app/Contents/MacOS
mkdir -p "$bin" .build/helpers
# Stable input paths and incremental builds preserve Keychain access for unchanged helpers.
for helper in slack google; do
    set -- src/helpers/"$helper"/*.swift src/helpers/KeychainPolicy.swift
    for source in scripts/build-helpers.sh "$@"; do
        if [ ! -x "$bin/$helper" ] || [ "$source" -nt "$bin/$helper" ]; then
            swiftc -target arm64-apple-macosx15.0 -O "$@" -o ".build/helpers/$helper"
            mv ".build/helpers/$helper" "$bin/$helper"
            break
        fi
    done
done
