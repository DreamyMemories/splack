#!/bin/sh
# Compile each helper with its own fake HTTP, Keychain and cache implementations.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
dir=$(mktemp -d .build/fixtures.XXXXXXXX)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir/logs" "$dir/slack-mod" "$dir/google-mod" "$dir/slack-src" "$dir/google-src"

# Bound concurrent compilations and test runs by the CPU count.
cpus=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
case "$cpus" in ''|*[!0-9]*|0) cpus=4 ;; esac

active=0
active_names=""
all_names=""
failed=0

launch() {
    name=$1
    shift
    case " $all_names " in *" $name "*) ;; *) all_names="$all_names $name" ;; esac
    log="$dir/logs/$name.log"
    (
        if "$@" > "$log" 2>&1; then rc=0; else rc=$?; fi
        printf '%s\n' "$rc" > "$dir/logs/$name.status.tmp"
        mv "$dir/logs/$name.status.tmp" "$dir/logs/$name.status"
        exit "$rc"
    ) &
    printf '%s\n' "$!" > "$dir/logs/$name.pid"
    active=$((active + 1))
    active_names="$active_names $name"
}

reap() {
    remaining=""
    for name in $active_names; do
        if [ -f "$dir/logs/$name.status" ]; then
            pid=$(cat "$dir/logs/$name.pid")
            if wait "$pid"; then rc=0; else rc=$?; fi
            if [ "$rc" -ne 0 ]; then failed=1; fi
            active=$((active - 1))
        else
            remaining="$remaining $name"
        fi
    done
    active_names=$remaining
}

wait_for_slot() {
    while [ "$active" -ge "$cpus" ]; do
        reap
        if [ "$active" -ge "$cpus" ]; then sleep 0.05; fi
    done
}

drain() {
    while [ "$active" -gt 0 ]; do
        reap
        if [ "$active" -gt 0 ]; then sleep 0.05; fi
    done
}

print_logs() {
    for name in $all_names; do
        printf '\n=== %s ===\n' "$name"
        cat "$dir/logs/$name.log"
    done
}

# Compile the shared helper sources once per provider as a testable module. Each
# suite then compiles and runs against it in its own process and directory.
strip_cli_entry() {
    awk -v name="$1" '
        $0 == "#if !" name "_TESTS" { skip=1; depth=0; next }
        skip {
            if ($0 ~ /^#if /) depth++
            else if ($0 == "#endif") {
                if (depth == 0) skip=0
                else depth--
            }
            next
        }
        { print }
    ' "$2" > "$3"
}

build_slack_module() {
    strip_cli_entry SLACK src/helpers/slack/main.swift "$dir/slack-src/slack_main.swift"
    swiftc -D SLACK_TESTS -enable-testing -emit-module \
        -emit-module-path "$dir/slack-mod/SlackTestSupport.swiftmodule" \
        -module-name SlackTestSupport -c -whole-module-optimization \
        "$dir/slack-src/slack_main.swift" \
        src/helpers/slack/features.swift src/helpers/slack/sync.swift \
        src/helpers/slack/thumbnails.swift src/helpers/*.swift \
        -o "$dir/slack-mod/SlackTestSupport.o"
}

build_google_module() {
    strip_cli_entry GOOGLE src/helpers/google/main.swift "$dir/google-src/google_main.swift"
    swiftc -D GOOGLE_TESTS -enable-testing -emit-module \
        -emit-module-path "$dir/google-mod/GoogleTestSupport.swiftmodule" \
        -module-name GoogleTestSupport -c -whole-module-optimization \
        "$dir/google-src/google_main.swift" src/helpers/google/check.swift src/helpers/google/sync.swift \
        src/helpers/google/svg.swift src/helpers/google/thumbnails.swift \
        src/helpers/*.swift -o "$dir/google-mod/GoogleTestSupport.o"
}

run_slack_suite() {
    suite=$1
    mkdir -p "$dir/slack-$suite"
    {
        printf '@testable import SlackTestSupport\n'
        grep '^import ' src/helpers/slack/main.swift
        # AppKit's Quickdraw also declares Picture; prefer the helper's own type.
        printf 'typealias Picture = SlackTestSupport.Picture\n'
        cat "tests/helpers/${suite}_tests.swift"
    } > "$dir/slack-$suite/main.swift"
    swiftc -D SLACK_TESTS -I "$dir/slack-mod" "$dir/slack-$suite/main.swift" \
        "$dir/slack-mod/SlackTestSupport.o" -o "$dir/slack-$suite/test"
    "$dir/slack-$suite/test"
}

run_google_suite() {
    suite=$1
    mkdir -p "$dir/google-$suite"
    {
        printf '@testable import GoogleTestSupport\n'
        grep '^import ' src/helpers/google/main.swift
        cat "tests/helpers/${suite}_tests.swift"
    } > "$dir/google-$suite/main.swift"
    swiftc -D GOOGLE_TESTS -I "$dir/google-mod" "$dir/google-$suite/main.swift" \
        "$dir/google-mod/GoogleTestSupport.o" -o "$dir/google-$suite/test"
    "$dir/google-$suite/test"
}

# The notification bridge against a fake notification center. It plays nothing and asks for nothing.
run_notify() {
    mkdir -p "$dir/notify"
    clang -fobjc-arc -Wall -Wextra -Werror -mmacosx-version-min=15.0 -D SPLACK_NOTIFY_TESTS tests/helpers/notify_tests.m \
        -framework AppKit -framework AVFoundation -framework UserNotifications -o "$dir/notify/notify"
    "$dir/notify/notify" "$dir/notify"
}

run_links() {
    mkdir -p "$dir/links"
    cat src/helpers/links/main.swift tests/helpers/links_tests.swift > "$dir/links/main.swift"
    swiftc -D LINKS_TESTS "$dir/links/main.swift" src/helpers/KeychainPolicy.swift -o "$dir/links/test"
    "$dir/links/test"
}

run_updater() {
    sh scripts/test-updater.sh
}

# Build the shared provider modules first; the suites depend on them.
launch slack-module build_slack_module
launch google-module build_google_module
drain
if [ "$failed" -ne 0 ]; then
    print_logs >&2
    echo "Helper test modules failed to compile" >&2
    exit 1
fi

failed=0
# Start the long updater tests first so it overlaps all the other suites.
wait_for_slot; launch updater run_updater
wait_for_slot; launch notify run_notify
wait_for_slot; launch links run_links
for suite in slack slack_feature slack_thumbnail shots state slot; do
    wait_for_slot
    launch "slack-$suite" run_slack_suite "$suite"
done
for suite in google google_check google_thumbnail state slot; do
    wait_for_slot
    launch "google-$suite" run_google_suite "$suite"
done
drain

print_logs
if [ "$failed" -ne 0 ]; then
    echo "One or more helper test suites failed" >&2
    exit 1
fi
