#!/bin/bash
# Run after the ordinary application save test. No fallback to a path chosen
# by the caller, even if an old mount point still exists.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
[[ $# == 0 && $EUID -ge 501 && $(sysctl -n hw.model) == VirtualMac* ]] || exit 1
cd "$(dirname "$0")"
disc=$(pwd -P)
[[ $disc == /Volumes/PORPOISEPROBE || $disc == "/Volumes/PORPOISEPROBE 1" ]] || exit 2
mount | grep -F " on $disc (cd9660," | grep -F 'read-only' >/dev/null
shasum -a256 -c checksums
service=/Library/PrivilegedHelperTools/app.porpoise.lab.drives/drive-service
selected=
for kind in ntfs ext4; do
    if "$service" check "$kind"; then
        [[ -z $selected ]] || exit 3
        selected=$kind
    fi
done
[[ -n $selected ]] || { echo "No verified test disk"; exit 4; }
perl ./USBWorkload.pl "$selected"
sync
"$service" check "$selected"
echo 'Guest workload completed. Eject in Finder for independent verification.'
