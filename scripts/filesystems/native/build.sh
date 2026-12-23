#!/bin/bash
# Build only, in an empty private directory. Arguments are provider cache, app and NTFS-3G archive.
set -euo pipefail
umask 022
[[ $# == 3 && $EUID -ne 0 && $(stat -f '%u:%Lp' .) == "$EUID:700" ]] || exit 1
src=$(cd "$(dirname "$0")" && pwd -P)
id=app.porpoise.native.drives
root=$PWD/payload
codesign --verify --strict --deep "$2"
[[ $(plutil -extract CFBundleIdentifier raw "$2/Contents/Info.plist") == app.porpoise.Porpoise ]] || exit 1
python3 -B "$src/providers.py" stage "$1" "$root"
ditto "$2" "$root/Applications/Porpoise.app"
helper=$root/Library/PrivilegedHelperTools/$id
mkdir -p "$helper" "$root/Library/LaunchDaemons" hooks
clang -Wall -Wextra -Werror -O2 -target arm64-apple-macos15.4 -fblocks \
    -framework DiskArbitration -framework IOKit -framework CoreFoundation "$src/service.c" -o "$helper/drive-service"
bash "$src/build-screen.sh" "$3"
sources="$root/Library/Application Support/Porpoise/Driver Sources"
mkdir "$sources/native"
cp ntfs.tgz library/COPYING library/COPYING.LIB "$src/../ext4-policy.h" "$sources/"
cp "$src/screen.c" "$src/build-screen.sh" "$sources/native/"
install -m 755 screen "$helper/screen"
swiftc -parse-as-library -O -target arm64-apple-macos15.4 "$src/Registration.swift" -o "$helper/registration"
for program in drive-service screen registration; do codesign --force --options runtime -s - "$helper/$program"; done
setup="$root/Applications/Porpoise Drive Setup.app"
mkdir -p "$setup/Contents/MacOS"
swiftc -parse-as-library -O -target arm64-apple-macos15.4 "$src/DriveSetup.swift" -o "$setup/Contents/MacOS/DriveSetup"
python3 - "$setup/Contents/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "wb") as file:
    plistlib.dump(dict(CFBundleIdentifier="app.porpoise.native.drives.setup", CFBundleVersion="1",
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
# Do not apply the private staging directory's 0700 mode to the system root.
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
pkgutil --flatten component Porpoise.pkg
pkgutil --expand-full Porpoise.pkg expanded
grep -q 'overwrite-permissions="false"' expanded/PackageInfo
for hook in preinstall postinstall; do cmp hooks/"$hook" expanded/Scripts/"$hook"; done
(cd expanded/Payload && shasum -a 256 --quiet -c "Library/PrivilegedHelperTools/$id/files.sha256")
for app in expanded/Payload/Applications/{Porpoise.app,Porpoise\ Drive\ Setup.app,Porpoise\ Drivers/*.app} \
    expanded/Payload/Library/PrivilegedHelperTools/"$id"/{drive-service,registration,screen}; do
    codesign --verify --deep --strict "$app"
done
shasum -a256 Porpoise.pkg
