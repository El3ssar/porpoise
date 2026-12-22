#!/bin/bash
# Offline disposable guest with an already approved ext4 FSKit provider.
# No supplied paths or devices. On failure retain the guest for inspection.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
[[ $# == 0 && $EUID -ne 0 && $(sysctl -n hw.model) == VirtualMac* ]] || exit 1
cd "$(dirname "$0")"
disc=$(pwd -P)
[[ "$disc" == /Volumes/PORPOISEPROBE ]] || exit 2
mount | grep -F " on $disc (" | grep -F 'read-only' >/dev/null || exit 2
for f in visible-volume checksums fixture.gz; do
    [[ -f $f && ! -L $f ]] || exit 2
done
shasum -a256 -c checksums
work=$(mktemp -d /private/tmp/porpoise-ext4-XXXXXXXX)
cd "$work"
gzip -dc "$disc/fixture.gz" >disk.dmg
echo '25b2cb4d241a9be8a59502360237f27d7483baa99d235c7ce0925130d333fbc7  disk.dmg' | shasum -a256 -c -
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
for round in 1 2; do
    hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage "$work/disk.dmg" >result
    dev=$(awk '$2=="Linux" {print $1}' result)
    whole=${dev%s1}
    [[ "$dev" =~ ^/dev/disk[0-9]+s1$ && $(awk '$2=="FDisk_partition_scheme" {print $1}' result) == "$whole" ]] || exit 3
    bound
    diskutil info -plist "$dev" >info.plist
    [[ $(plutil -extract BusProtocol raw -o - info.plist) == 'Disk Image' &&
       $(plutil -extract Size raw -o - info.plist) == 67108864 ]] || exit 3
    mount -F -t ext4 -o nodev,nosuid,noexec "$dev" "$p"
    bound
    mount | grep -F "$dev on $p (ext4,"
    "$disc/visible-volume" "$p"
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
    sync
    bound
    mount | grep -F "$dev on $p (ext4,"
    umount "$p"
    bound
    diskutil eject "$whole"
    echo "ext4 round $round passed"
done
