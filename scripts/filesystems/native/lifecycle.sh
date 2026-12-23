#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 022
[[ $EUID == 0 && $(uname -m) == arm64 ]] || exit 1
version=$(sw_vers -productVersion)
major=${version%%.*}
minor=${version#*.}
(( major > 15 || (major == 15 && ${minor%%.*} >= 4) )) || exit 1
# Install and remove only with external data drives disconnected.
disconnected() {
    local list disk
    list=$(diskutil list external physical) || exit 2
    for disk in $(awk '/^\/dev\/disk[0-9]+ / {print $1}' <<<"$list"); do
        [[ $(diskutil info -plist "$disk" | plutil -extract WritableMedia raw -) == false ]] || exit 2
    done
    if mount | grep -Eq ' \((volisle|extbridge),'; then exit 2; fi
}
disconnected
id=app.porpoise.native.drives
helper=/Library/PrivilegedHelperTools/$id
drivers='/Applications/Porpoise Drivers'
sources='/Library/Application Support/Porpoise/Driver Sources'
app=/Applications/Porpoise.app
setup="/Applications/Porpoise Drive Setup.app"
files=("$setup" "$drivers" "$sources" "$app" "$helper")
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
    for item in "$app" "$setup" "$drivers/Volisle.app" "$drivers/ExtBridge.app"; do
        codesign --verify --deep --strict "$item"
    done
}
stop() {
    for fs in ntfs ext4; do
        if installed "$fs"; then launchctl bootout "system/$id.$fs"; fi
        if installed "$fs"; then exit 5; fi
    done
    disconnected
}
case "${0##*/}" in
    preinstall)
        [[ $3 == / ]] || exit 6
        for other in /Applications/{ExtBridge,Volisle}.app /Library/LaunchDaemons/app.porpoise.drives.plist; do
            if [[ -e "$other" || -L "$other" ]]; then echo "Independent installation detected, keeping it unchanged." >&2; exit 7; fi
        done
        if [[ -e $helper/owner ]]; then
            pkgutil --pkg-info "$id" >/dev/null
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
            launchctl asuser "$user" sudo -n -u "#$user" -- /usr/bin/open "$setup" --args --initialize-provider ||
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
        echo 'Porpoise and its drive services were removed. Remove drive-service from Full Disk Access if listed.'
        ;;
    *) exit 10 ;;
esac
