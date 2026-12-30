#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
bin=${1:-Splack.app/Contents/MacOS}
mkdir -p "$bin" .build/helpers
# Stable input paths and incremental builds preserve Keychain access for unchanged helpers.
for helper in slack google links; do
    set -- src/helpers/"$helper"/*.swift src/helpers/*.swift
    # Link previews share only the Keychain policy with the account helpers.
    if [ "$helper" = links ]; then set -- src/helpers/links/*.swift src/helpers/KeychainPolicy.swift; fi
    for source in scripts/build-helpers.sh "$@"; do
        if [ ! -x ".build/helpers/$helper" ] || [ "$source" -nt ".build/helpers/$helper" ]; then
            swiftc -target arm64-apple-macosx15.0 -O -whole-module-optimization "$@" -o ".build/helpers/$helper.new"
            mv ".build/helpers/$helper.new" ".build/helpers/$helper"
            break
        fi
    done
    cp ".build/helpers/$helper" "$bin/$helper"
done
# The updater shares nothing with the account helpers.
for source in scripts/build-helpers.sh src/helpers/updater/*.swift; do
    if [ ! -x .build/helpers/updater ] || [ "$source" -nt .build/helpers/updater ]; then
        swiftc -swift-version 6 -target arm64-apple-macosx15.0 -O -whole-module-optimization src/helpers/updater/*.swift -o .build/helpers/updater.new
        mv .build/helpers/updater.new .build/helpers/updater
        break
    fi
done
cp .build/helpers/updater "$bin/updater"
