#!/bin/sh
# Wrap an existing Splack.app in a disk image without rebuilding or re-signing it.
# Usage: sh scripts/package-dmg.sh path/to/Splack.app path/to/output.dmg
set -eu
if [ $# -ne 2 ]; then
    echo "Usage: sh scripts/package-dmg.sh path/to/Splack.app path/to/output.dmg" >&2
    exit 2
fi
case "$2" in
    *.dmg) ;;
    *) echo "The output path must end in .dmg" >&2; exit 2 ;;
esac
app=$(cd "$1" && pwd -P)
output=$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")
cd "$(dirname "$0")/.."

mkdir -p .build
stage=$(mktemp -d "$(pwd -P)/.build/dmg.XXXXXXXX")
mount=$stage/mount
mounted=
cleanup() {
    status=$?
    trap - EXIT
    # Keep the folder if the image cannot be detached. Its mount point is inside.
    if [ -n "$mounted" ] && ! hdiutil detach -quiet "$mount" && ! hdiutil detach -quiet -force "$mount"; then
        echo "Could not detach $mount" >&2
        exit 1
    fi
    rm -rf "$stage"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

sh scripts/verify-app.sh "$app"

# The window layout expects these exact names and the volume name "Splack". See gen_dmg.py.
root=$stage/root
mkdir -p "$root/.background" "$mount"
ditto --norsrc --noextattr --noacl "$app" "$root/Splack.app"
ln -s /Applications "$root/Applications"
cp resources/dmg/background.tiff "$root/.background/background.tiff"
cp resources/dmg/DS_Store "$root/.DS_Store"

image=$stage/image.dmg
hdiutil create -quiet -srcfolder "$root" -volname Splack -fs HFS+ -format UDZO \
    -imagekey zlib-level=9 "$image"
hdiutil verify -quiet "$image"

hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mount" "$image"
mounted=1
if ! mount | grep -F " on $mount (" | grep -q 'read-only'; then
    echo "The disk image is not mounted read-only" >&2
    exit 1
fi
test "$(diskutil info -plist "$mount" | plutil -extract VolumeName raw -)" = Splack
test "$(readlink "$mount/Applications")" = /Applications
cmp resources/dmg/DS_Store "$mount/.DS_Store"
cmp resources/dmg/background.tiff "$mount/.background/background.tiff"
diff -r "$app" "$mount/Splack.app"
sh scripts/verify-app.sh "$mount/Splack.app"
hdiutil detach -quiet "$mount" || hdiutil detach -quiet -force "$mount"
mounted=

mv -f "$image" "$output"
cd "$(dirname "$output")"
name=$(basename "$output")
shasum -a 256 "$name" > "$name.sha256"
shasum -a 256 -c "$name.sha256"
