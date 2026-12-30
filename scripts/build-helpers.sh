#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
bin=${1:-Splack.app/Contents/MacOS}
mkdir -p "$bin" .build/helpers
# Stable input paths and incremental builds preserve Keychain access for unchanged helpers.
jobs=""
for helper in slack google links updater; do
    case "$helper" in
        links)
            # Link previews share only the Keychain policy with the account helpers.
            set -- src/helpers/links/*.swift src/helpers/KeychainPolicy.swift
            ;;
        updater)
            # The updater shares nothing with the account helpers.
            set -- src/helpers/updater/*.swift
            ;;
        *)
            set -- src/helpers/"$helper"/*.swift src/helpers/*.swift
            ;;
    esac
    rebuild=0
    for source in scripts/build-helpers.sh "$@"; do
        if [ ! -x ".build/helpers/$helper" ] || [ "$source" -nt ".build/helpers/$helper" ]; then
            rebuild=1
            break
        fi
    done
    if [ "$rebuild" -eq 1 ]; then
        log=".build/helpers/$helper.build.log"
        if [ "$helper" = updater ]; then
            (
                swiftc -swift-version 6 -target arm64-apple-macosx15.0 -O -whole-module-optimization \
                    src/helpers/updater/*.swift -o .build/helpers/updater.new &&
                mv .build/helpers/updater.new .build/helpers/updater
            ) > "$log" 2>&1 &
        else
            (
                swiftc -target arm64-apple-macosx15.0 -O -whole-module-optimization \
                    "$@" -o ".build/helpers/$helper.new" &&
                mv ".build/helpers/$helper.new" ".build/helpers/$helper"
            ) > "$log" 2>&1 &
        fi
        jobs="$jobs $helper:$!"
    fi
done

status=0
for job in $jobs; do
    helper=${job%%:*}
    pid=${job#*:}
    rc=0
    wait "$pid" || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "Failed to build helper: $helper" >&2
        cat ".build/helpers/$helper.build.log" >&2
        status=1
    fi
done
if [ "$status" -ne 0 ]; then exit 1; fi

for helper in slack google links updater; do
    rm -f ".build/helpers/$helper.build.log"
    cp ".build/helpers/$helper" "$bin/$helper"
done
