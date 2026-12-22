#!/bin/bash
# Offline VM only. Requires user consent to the macFUSE FSKit extension.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
[[ $# == 0 && $EUID -ne 0 && $(sysctl -n hw.model) == VirtualMac* ]] || exit 1
cd "$(dirname "$0")"
disc=$(pwd -P)
[[ "$disc" == /Volumes/PorpoiseLab || "$disc" == /Volumes/PORPOISELAB ]] || exit 2
mount | grep -F " on $disc (" | grep -Fq 'read-only' || exit 2
for file in checksums native-guest visible-volume seed.ntfs 'Install macFUSE.pkg'; do
    [[ -f "$file" && ! -L "$file" ]] || exit 2
done
shasum -a 256 -c checksums
echo '6ffcc5453d9a4e8ac006af2b40d4c7aaf94637b735d581f501c0a780b89b3ad5  /usr/local/lib/libfuse.2.dylib' | shasum -a 256 -c -
umask 077
export PORPOISE_REQUIRE_LOCAL=1
unset PORPOISE_REQUIRE_RO
worker=
receipt=
current_mount() { mount | grep -F " on $work/Fixture ("; }
cleanup() {
    if [[ -n $worker ]] && kill -0 "$worker" 2>/dev/null; then
        if [[ -n $receipt && $(current_mount || true) == "$receipt" ]]; then
            umount "$work/Fixture" || echo "Fixture busy. No forced eject."
        fi
        sleep 2
        if kill -0 "$worker" 2>/dev/null; then echo "Worker still active. Shut down the disposable guest."; fi
    fi
}
trap cleanup EXIT
for phase in readonly writable; do
    work=$(mktemp -d /private/tmp/porpoise-native-XXXXXXXX)
    cp "$disc/seed.ntfs" "$work/image"
    chmod 600 "$work/image"
    install -m 700 "$disc/native-guest" "$disc/visible-volume" "$work"
    cd "$work"
    receipt=
    if [[ $phase == readonly ]]; then
        ./native-guest --read-only &
    else
        ./native-guest &
    fi
    worker=$!
    for ((i=0;i<60;i++)); do
        kill -0 "$worker" 2>/dev/null || { wait "$worker"; exit 4; }
        if receipt=$(current_mount); then break; fi
        sleep 1
    done
    [[ -n $receipt ]] || { echo "No mount. Keep guest for diagnosis."; exit 5; }
    echo "$receipt"
    if [[ $phase == readonly ]]; then
        PORPOISE_REQUIRE_RO=1 ./visible-volume "$work/Fixture"
        [[ $(current_mount) == "$receipt" ]] && kill -0 "$worker" 2>/dev/null || exit 6
        umount "$work/Fixture"
    else
        printf 'Porpoise disposable guest file\n' > pattern
        ./visible-volume "$work/Fixture" "$work/pattern"
        cmp pattern 'Fixture/Foundation document.bin'
        mv 'Fixture/Foundation document.bin' Fixture/saved.bin
        cmp pattern Fixture/saved.bin
        cp -X pattern Fixture/temporary 2>copy-errors || { cat copy-errors >&2; exit 7; }
        cmp pattern Fixture/temporary
        source_mode=$(stat -f '%Lp' pattern) || exit 7
        copied_mode=$(stat -f '%Lp' Fixture/temporary) || exit 7
        if [[ -s copy-errors || ! $source_mode =~ ^[0-7]{3,4}$ || $copied_mode != "$source_mode" ]]; then
            cat copy-errors >&2
            echo "Guest copy failed to preserve permissions cleanly." >&2
            exit 7
        fi
        rm Fixture/temporary
        echo "Check saved.bin in Finder and eject PorpoiseNTFS from Finder."
        open "$work/Fixture"
    fi
    wait "$worker"
    worker=
    if current_mount; then exit 6; fi
    if [[ $phase == readonly ]]; then cmp image "$disc/seed.ntfs"; fi
    echo "$phase guest worker exited cleanly."
done
