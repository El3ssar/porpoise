#!/bin/bash
# Builds one offline installer. No device discovery or installation during build.
set -euo pipefail
[[ $EUID -ne 0 ]] || exit 1
cd "$(dirname "$0")/../.."
repo=$PWD
app=${1:-"$repo/build/Porpoise.app"}
if [[ $# == 0 ]]; then PORPOISE_FULL_INSTALLER=1 scripts/make-app.sh; fi
mkdir -p build
app=$(cd "$app" && pwd -P)
work=$(mktemp -d "$repo/build/installer.XXXXXXXX")
cd "$work"
python3 -B "$repo/scripts/filesystems/native/providers.py" fetch providers
curl -fsSL --proto '=https' --proto-redir '=https' \
    https://distfiles.macports.org/ntfs-3g/ntfs-3g_ntfsprogs-2022.10.3.tgz -o source.tgz
bash "$repo/scripts/filesystems/native/build.sh" providers "$app" source.tgz
mv Porpoise.pkg "$repo/build/Porpoise.pkg"
echo 'Built build/Porpoise.pkg'
