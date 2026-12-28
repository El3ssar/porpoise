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
    local list disk mounts
    list=$(diskutil list external physical) || exit 2
    for disk in $(awk '/^\/dev\/disk[0-9]+ / {print $1}' <<<"$list"); do
        [[ $(diskutil info -plist "$disk" | plutil -extract WritableMedia raw -) == false ]] || exit 2
    done
    mounts=$(mount) || exit 2
    [[ $mounts != *" on /Volumes/Porpoise-"* ]] || exit 2
    [[ -n $mounts && $mounts != *" (volisle,"* && $mounts != *" (extbridge,"* ]] || exit 2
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
# Only migrate a standalone app signed with the original release identity.
standalone() {
    [[ ! -L "$app" && -d "$app" ]] &&
        codesign --verify --deep --strict '-R=identifier "app.porpoise.Porpoise" and certificate leaf = H"1e0a5bb754ab01da789b61f511f45a6c1a91aee2"' "$app"
}
legacy=app.porpoise.drives
old_job=/Library/LaunchDaemons/$legacy.plist
old_tools=/Library/PrivilegedHelperTools/$legacy
legacy_present() {
    [[ -e $old_job || -L $old_job || -e $old_tools || -L $old_tools ]] ||
        launchctl print "system/$legacy" >/dev/null 2>&1
}
verify_legacy() {
    [[ -f $old_job && ! -L $old_job && -d $old_tools && ! -L $old_tools &&
       $(stat -f %u "$old_job") == 0 && $(stat -f %u "$old_tools") == 0 ]] || exit 7
    [[ $(shasum -a 256 "$old_job" | awk '{print $1}') == 792a9492890473f5fadb70630d7b9cfbbc540840f2fac48b79ecfa0b6b162f98 ]] || exit 7
    local receipt
    receipt=$(pkgutil --files "$legacy") || exit 7
    grep -Fxq "Library/LaunchDaemons/$legacy.plist" <<<"$receipt" || exit 7
    grep -Fxq "Library/PrivilegedHelperTools/$legacy/drive-service" <<<"$receipt" || exit 7
    if pgrep -x 'ntfs-3g|fuse2fs' >/dev/null; then exit 2; else [[ $? == 1 ]] || exit 2; fi
}
stop_legacy() {
    if ! legacy_present; then return; fi
    verify_legacy
    if launchctl print "system/$legacy" >/dev/null 2>&1; then
        launchctl bootout "system/$legacy"
    fi
    if launchctl print "system/$legacy" >/dev/null 2>&1; then exit 7; fi
    disconnected
    verify_legacy
}
retire_legacy() {
    if ! legacy_present; then return; fi
    verify_legacy
    local archive
    archive=$(mktemp -d /private/var/root/PorpoiseLegacy.XXXXXXXX)
    mv "$old_job" "$old_tools" "$archive/"
    pkgutil --forget "$legacy" >/dev/null
}
keep_app=false
app_entries='^[[:xdigit:]]{64}  Applications/Porpoise[.]app/'
verify() {
    for f in "${files[@]}"; do
        if [[ $f == "$app" && $keep_app == true ]]; then continue; fi
        [[ ! -L $f && -e $f && $(stat -f %u "$f") == 0 ]] || exit 4
    done
    [[ ! -L "$helper/owner" && $(cat "$helper/owner") == "$id" ]] || exit 4
    if [[ $keep_app == true ]]; then
        (cd / && grep -Ev "$app_entries" "$helper/files.sha256" | shasum -a 256 --quiet -c -)
    else
        (cd / && shasum -a 256 --quiet -c "$helper/files.sha256")
    fi
    for item in "$app" "$setup" "$drivers/Volisle.app" "$drivers/ExtBridge.app"; do
        if [[ $item == "$app" && $keep_app == true ]]; then continue; fi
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
# Only a verified package upgrade can skip first-run onboarding. The root-only
# handoff is reset on every attempt, including retries after an interrupted install.
upgrade=/private/var/run/$id.upgrade
case "${0##*/}" in
    preinstall)
        [[ $3 == / ]] || exit 6
        if [[ -e "$upgrade" || -L "$upgrade" ]]; then rmdir "$upgrade"; fi
        for other in /Applications/{ExtBridge,Volisle}.app; do
            if [[ -e "$other" || -L "$other" ]]; then echo "Independent installation detected, keeping it unchanged." >&2; exit 7; fi
        done
        if legacy_present; then verify_legacy; fi
        if [[ -e $helper/owner ]]; then
            pkgutil --pkg-info "$id" >/dev/null
            verify
            mkdir -m 700 "$upgrade"
            stop
        else
            for fs in ntfs ext4; do if installed "$fs"; then exit 8; fi; done
            for f in "${files[@]}"; do
                if [[ $f == "$app" && -e $app ]]; then standalone || exit 8; continue; fi
                [[ ! -e $f && ! -L $f ]] || exit 8
            done
        fi
        ;;
    postinstall)
        [[ $3 == / ]] || exit 6
        verify
        stop_legacy
        for fs in ntfs ext4; do
            if ! launchctl bootstrap system "/Library/LaunchDaemons/$id.$fs.plist"; then
                if [[ $fs == ext4 ]]; then launchctl bootout "system/$id.ntfs"; fi
                exit 11
            fi
        done
        # Leave the old files and receipt intact until both jobs load. A
        # failed activation can be retried by running the same package again.
        for fs in ntfs ext4; do
            if ! installed "$fs"; then stop; exit 11; fi
        done
        retire_legacy
        mode=--initialize-provider
        if [[ -d "$upgrade" && ! -L "$upgrade" ]]; then
            rmdir "$upgrade"
            mode=--upgrade
        fi
        user=$(stat -f %u /dev/console)
        if [[ $user -ge 501 ]]; then
            launchctl asuser "$user" sudo -n -u "#$user" -- /usr/bin/open -g "$setup" --args "$mode" ||
                echo "Open Porpoise Drive Setup to review file system extensions." >&2
        fi
        ;;
    remove-porpoise)
        [[ $0 == "$helper/remove-porpoise" && $# == 0 ]] || exit 9
        # A standalone replacement is outside the package's ownership.
        # Leave it in place while still verifying every service component.
        if [[ -L $app || ! -d $app || $(stat -f %u "$app") != 0 ]] ||
            ! (cd / && grep -E "$app_entries" "$helper/files.sha256" | shasum -a 256 --quiet -c -) ||
            ! codesign --verify --deep --strict "$app"; then
            keep_app=true
        fi
        verify
        stop
        # Quarantine the owned paths intact so an unexpected file is recoverable.
        saved=$(mktemp -d /private/var/root/PorpoiseRemoved.XXXXXXXX)
        for f in "${files[@]}"; do
            if [[ $f == "$app" && $keep_app == true ]]; then continue; fi
            mv "$f" "$saved/"
        done
        for fs in ntfs ext4; do
            file="/private/var/run/$id.$fs.access"
            if [[ -f $file && ! -L $file ]]; then unlink "$file"; fi
        done
        pkgutil --forget "$id" >/dev/null
        if [[ $keep_app == true ]]; then
            echo 'Drive services removed. The main app was missing or changed and was left untouched.'
        else
            echo 'Porpoise and its drive services were removed.'
        fi
        echo 'Remove drive-service from Full Disk Access if listed.'
        ;;
    *) exit 10 ;;
esac
