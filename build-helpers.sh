#!/bin/sh
set -eu
cd "$(dirname "$0")"
bin=Splack.app/Contents/MacOS
mkdir -p "$bin" .build/slack .build/google-helper
# Stable input paths and incremental builds preserve Keychain access for unchanged helpers.
if [ ! -x "$bin/slack" ] || [ "$0" -nt "$bin/slack" ] || [ KeychainPolicy.swift -nt "$bin/slack" ] || [ slack.swift -nt "$bin/slack" ] || [ slack_features.swift -nt "$bin/slack" ]; then
    cp slack.swift .build/slack/main.swift
    swiftc -target arm64-apple-macosx15.0 -O .build/slack/main.swift slack_features.swift KeychainPolicy.swift -o .build/slack/slack
    mv .build/slack/slack "$bin/slack"
fi
if [ ! -x "$bin/google" ] || [ "$0" -nt "$bin/google" ] || [ KeychainPolicy.swift -nt "$bin/google" ] || [ google.swift -nt "$bin/google" ]; then
    cp google.swift .build/google-helper/main.swift
    swiftc -target arm64-apple-macosx15.0 -O .build/google-helper/main.swift KeychainPolicy.swift -o .build/google
    mv .build/google "$bin/google"
fi
