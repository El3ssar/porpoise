#!/bin/bash
# Run in a new private scratch directory containing ntfs.tgz and seed.ntfs.
# Build and test a standalone probe. Never register the app on the build machine.
set -euo pipefail
umask 077
src=$(cd "$(dirname "$0")" && pwd -P)
[[ $# == 0 && $EUID -ne 0 && -f ntfs.tgz && ! -L ntfs.tgz && -f seed.ntfs && ! -L seed.ntfs ]]
echo 'f20e36ee68074b845e3629e6bced4706ad053804cbaf062fbae60738f854170c  ntfs.tgz' | shasum -a 256 -c -
echo '8a72c4bbdfbd028927415e1bb9878459a2229766bb770ceb8bdfc6f63059e8e5  seed.ntfs' | shasum -a 256 -c -
export MACOSX_DEPLOYMENT_TARGET=15.4
mkdir standalone
cd standalone
mkdir ntfs
tar -xf ../ntfs.tgz --strip-components=1 -C ntfs
(
    cd ntfs
    ./configure --disable-shared --enable-static --disable-ntfs-3g --disable-ntfsprogs \
        --disable-ldconfig --disable-mount-helper --disable-plugins
    make -j4 -C libntfs-3g
)
clang -O2 -Wall -Werror -DHAVE_CONFIG_H -Intfs -Intfs/include -Intfs/include/ntfs-3g \
    -c "$src/Snapshot.c" -o Snapshot.o
clang -O2 -Wall -Werror -c "$src/VirtualMac.c" -o VirtualMac.o
common=(-parse-as-library -target arm64-apple-macos15.4 -import-objc-header "$src/Snapshot.h"
    "$src/Fixture.swift" Snapshot.o VirtualMac.o ntfs/libntfs-3g/.libs/libntfs-3g.a)
clang -O2 -Wall -Werror -DHAVE_CONFIG_H -Intfs -Intfs/include -Intfs/include/ntfs-3g \
    -c "$src/MemoryTrial.c" -o MemoryTrial.o
swiftc -parse-as-library -target arm64-apple-macos15.4 -import-objc-header "$src/MemoryTrial.h" \
    "$src/Fixture.swift" "$src/Check.swift" "$src/../GuestUSB.swift" MemoryTrial.o \
    ntfs/libntfs-3g/.libs/libntfs-3g.a -o check
(cd .. && ./standalone/check)
base=Stage/Contents
ext="$base/Extensions/PorpoiseLabModule.appex"
mkdir -p "$ext/Contents/MacOS" "$base/MacOS"
python3 - <<'PY'
from pathlib import Path
import plistlib
base=Path("Stage/Contents")
ext=base/"Extensions/PorpoiseLabModule.appex/Contents"
def plist(path,obj):
    path.write_bytes(plistlib.dumps(obj))
app = dict(
    CFBundleIdentifier="app.porpoise.drivelab", CFBundleName="Porpoise Lab",
    CFBundleDisplayName="Porpoise Lab", CFBundleExecutable="Owner", CFBundleVersion="3",
    CFBundleShortVersionString="1.0", CFBundlePackageType="APPL", LSMinimumSystemVersion="15.4",
)
plist(base/"Info.plist", app)
# The lab module must always decline, allowing the system NTFS driver to proceed.
# Scope the earlier probe to the 64 MiB leaf of the virtual MBR fixture.
media = {"Content Hint": "Windows_NTFS", "Size": 67108864, "Leaf": True, "Whole": False}
settings = dict(
    EXExtensionPointIdentifier="com.apple.fskit.fsmodule", FSShortName="porpoise-lab",
    FSSupportsBlockResources=True, FSSupportsPathURLs=False, FSSupportsGenericURLResources=False,
    FSPersonalities={"PorpoiseLab": {"FSName": "Porpoise Lab"}},
    FSMediaTypes={"Windows_NTFS": {"FSProbeOrder": 999, "FSMediaProperties": media}},
)
app.update(
    CFBundleIdentifier="app.porpoise.drivelab.module", CFBundleExecutable="Probe",
    CFBundlePackageType="XPC!", EXAppExtensionAttributes=settings,
)
plist(ext/"Info.plist",app)
plist(Path("module.plist"),{"com.apple.developer.fskit.fsmodule":True,"com.apple.security.app-sandbox":True})
PY
swiftc "${common[@]}" -application-extension "$src/Probe.swift" -o "$ext/Contents/MacOS/Probe"
swiftc -parse-as-library -target arm64-apple-macos15.4 -import-objc-header "$src/Snapshot.h" VirtualMac.o "$src/Owner.swift" -o "$base/MacOS/Owner"
codesign --force -s - --entitlements module.plist "$ext"
codesign --force -s - Stage
codesign --verify --strict --deep Stage
otool -L "$ext/Contents/MacOS/Probe" > dependencies
grep -F '/FSKit.framework/' dependencies
if grep -Ei 'libfuse|libntfs|/usr/local|/opt/' dependencies; then exit 1; fi
# Static signature checks pass even when macOS refuses to launch the extension.
# Keep the ad hoc build for inspection only. Never distribute it as a guest app.
nm "$ext/Contents/MacOS/Probe" > symbols
grep -q ' _inspect_snapshot$' symbols
if grep -q ' _memory_trial$' symbols; then exit 1; fi
echo 'Compile-only FSKit build. Live use requires a provisioned module.'
