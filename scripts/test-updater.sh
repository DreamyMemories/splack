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
mkdir "$dir/source" "$dir/tools" "$dir/work"
for source in src/helpers/updater/*.swift; do
    case "$source" in */main.swift) ;; *) cp "$source" "$dir/source/" ;; esac
done
cp tests/helpers/updater_launcher.swift "$dir/source/"
swift="swiftc -target arm64-apple-macosx15.0"
clang -target arm64-apple-macosx15.0 -Wall -Werror tests/helpers/updater_app.c -o "$dir/tools/Splack"
clang -target x86_64-apple-macosx15.0 -Wall -Werror tests/helpers/updater_app.c -o "$dir/tools/Splack-x86_64"
$swift -swift-version 6 -D UPDATER_TESTS "$dir"/source/*.swift src/helpers/updater/main.swift tests/helpers/updater_hooks.swift -o "$dir/tools/updater"
cp tests/helpers/updater_tests.swift "$dir/main.swift"
# The test script keeps its state in globals, like the other suites, so only it uses Swift 5 mode.
$swift -swift-version 5 "$dir"/source/*.swift scripts/release/Signer.swift "$dir/main.swift" -module-name main -o "$dir/test"
# An optimized updater with a pinned key, built like the one in a release.
key=$("$dir/test" key "$dir/tools/signing-key")
mkdir "$dir/pinned"
cp src/helpers/updater/*.swift "$dir/pinned/"
printf 'enum ReleaseKey {\n    static let pinned: [String] = ["%s"]\n}\n' "$key" > "$dir/pinned/ReleaseKey.swift"
$swift -swift-version 6 -O "$dir"/pinned/*.swift -o "$dir/tools/updater-pinned"
"$dir/test" "$dir/tools" "$dir/work"
