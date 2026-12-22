#!/bin/bash
# Compile and package only. Run after ext4-seed.sh in the same private directory.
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
shasum -a256 visible-volume fixture.gz >checksums
bsdtar --format iso9660 --options iso9660:volume-id=PORPOISEPROBE -cf ext4.iso Ext4.command checksums fixture.gz visible-volume
shasum -a256 ext4.iso
