#!/bin/bash
# Build and verify synthetic images. Run after ext4-seed.sh in the same private directory.
set -euo pipefail
umask 077
[[ $# == 0 && $EUID -ne 0 && $(stat -f '%u:%Lp' .) == "$EUID:700" ]] || exit 1
src=$(cd "$(dirname "$0")" && pwd -P)
mkdir ext4-disc
swiftc -target arm64-apple-macos15.4 "$src/../GuestUSB.swift" "$src/FrameExt4.swift" -o ext4-disc/frame
./ext4-disc/frame | gzip -n >ext4-disc/fixture.gz
cd ext4-disc
gzip -dc fixture.gz | shasum -a256 | grep -q '^25b2cb4d241a9be8a59502360237f27d7483baa99d235c7ce0925130d333fbc7 '
swiftc -target arm64-apple-macos15.4 "$src/../VisibleVolume.swift" -o visible-volume
install -m 755 "$src/Ext4.command" Ext4.command
install -m 644 "$src/Journal.pl" Journal.pl
install -m 644 "$src/Saves.pl" Saves.pl
"$src/ext4-replay.sh"
shasum -a256 visible-volume fixture.gz Journal.pl Saves.pl committed.gz interrupted.gz >checksums
bsdtar --format iso9660 --options iso9660:volume-id=PORPOISEPROBE -cf ext4.iso Ext4.command checksums fixture.gz visible-volume Journal.pl Saves.pl committed.gz interrupted.gz
shasum -a256 ext4.iso
