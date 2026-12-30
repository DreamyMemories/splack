#!/bin/sh
# Offline tests for the updater and the release signing tool. They make their own keys and apps.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
dir=$(mktemp -d "$(pwd -P)/.build/updater-tests.XXXXXXXX")
cleanup() {
    # A failed test can leave a folder that refuses changes.
    chflags -R nouchg "$dir" 2>/dev/null || true
    chmod -RN "$dir" 2>/dev/null || true
    chmod -R u+w "$dir" 2>/dev/null || true
    rm -rf "$dir"
}
trap cleanup EXIT
mkdir "$dir/source" "$dir/tools" "$dir/work" "$dir/logs"
for source in src/helpers/updater/*.swift; do
    case "$source" in */main.swift) ;; *) cp "$source" "$dir/source/" ;; esac
done
cp tests/helpers/updater_launcher.swift "$dir/source/"
cp tests/helpers/updater_tests.swift "$dir/main.swift"

# The test apps and test binaries do not depend on each other; build them together.
(
    clang -target arm64-apple-macosx15.0 -Wall -Werror tests/helpers/updater_app.c \
        -o "$dir/tools/Splack"
) > "$dir/logs/app.log" 2>&1 &
app_pid=$!
(
    clang -target x86_64-apple-macosx15.0 -Wall -Werror tests/helpers/updater_app.c \
        -o "$dir/tools/Splack-x86_64"
) > "$dir/logs/app-x86_64.log" 2>&1 &
x86_pid=$!
(
    swiftc -target arm64-apple-macosx15.0 -swift-version 6 -D UPDATER_TESTS \
        "$dir"/source/*.swift src/helpers/updater/main.swift tests/helpers/updater_hooks.swift \
        -o "$dir/tools/updater"
) > "$dir/logs/updater.log" 2>&1 &
updater_pid=$!
# The test script keeps its state in globals, like the other suites, so only it uses Swift 5 mode.
(
    swiftc -target arm64-apple-macosx15.0 -swift-version 5 \
        "$dir"/source/*.swift scripts/release/Signer.swift "$dir/main.swift" \
        -module-name main -o "$dir/test"
) > "$dir/logs/test.log" 2>&1 &
test_pid=$!

status=0
wait_build() {
    pid=$1
    log=$2
    rc=0
    wait "$pid" || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "Updater build failed: $log" >&2
        cat "$log" >&2
        status=1
    fi
}
wait_build "$app_pid" "$dir/logs/app.log"
wait_build "$x86_pid" "$dir/logs/app-x86_64.log"
wait_build "$updater_pid" "$dir/logs/updater.log"
wait_build "$test_pid" "$dir/logs/test.log"
if [ "$status" -ne 0 ]; then exit 1; fi

# An optimized updater with a pinned key, built like the one in a release.
key=$("$dir/test" key "$dir/tools/signing-key")
mkdir "$dir/pinned"
cp src/helpers/updater/*.swift "$dir/pinned/"
printf 'enum ReleaseKey {\n    static let pinned: [String] = ["%s"]\n}\n' "$key" > "$dir/pinned/ReleaseKey.swift"
swiftc -target arm64-apple-macosx15.0 -swift-version 6 -O "$dir"/pinned/*.swift -o "$dir/tools/updater-pinned"
"$dir/test" "$dir/tools" "$dir/work"
