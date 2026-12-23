#!/bin/bash
# Keep the already-built inner application on the package feed. Only the
# standalone migration app gets the installer and the original DMG feed.
set -euo pipefail
cd "$(dirname "$0")/../.."
app=build/Porpoise.app
resources="$app/Contents/Resources"
keychain="$PWD/.signing/porpoise.keychain-db"
[[ -s build/Porpoise.pkg.sig && -s build/Porpoise.pkg ]]
[[ $(plutil -extract SUFeedURL raw "$app/Contents/Info.plist") == https://github.com/El3ssar/porpoise/releases/latest/download/packages.xml ]]
cp build/Porpoise.pkg build/Porpoise.pkg.sig "$resources/"
plutil -replace SUFeedURL -string https://github.com/El3ssar/porpoise/releases/latest/download/appcast.xml "$app/Contents/Info.plist"
identity=$(security find-identity -p codesigning "$keychain" | awk '/Porpoise Signing/ {print $2; exit}')
[[ $identity =~ ^[0-9A-Fa-f]{40}$ ]]
codesign --force --options runtime --keychain "$keychain" -s "$identity" --identifier app.porpoise.Porpoise \
    --entitlements Resources/Porpoise.entitlements "$app"
codesign --verify --deep --strict '-R=identifier "app.porpoise.Porpoise" and certificate leaf = H"1e0a5bb754ab01da789b61f511f45a6c1a91aee2"' "$app"
cmp build/Porpoise.pkg "$resources/Porpoise.pkg"
