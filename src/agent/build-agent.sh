#!/bin/sh
# Opt-in: builds the agent programs into .build/agent beside copies of the app's helpers.
# It only reads Splack.app, and registers nothing with any client.
set -eu
cd "$(dirname "$0")"
export PATH="$HOME/.blood/bin:$PATH"
helpers=../../Splack.app/Contents/MacOS
out=../../.build/agent
for helper in slack google; do
    if [ ! -x "$helpers/$helper" ]; then
        echo "Missing $helper in Splack.app. Run 'sh build.sh' in the main folder first." >&2
        exit 1
    fi
done
mkdir -p "$out"
new=$(mktemp -d "$out/new.XXXXXX")
trap 'rm -rf "$new"' EXIT
blood check
blood lint
blood test
blood build splack_mcp.main -o "$new/splack-mcp"
blood build splack_mcp.review.main -o "$new/splack-review"
cp -p "$helpers/slack" "$helpers/google" "$new/"
for program in slack google splack-review splack-mcp; do mv -f "$new/$program" "$out/$program"; done
echo "For Settings → Accounts → Set up an agent, copy this path:"
printf '%s/splack-mcp\n' "$(cd "$out" && pwd)"
echo "Nothing was registered. See src/agent/AGENT.md."
