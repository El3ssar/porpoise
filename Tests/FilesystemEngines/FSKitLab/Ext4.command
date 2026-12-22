#!/bin/bash
# Offline disposable guest with an already approved FSKit provider.
# No supplied paths or devices. On failure retain the guest for inspection.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
# Parse only the two device rows from our single-partition MBR fixture.
# BSD awk requires escaped slashes even inside a bracket expression.
partition() {
    awk -v linuxRequired="$1" '
        NF == 0 { next }
        $1 ~ /^\/dev\/disk[0-9]+$/ && $2 == "FDisk_partition_scheme" && !whole {
            whole = $1
            next
        }
        whole && $1 == whole "s1" && !part && (!linuxRequired || $2 == "Linux") {
            part = $1
            next
        }
        { invalid = 1 }
        END { if (invalid || !part) exit 1; print part }
    '
}
if [[ $# == 1 && $1 == --check-parser ]]; then
    header='/dev/disk12 FDisk_partition_scheme'
    row='/dev/disk12s1 Linux'
    [[ $(printf '%s\n' "$header" "$row" | partition 1) == /dev/disk12s1 ]]
    [[ $(printf '%s\n' "$header" /dev/disk12s1 | partition 0) == /dev/disk12s1 ]]
    for bad in '/dev/disk1s1 Linux' '/dev/disk12s1 Windows_NTFS' "$row"$'\n'"$row" "$row"$'\n/dev/disk12s2 Linux' ''; do
        if printf '%s\n' "$header" "$bad" | partition 1; then exit 1; fi
    done
    exit 0
fi
[[ $# == 0 && $EUID -ne 0 && $(sysctl -n hw.model) == VirtualMac* ]] || exit 1
cd "$(dirname "$0")"
disc=$(pwd -P)
[[ "$disc" == /Volumes/PORPOISEPROBE ]] || exit 2
mount | grep -F " on $disc (" | grep -F 'read-only' >/dev/null || exit 2
for f in visible-volume checksums fixture.gz Journal.pl Saves.pl committed.gz interrupted.gz; do
    [[ -f $f && ! -L $f ]] || exit 2
done
shasum -a256 -c checksums
provider=ext4
payload=fixture.gz
hash=25b2cb4d241a9be8a59502360237f27d7483baa99d235c7ce0925130d333fbc7
options=nodev,nosuid,noexec
case "${0##*/}" in
    Ext4.command) ;;
    ExtBridge.command)
        provider=extbridge
        app=/Applications/ExtBridge.app
        appHash=9c4e465ace25a41abdd4b058b5894317abcf2faf
        extHash=ff7d15c9a6bd74c52ac8315ea7b3c985d9c63ff5
        ;;
    Volisle.command)
        provider=volisle
        app=/Applications/Volisle.app
        appHash=fd180e43f450806157ca667c5b0c3ae00f836dc7
        extHash=8067d4f344a07d5df33587f89912e7c86e2a8c10
        options=volisle-rw,nodev,nosuid,noexec
        payload=ntfs.gz
        hash=2b3321ff64786a4e84dca36d8b52ceee464b4c014ac9e98ec9b86bdb20dad107
        ;;
    *) exit 2 ;;
esac
if [[ $provider != ext4 ]]; then
    [[ $(uname -m) == arm64 ]] || exit 2
    codesign --verify --strict --deep "$app"
    # Check installed arm64 bundles. Mount type alone cannot attest which
    # extension macOS chose, so this is never release qualification.
    codesign --verify --strict --deep --arch arm64 -R="anchor apple generic and cdhash H\"$appHash\"" "$app"
    codesign --verify --strict --deep --arch arm64 -R="anchor apple generic and cdhash H\"$extHash\"" "$app"/Contents/Extensions/*.appex
fi
new_fixture() {
    work=$(mktemp -d "/private/tmp/porpoise-$provider-XXXXXXXX")
    cd "$work"
    gzip -dc "$disc/$payload" >disk.dmg
    echo "$hash  disk.dmg" | shasum -a256 -c -
}
new_fixture
p="$work/Fixture"
mkdir "$p"
printf 'Porpoise synthetic payload\n' >pattern
export PORPOISE_REQUIRE_LOCAL=1
unset PORPOISE_REQUIRE_RO

# Check the backing path and exact image association again before each transition.
bound() {
    local i=0 path
    hdiutil info -plist >images.plist
    while path=$(plutil -extract "images.$i.image-path" raw -o - images.plist 2>/dev/null); do
        if [[ "$path" == "$work/disk.dmg" ]]; then
            [[ $(plutil -extract "images.$i.system-entities.0.dev-entry" raw -o - images.plist) == "$whole" &&
               $(plutil -extract "images.$i.system-entities.1.dev-entry" raw -o - images.plist) == "$dev" ]] || exit 3
            return 0
        fi
        i=$((i+1))
    done
    exit 3
}
attach_fixture() {
    hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage "$work/disk.dmg" >result
    linuxRequired=1
    if [[ $provider == volisle ]]; then linuxRequired=0; fi
    dev=$(partition "$linuxRequired" <result)
    whole=${dev%s1}
    [[ "$dev" =~ ^/dev/disk[0-9]+s1$ ]] || exit 3
    bound
    diskutil info -plist "$dev" >info.plist
    [[ $(plutil -extract BusProtocol raw -o - info.plist) == 'Disk Image' &&
       $(plutil -extract Size raw -o - info.plist) == 67108864 ]] || exit 3
    mount -F -t "$provider" -o "$options" "$dev" "$p"
    bound
    mount | grep -F "$dev on $p ($provider,"
    "$disc/visible-volume" "$p"
}

eject_fixture() {
    sync
    bound
    mount | grep -F "$dev on $p ($provider,"
    umount "$p"
    bound
    diskutil eject "$whole"
    # Read the regular file only after the disk image has left the guest device list.
    hdiutil info -plist >detached.plist
    count=$(plutil -extract images raw -expect array -o - detached.plist)
    [[ "$count" =~ ^[0-9]+$ ]] || exit 5
    for ((i=0;i<count;i++)); do
        path=$(plutil -extract "images.$i.image-path" raw -expect string -o - detached.plist)
        [[ -n "$path" && "$path" != "$work/disk.dmg" ]] || exit 5
    done
    [[ -f disk.dmg && ! -L disk.dmg && $(stat -f '%z' disk.dmg) == 71303168 ]] || exit 5
}

for round in 1 2; do
    attach_fixture
    if [[ $round == 1 ]]; then
        [[ ! -e "$p/Foundation document.bin" && ! -L "$p/Foundation document.bin" ]] || exit 4
        "$disc/visible-volume" "$p" "$work/pattern"
        mkdir "$p/trial"
        cp -X pattern "$p/trial/a"
        mv "$p/trial/a" "$p/trial/b"
        [[ -f "$p/trial/b" && ! -L "$p/trial/b" ]] || exit 4
        cmp pattern "$p/trial/b"
        rm "$p/trial/b"
        rmdir "$p/trial"
    fi
    [[ -f "$p/Foundation document.bin" && ! -L "$p/Foundation document.bin" ]] || exit 4
    cmp pattern "$p/Foundation document.bin"
    [[ ! -e "$p/trial" && ! -L "$p/trial" ]] || exit 4
    eject_fixture
    echo "$provider round $round passed"
done
if [[ $provider != volisle ]]; then
    gzip -dc "$disc/fixture.gz" >original.dmg
    dd if=original.dmg of=before.ext4 bs=1048576 skip=1 count=64 2>/dev/null
    dd if=disk.dmg of=after.ext4 bs=1048576 skip=1 count=64 2>/dev/null
    perl "$disc/Journal.pl"

    # Simulated power loss. Check the visible name and contents after recovery.
    for mode in committed interrupted; do
        work=$(mktemp -d /private/tmp/porpoise-ext4-XXXXXXXX)
        cd "$work"
        gzip -dc "$disc/$mode.gz" >disk.dmg
        if [[ $mode == committed ]]; then
            replay_hash=c68dee5f61bf2e9f89e4bea75bcec28a940c58afdac3c5f89ddbbd98503b0495
            expected=committed
            absent=previous
        else
            replay_hash=f5a75e07b394ced8e5e6cefbd0e1c6674c3da0acf67d0c3d240cebba54e60917
            expected=previous
            absent=committed
        fi
        echo "$replay_hash  disk.dmg" | shasum -a256 -c -
        p="$work/Fixture"
        mkdir "$p"
        printf 'porpoise journal fixture\n' >pattern
        attach_fixture
        outcome=1
        if [[ -f "$p/$expected" && ! -L "$p/$expected" && ! -e "$p/$absent" && ! -L "$p/$absent" ]] &&
            cmp pattern "$p/$expected"; then
            outcome=0
        fi
        eject_fixture
        [[ $outcome == 0 ]] || exit 6
        dd if=disk.dmg of=after.ext4 bs=1048576 skip=1 count=64 2>/dev/null
        perl "$disc/Journal.pl" "$mode"
        echo "$provider $mode replay passed"
    done
fi

# A fresh image isolates application failures from journal replay. Keep the
# failure status across eject so a clean filesystem cannot mask a failed save.
new_fixture
p="$work/Fixture"
mkdir "$p"
printf 'Porpoise synthetic payload\n' >pattern
attach_fixture
doc="$p/document"
cp -X pattern "$doc"
exec 9<"$doc"
bound
if umount "$p"; then echo "Busy volume unexpectedly unmounted"; exit 7; fi
cmp pattern - <&9
exec 9<&-
bound
mount | grep -F "$dev on $p ($provider,"
echo 'Busy unmount refused and open file preserved'
status=0
xattr -ws org.porpoise.fixture guest-metadata "$doc" || status=7
mkdir "$p/replacements"
(cd "$p/replacements" && perl "$disc/Saves.pl" save) || status=7
(cd "$p/replacements" && perl "$disc/Saves.pl" fill) || status=7
cmp pattern "$doc" || status=7
[[ -f "$p/replacements/full" && ! -L "$p/replacements/full" ]] || exit 7
rm "$p/replacements/full"
cp -X pattern "$p/retry" || status=7
eject_fixture
attach_fixture
(cd "$p/replacements" && perl "$disc/Saves.pl" verify) || status=7
for file in "$doc" "$p/retry"; do
    [[ -f "$file" && ! -L "$file" ]] && cmp pattern "$file" || status=7
done
[[ $(xattr -ps org.porpoise.fixture "$doc") == guest-metadata ]] || status=7
[[ ! -e "$p/replacements/full" && ! -L "$p/replacements/full" ]] || status=7
eject_fixture
if [[ $status != 0 ]]; then echo "$provider stress failed"; exit "$status"; fi
echo "$provider stress passed"
