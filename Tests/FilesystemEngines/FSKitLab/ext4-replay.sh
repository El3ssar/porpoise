#!/bin/bash
# Called only from ext4-disc.sh in its private staging directory.
set -euo pipefail
umask 077
[[ $# == 0 && $EUID -ne 0 && $(stat -f '%u:%Lp' .) == "$EUID:700" ]] || exit 1
mkdir replay
cd replay
export E2FSPROGS_FAKE_TIME=1700000000
gzip -dc ../fixture.gz >disk
echo '25b2cb4d241a9be8a59502360237f27d7483baa99d235c7ce0925130d333fbc7  disk' | shasum -a256 -c -
dd if=disk of=before.ext4 bs=1048576 skip=1 count=64 2>/dev/null
cp before.ext4 base
printf 'porpoise journal fixture\n' >payload
debugfs -w -R 'write payload /previous' base
cp base next
printf 'link /previous /committed\nunlink /previous\n' | debugfs -w next
e2fsck -fn next
# Journal only the changed root directory block. Both images still have the
# original directory in its home location. Neither is used as a USB seed.
dd if=next of=block bs=4096 skip=3 count=1 2>/dev/null
cp base committed
printf 'journal_open\njournal_write -b 3 block\njournal_close\n' | debugfs -w committed
# debugfs uses wall time in this unchecksummed commit record even with fake time.
printf '\153\052\224\077\000\000\000\000\007\227\232\200' | dd of=committed bs=1 seek=45104 conv=notrunc 2>/dev/null
cp committed interrupted
dd if=/dev/zero of=interrupted bs=4096 seek=11 count=1 conv=notrunc 2>/dev/null
for mode in committed interrupted; do
    cp disk "$mode.dmg"
    dd if="$mode" of="$mode.dmg" bs=1048576 seek=1 conv=notrunc 2>/dev/null
    if [[ $mode == committed ]]; then
        hash=c68dee5f61bf2e9f89e4bea75bcec28a940c58afdac3c5f89ddbbd98503b0495
        expected=committed
    else
        hash=f5a75e07b394ced8e5e6cefbd0e1c6674c3da0acf67d0c3d240cebba54e60917
        expected=previous
    fi
    echo "$hash  $mode.dmg" | shasum -a256 -c -
    cp "$mode" after.ext4
    e2fsck -p after.ext4
    e2fsck -fn after.ext4
    debugfs -R "cat /$expected" after.ext4 | cmp - payload
    perl ../Journal.pl "$mode"
    rc=0
    perl ../Journal.pl || rc=$?
    [[ ($mode == committed && $rc == 0) || ($mode == interrupted && $rc == 4) ]] || exit 6
    gzip -nc "$mode.dmg" >"../$mode.gz"
done
