#!/bin/sh
# Check the drag-and-drop view offline, with a hidden window and private pasteboards.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
dir=$(mktemp -d .build/drop.XXXXXXXX)
trap 'rm -rf "$dir"' EXIT
clang -fobjc-arc -Wall -Wextra -Wno-format-extra-args -Wno-format-security -framework AppKit tests/native/drop_tests.m -o "$dir/test"
mkdir "$dir/temp"
"$dir/test" "$dir/temp"
