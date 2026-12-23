#!/bin/bash
# Only a disposable Apple guest booted with our read-only lab tools attached.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 022
[[ $EUID == 0 && $(sysctl -n hw.model) == VirtualMac* ]] || exit 1
mounts=$(mount)
grep -F ' on /Volumes/PORPOISEPROBE (cd9660,' <<<"$mounts" | grep -F 'read-only' >/dev/null
# Require all data fixtures to be disconnected, including unmounted media.
external=$(diskutil list external physical)
[[ $(grep -c '^/dev/disk' <<<"$external") == 1 && $external == *PORPOISEPROBE* ]] || exit 2
id=app.porpoise.lab.drives
helper=/Library/PrivilegedHelperTools/$id
drivers='/Applications/Porpoise Drivers'
sources='/Library/Application Support/Porpoise/Driver Sources'
app=/Applications/Porpoise.app
files=("$drivers" "$sources" "$app" "$helper")
for fs in ntfs ext4; do
    files+=("/Library/LaunchDaemons/$id.$fs.plist")
done
for parent in /Applications /Library /Library/PrivilegedHelperTools /Library/LaunchDaemons '/Library/Application Support' '/Library/Application Support/Porpoise'; do
    [[ ! -L "$parent" ]] || exit 3
done
installed() { launchctl print "system/$id.$1" >/dev/null 2>&1; }
verify() {
    for f in "${files[@]}"; do
        [[ ! -L $f && -e $f && $(stat -f %u "$f") == 0 ]] || exit 4
    done
    [[ ! -L "$helper/owner" && $(cat "$helper/owner") == "$id" ]] || exit 4
    (cd / && shasum -a 256 --quiet -c "$helper/files.sha256")
    for item in "$app" "$drivers/Volisle.app" "$drivers/ExtBridge.app"; do
        codesign --verify --deep --strict "$item"
    done
}
stop() {
    for fs in ntfs ext4; do
        if installed "$fs"; then launchctl bootout "system/$id.$fs"; fi
        if installed "$fs"; then exit 5; fi
    done
}
case "${0##*/}" in
    preinstall)
        [[ $3 == / ]] || exit 6
        for other in /Applications/{ExtBridge,Volisle}.app /Library/LaunchDaemons/app.porpoise.drives.plist; do
            if [[ -e "$other" || -L "$other" ]]; then echo "Independent installation detected, keeping it unchanged." >&2; exit 7; fi
        done
        if [[ -e $helper/owner ]]; then
            verify
            stop
        else
            for fs in ntfs ext4; do if installed "$fs"; then exit 8; fi; done
            for f in "${files[@]}"; do [[ ! -e $f && ! -L $f ]] || exit 8; done
        fi
        ;;
    postinstall)
        [[ $3 == / ]] || exit 6
        verify
        for fs in ntfs ext4; do
            if ! launchctl bootstrap system "/Library/LaunchDaemons/$id.$fs.plist"; then
                if [[ $fs == ext4 ]]; then launchctl bootout "system/$id.ntfs"; fi
                exit 11
            fi
        done
        user=$(stat -f %u /dev/console)
        if [[ $user -ge 501 ]]; then
            launchctl asuser "$user" sudo -n -u "#$user" -- /usr/bin/open "$helper/Porpoise Drive Setup.app" --args --initialize-provider ||
                echo "Open Porpoise Drive Setup to review file system extensions." >&2
        fi
        ;;
    remove-porpoise)
        [[ $0 == "$helper/remove-porpoise" && $# == 0 ]] || exit 9
        verify
        stop
        # Quarantine the owned paths intact so an unexpected file is recoverable.
        saved=$(mktemp -d /private/var/root/PorpoiseRemoved.XXXXXXXX)
        for f in "${files[@]}"; do mv "$f" "$saved/"; done
        pkgutil --forget "$id" >/dev/null
        echo 'Removed the guest installation. Recovery copy retained in the disposable guest.'
        ;;
    *) exit 10 ;;
esac
