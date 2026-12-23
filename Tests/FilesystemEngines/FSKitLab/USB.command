#!/bin/bash
# Fixed-media VZ USB test only. Does not certify removable-media presentation.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
[[ $# == 0 && $EUID -ne 0 && $(sysctl -n hw.model) == VirtualMac* ]] || exit 1
cd "$(dirname "$0")"
disc=$(pwd -P)
[[ $disc == /Volumes/PORPOISEPROBE ]] || exit 2
mount | grep -F " on $disc (cd9660," | grep -F 'read-only' >/dev/null
shasum -a 256 -c checksums
case "${0##*/}" in
    NTFS.command) format=ntfs; provider=volisle; p=/Volumes/PorpoiseWindows ;;
    Ext4USB.command) format=ext4; provider=extbridge; p=/Volumes/PorpoiseExt ;;
    *) exit 2 ;;
esac
work=$(mktemp -d /private/tmp/porpoise-hotplug-XXXXXXXX)
cd "$work"
unset PORPOISE_REQUIRE_LOCAL PORPOISE_REQUIRE_RO
field() { plutil -extract "$1" raw -o - "$2"; }
bound() {
    diskutil info -plist "$dev" >part
    diskutil info -plist "$whole" >parent
    [[ $(field BusProtocol part) == USB && $(field Internal part) == false &&
       $(field Size part) == 67108864 && $(field DeviceIdentifier part) == "$dev" &&
       $(field ParentWholeDisk part) == "$whole" && $(field PartitionMapPartitionOffset part) == 1048576 &&
       $(field BusProtocol parent) == USB && $(field Internal parent) == false &&
       $(field Size parent) == 71303168 && $(field DeviceIdentifier parent) == "$whole" &&
       $(field Content parent) == FDisk_partition_scheme ]] || exit 3
}

client() {
    if [[ $# == 1 ]]; then
        dev=$1
    else
        trap 'printf N >&8' EXIT
        read -r dev
    fi
    [[ $dev =~ ^disk[0-9]+s1$ ]] || exit 3
    whole=${dev%s1}
    fixed_external() {
        bound
        [[ $(field MountPoint part) == "$p" && $(field Ejectable part) == true &&
           $(field RemovableMediaOrExternalDevice part) == true && $(field Removable part) == false ]] || exit 5
        mount | grep -F "/dev/$dev on $p ($provider," || exit 5
        "$disc/visible-volume" "$p" 2>caps || { cat caps; return 1; }
        cat caps
        grep -Fq 'kernelLocal=yes foundationLocal=yes' caps &&
        grep -Fq 'internal=no noBrowse=no hiddenFlag=no foundationHidden=no' caps &&
        grep -Fq 'nodevNosuidNoexec=yes' caps || exit 5
    }
    printf 'Porpoise synthetic payload\n' >pattern

    fixed_external
    echo 'Verified fixed USB presentation'
    [[ ! -e "$p/Foundation document.bin" && ! -L "$p/Foundation document.bin" ]] || exit 6
    "$disc/visible-volume" "$p" "$work/pattern"
    cmp pattern "$p/Foundation document.bin"
    mkdir "$p/save"
    cp pattern "$p/save/new"
    mv "$p/save/new" "$p/save/saved"
    cmp pattern "$p/save/saved"
    rm "$p/save/saved"
    rmdir "$p/save"
    sync
    fixed_external
    echo 'Fixed USB save and rename passed'
    printf '%s\n' "$dev" >completed
    if [[ $# == 1 ]]; then
        echo 'Eject using Finder before disconnecting.'
        return
    fi
    printf Y >&8
    trap - EXIT
}
# The installed service owns the mount and keeps it available to Finder.
if [[ -f "$disc/Porpoise-Lab.pkg" && ! -e "$disc/usb-approval" ]]; then
    launchctl print "system/app.porpoise.lab.drives.$format" >service
    grep -q 'state = running' service
    for ((i=0;i<60;i++)); do
        if device=$(/Library/PrivilegedHelperTools/app.porpoise.lab.drives/drive-service check "$format"); then
            client "$device"
            exit 0
        fi
        sleep 1
    done
    exit 9
fi
# The client only receives a name after the controller verifies both seeds,
# both signed bundles, the current media and the kernel mount flags.
mkfifo reply
exec 8<>reply
set +e
sudo -k -- "$disc/usb-approval" "$format" <&8 | (set -e; client)
results=("${PIPESTATUS[@]}")
set -e
echo "Controller and client results: ${results[*]}"
if [[ ${results[*]} != '0 0' ]]; then
    exit 8
fi
exec 8>&-
read -r dev <completed
for ((i=0;i<30;i++)); do
    mount >listing
    if grep -q "^/dev/$dev on " listing; then
        sleep 1
    else
        [[ $? == 1 ]] || exit 7
        echo 'Guest USB unmount confirmed'
        exit 0
    fi
done
exit 7
