#!/bin/bash
# Fixed-media VZ USB test only. Does not certify removable-media presentation.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
[[ $# == 0 && $EUID -ne 0 && $(sysctl -n hw.model) == VirtualMac* ]] || exit 1
cd "$(dirname "$0")"
disc=$(pwd -P)
[[ $disc == /Volumes/PORPOISEPROBE ]] || exit 2
mount | grep -F " on $disc (cd9660," | grep -F 'read-only' >/dev/null
shasum -a 256 -c checksums
id=app.porpoise.lab.drives
helper=/Library/PrivilegedHelperTools/$id
case "${0##*/}" in
    Install.command)
        sudo -k -- /usr/sbin/installer -pkg "$disc/Porpoise-Lab.pkg" -target /
        echo "Package installed"
        ;;
    Remove.command)
        sudo -k -- "$helper/remove-porpoise"
        for fs in ntfs ext4; do
            if launchctl print "system/$id.$fs" >/dev/null 2>&1; then exit 10; fi
        done
        [[ ! -e "$helper" && ! -e '/Applications/Porpoise Drivers' && ! -e /Applications/Porpoise.app ]] || exit 11
        echo 'Removed package and both services'
        exit 0 ;;
    Setup.command)
        if external=$(diskutil list external physical) &&
            [[ $(grep -c '^/dev/disk' <<<"$external") == 1 && $external == *PORPOISEPROBE* ]]; then
            exec open "$helper/Porpoise Drive Setup.app" --args --initialize-provider
        fi
        exec open "$helper/Porpoise Drive Setup.app" ;;

    Status.command) ;;
    *) exit 2 ;;
esac
for fs in ntfs ext4; do
    echo "$fs service"
    launchctl print "system/$id.$fs" | grep -E 'state =|last exit code|pid ='
done
