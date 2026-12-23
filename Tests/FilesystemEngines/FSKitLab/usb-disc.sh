#!/bin/bash
# Build the one-shot tools disc only. No host attach or guest execution.
set -euo pipefail
umask 077
[[ $# == 0 && $EUID -ne 0 && $(stat -f '%u:%Lp' .) == "$EUID:700" ]] || exit 1
src=$(cd "$(dirname "$0")" && pwd -P)
bash -n "$src/USB.command"
mkdir usb-disc
cd usb-disc
clang -target arm64-apple-macos15.4 -Wall -Wextra -Werror \
    -framework DiskArbitration -framework CoreFoundation -framework IOKit \
    "$src/USBApproval.c" -o usb-approval
swiftc -target arm64-apple-macos15.4 "$src/../VisibleVolume.swift" -o visible-volume
install -m 555 "$src/USB.command" NTFS.command
install -m 555 "$src/USB.command" Ext4USB.command
set -- NTFS.command Ext4USB.command visible-volume usb-approval
shasum -a256 "$@" >checksums
bsdtar --format iso9660 --options iso9660:volume-id=PORPOISEPROBE -cf usb.iso "$@" checksums
mkdir check
(cd check && bsdtar -xf ../usb.iso && shasum -a256 -c checksums)
shasum -a256 usb.iso
