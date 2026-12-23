#!/bin/bash
# Build a separate development bundle. Never install it or replace Porpoise.
set -euo pipefail
cd "$(dirname "$0")/../.."
[[ $# = 0 && ${PORPOISE_RELEASE:-0} != 1 ]] || { echo "Local prototype only" >&2; exit 1; }
scripts/filesystems/build.sh
CONFIG=debug scripts/make-app.sh
app="build/Porpoise Filesystems.app"
stage=$(mktemp -d "$PWD/build/engine-app.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
ditto build/Porpoise.app "$stage/Prototype.app"
bundle="$stage/Prototype.app/Contents"
for engine in ntfs-3g fuse2fs; do
    install -m 755 "build/filesystems/$engine" "$bundle/Helpers/$engine"
    codesign --force --options runtime --sign - "$bundle/Helpers/$engine"
done
cp build/filesystems/licenses/* "$bundle/Resources/Licenses/"
plutil -replace CFBundleIdentifier -string app.porpoise.FilesystemPrototype "$bundle/Info.plist"
for key in CFBundleName CFBundleDisplayName; do
    plutil -replace "$key" -string "Porpoise Filesystems" "$bundle/Info.plist"
done
for key in SUFeedURL CFBundleDocumentTypes CFBundleURLTypes; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$bundle/Info.plist" 2>/dev/null || true
done
codesign --force --options runtime --sign - --entitlements Resources/Porpoise.entitlements "$stage/Prototype.app"
codesign --verify --deep --strict "$stage/Prototype.app"
if [ -e "$app" ]; then mv "$app" "$stage/previous.app"; fi
mv "$stage/Prototype.app" "$app"
echo "Built $app"
