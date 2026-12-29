#!/bin/sh
# Compile each helper with its own fake HTTP, Keychain and cache implementations.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
dir=$(mktemp -d .build/fixtures.XXXXXXXX)
trap 'rm -rf "$dir"' EXIT
for suite in slack slack_feature; do
    cat src/helpers/slack/main.swift "tests/helpers/${suite}_tests.swift" > "$dir/main.swift"
    swiftc -D SLACK_TESTS "$dir/main.swift" src/helpers/slack/features.swift src/helpers/KeychainPolicy.swift -o "$dir/test"
    "$dir/test"
done
cat src/helpers/google/main.swift tests/helpers/google_tests.swift > "$dir/main.swift"
swiftc -D GOOGLE_TESTS "$dir/main.swift" src/helpers/KeychainPolicy.swift -o "$dir/test"
"$dir/test"
