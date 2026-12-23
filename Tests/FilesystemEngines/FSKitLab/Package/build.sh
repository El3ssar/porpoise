#!/bin/bash
# Build only. This package refuses a host install and accepts only known synthetic media.
set -euo pipefail
umask 022
[[ $# == 2 && $EUID -ne 0 && $(stat -f '%u:%Lp' .) == "$EUID:700" ]] || exit 1
src=$(cd "$(dirname "$0")" && pwd -P)
repo=$(cd "$src/../../../.." && pwd -P)
id=app.porpoise.lab.drives
root=$PWD/payload
codesign --verify --strict --deep "$2"
[[ $(plutil -extract CFBundleIdentifier raw "$2/Contents/Info.plist") == app.porpoise.Porpoise ]] || exit 1
python3 -B "$repo/scripts/filesystems/native/providers.py" stage "$1" "$root"
ditto "$2" "$root/Applications/Porpoise.app"
helper=$root/Library/PrivilegedHelperTools/$id
mkdir -p "$helper" "$root/Library/LaunchDaemons" hooks
clang -Wall -Wextra -Werror -O2 -target arm64-apple-macos15.4 -DPORPOISE_PACKAGE_TRIAL \
    -framework DiskArbitration -framework IOKit -framework CoreFoundation "$src/../USBApproval.c" -o "$helper/drive-service"
codesign --force --options runtime -s - "$helper/drive-service"
setup="$helper/Porpoise Drive Setup.app"
mkdir -p "$setup/Contents/MacOS"
swiftc -parse-as-library -O -target arm64-apple-macos15.4 "$src/DriveSetup.swift" -o "$setup/Contents/MacOS/DriveSetup"
python3 - "$setup/Contents/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "wb") as file:
    plistlib.dump(dict(CFBundleIdentifier="app.porpoise.lab.drives.setup", CFBundleVersion="1",
                       CFBundleName="Porpoise Drive Setup", CFBundleExecutable="DriveSetup",
                       CFBundlePackageType="APPL", LSMinimumSystemVersion="15.4"), file)
PY
codesign --force --options runtime -s - "$setup"
echo "$id" >"$helper/owner"
bash -n "$src/lifecycle.sh"
install -m 755 "$src/lifecycle.sh" "$helper/remove-porpoise"
for step in preinstall postinstall; do install -m 755 "$src/lifecycle.sh" "hooks/$step"; done
python3 - "$root" "$id" <<'PY'
from pathlib import Path
import hashlib, plistlib, sys
root, label = Path(sys.argv[1]), sys.argv[2]
base = "Library/PrivilegedHelperTools/" + label
for fs in ("ntfs", "ext4"):
    name = label + "." + fs
    plist = dict(Label=name, KeepAlive=True, ThrottleInterval=5, ProcessType="Background",
                 ProgramArguments=["/" + base + "/drive-service", fs])
    (root / "Library/LaunchDaemons" / (name + ".plist")).write_bytes(plistlib.dumps(plist))
manifest = []
for item in sorted(root.rglob("*")):
    if item.is_file() and not item.is_symlink():
        path = item.relative_to(root).as_posix()
        if "\n" in path or "\\" in path:
            raise ValueError("Invalid manifest entry")
        manifest.append(hashlib.sha256(item.read_bytes()).hexdigest() + "  " + path + "\n")
(root / base / "files.sha256").write_text("".join(manifest))
PY
# Do not apply the private staging directory's 0700 mode to the guest root.
chmod 755 "$root"
chmod 1755 "$root/Library/PrivilegedHelperTools"
pkgbuild --analyze --root "$root" components.plist
python3 - <<'PY'
import plistlib
from pathlib import Path
path = Path("components.plist")
items = plistlib.loads(path.read_bytes())
def fix(entries):
    for entry in entries:
        entry.update(BundleIsRelocatable=False, BundleOverwriteAction="upgrade")
        fix(entry.get("ChildBundles", []))
fix(items)
path.write_bytes(plistlib.dumps(items))
PY
version=$(plutil -extract CFBundleVersion raw "$2/Contents/Info.plist")
pkgbuild --root "$root" --install-location / --ownership recommended --scripts hooks \
    --identifier "$id" --version "$version" --component-plist components.plist staged.pkg
# Leave existing system directories (notably /Applications) under macOS control.
pkgutil --expand staged.pkg component
python3 - <<'PY'
from pathlib import Path
import xml.etree.ElementTree as ET
path = Path("component/PackageInfo")
xml = ET.parse(path)
assert xml.getroot().get("install-location") == "/"
xml.getroot().set("overwrite-permissions", "false")
xml.write(path, encoding="utf-8", xml_declaration=True)
PY
pkgutil --flatten component Porpoise-Lab.pkg
pkgutil --expand-full Porpoise-Lab.pkg expanded
grep -q 'overwrite-permissions="false"' expanded/PackageInfo
for hook in preinstall postinstall; do cmp hooks/"$hook" expanded/Scripts/"$hook"; done
(cd expanded/Payload && shasum -a 256 --quiet -c "Library/PrivilegedHelperTools/$id/files.sha256")
for app in expanded/Payload/Applications/{Porpoise.app,Porpoise\ Drivers/*.app}; do
    codesign --verify --deep --strict "$app"
done
shasum -a256 Porpoise-Lab.pkg
mkdir disc
cp Porpoise-Lab.pkg disc/
cd disc
swiftc -target arm64-apple-macos15.4 "$src/../../VisibleVolume.swift" -o visible-volume
for name in Install Remove Status Setup; do
    install -m 755 "$src/Manage.command" "$name.command"
done
for name in NTFS Ext4USB; do
    install -m 755 "$src/../USB.command" "$name.command"
done
install -m 755 "$src/Stress.command" Stress.command
install -m 644 "$src/../USBWorkload.pl" USBWorkload.pl
for cmd in *.command; do bash -n "$cmd"; done
shasum -a256 *.command USBWorkload.pl visible-volume Porpoise-Lab.pkg >checksums
bsdtar --format iso9660 --options iso9660:volume-id=PORPOISEPROBE -cf ../Candidate.iso \
    *.command USBWorkload.pl visible-volume Porpoise-Lab.pkg checksums
mkdir ../readback
bsdtar -xf ../Candidate.iso -C ../readback
(cd ../readback && shasum -a256 -c checksums)
cmp checksums ../readback/checksums
shasum -a256 ../Candidate.iso
