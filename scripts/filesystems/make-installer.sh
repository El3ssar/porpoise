#!/bin/bash
# Independent NTFS and ext4 qualification and a separate release review are required.
echo "Drive installation held pending independent qualification." >&2
exit 1

# Builds one local installer for the app and the independent drive service.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ ${1:-} != --repackage ]]; then
    scripts/filesystems/build.sh
    scripts/make-app.sh
fi
scripts/filesystems/build-service.sh
codesign --verify --deep --strict build/Porpoise.app
stage=$(mktemp -d "$PWD/build/installer.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
root="$stage/root"
helper="$root/Library/PrivilegedHelperTools/app.porpoise.drives"
mkdir -p "$root/Library/LaunchDaemons" "$helper/licenses"

# Defense in depth for the staging recipe. No write-capable worker belongs
# in the payload, even if a future change lifts the separate build hold.
for name in drive-service ext4-control; do
    install -m 755 "build/filesystems/$name" "$helper/$name"
    codesign --force --options runtime -s - "$helper/$name"
    codesign --verify --strict "$helper/$name"
done
install -m 755 scripts/filesystems/drive-control "$helper/drive-control"
install -m 644 build/filesystems/licenses/* "$helper/licenses/"
install -m 644 scripts/filesystems/app.porpoise.drives.plist "$root/Library/LaunchDaemons/"
plutil -lint "$root/Library/LaunchDaemons/app.porpoise.drives.plist"
version=$(plutil -extract CFBundleVersion raw build/Porpoise.app/Contents/Info.plist)
# Existing installations can add drive support without replacing the app.
pkgbuild --root "$root" --install-location / --ownership recommended \
    --identifier app.porpoise.drives --version "$version" --scripts scripts/filesystems/installer \
    build/Porpoise-Drives-Only.pkg
mkdir -p "$root/Applications"
ditto build/Porpoise.app "$root/Applications/Porpoise.app"
pkgbuild --analyze --root "$root" "$stage/components.plist"
# Do not follow a copy in ~/Applications or a developer build.
python3 - "$stage/components.plist" <<'PY'
import plistlib, sys
from pathlib import Path
path = Path(sys.argv[1])
components = plistlib.loads(path.read_bytes())
for component in components:
    component["BundleIsRelocatable"] = False
path.write_bytes(plistlib.dumps(components))
PY
pkgbuild --root "$root" --install-location / --ownership recommended \
    --component-plist "$stage/components.plist" --identifier app.porpoise.with-drives \
    --version "$version" --scripts scripts/filesystems/installer build/Porpoise-Drives.pkg
