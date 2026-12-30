#!/bin/sh
# Compile each helper with its own fake HTTP, Keychain and cache implementations.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
dir=$(mktemp -d .build/fixtures.XXXXXXXX)
trap 'rm -rf "$dir"' EXIT
for suite in slack slack_feature slack_thumbnail shots state slot; do
    cat src/helpers/slack/main.swift "tests/helpers/${suite}_tests.swift" > "$dir/main.swift"
    swiftc -D SLACK_TESTS "$dir/main.swift" src/helpers/slack/features.swift src/helpers/slack/sync.swift src/helpers/slack/thumbnails.swift src/helpers/*.swift -o "$dir/test"
    "$dir/test"
done
# The notification bridge against a fake notification center. It plays nothing and asks for nothing.
clang -fobjc-arc -Wall -Wextra -Werror -mmacosx-version-min=15.0 -D SPLACK_NOTIFY_TESTS tests/helpers/notify_tests.m \
    -framework AppKit -framework AVFoundation -framework UserNotifications -o "$dir/notify"
"$dir/notify" "$dir"
for suite in google google_thumbnail state slot; do
    cat src/helpers/google/main.swift "tests/helpers/${suite}_tests.swift" > "$dir/main.swift"
    swiftc -D GOOGLE_TESTS "$dir/main.swift" src/helpers/google/sync.swift src/helpers/google/svg.swift src/helpers/google/thumbnails.swift src/helpers/*.swift -o "$dir/test"
    "$dir/test"
done
cat src/helpers/links/main.swift tests/helpers/links_tests.swift > "$dir/main.swift"
swiftc -D LINKS_TESTS "$dir/main.swift" src/helpers/KeychainPolicy.swift -o "$dir/test"
"$dir/test"
sh scripts/test-updater.sh
