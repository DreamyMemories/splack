#!/bin/sh
# Compile each helper with its own fake HTTP, Keychain and cache implementations.
set -eu
cd "$(dirname "$0")"
mkdir -p .build
dir=$(mktemp -d .build/fixtures.XXXXXXXX)
trap 'rm -rf "$dir"' EXIT
for suite in slack slack_feature; do
    sed '/^let output = await run/,$d' slack.swift > "$dir/main.swift"
    cat "${suite}_tests.swift" >> "$dir/main.swift"
    swiftc -D SLACK_TESTS "$dir/main.swift" slack_features.swift KeychainPolicy.swift -o "$dir/test"
    "$dir/test"
done
cat google.swift google_tests.swift > "$dir/main.swift"
swiftc -D GOOGLE_TESTS "$dir/main.swift" KeychainPolicy.swift -o "$dir/test"
"$dir/test"
