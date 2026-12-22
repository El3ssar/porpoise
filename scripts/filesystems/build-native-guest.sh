#!/bin/bash
# Compile only. The signed macFUSE package is unpacked as data, never mounted
# or installed by this script. No library or installer goes into the app.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
out="$root/build/filesystems"
tmp=$(mktemp -d /private/tmp/porpoise-native-build.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
cp "$out/cache/ntfs.tgz" .
cp "$out/cache/macfuse-5.5.0.dmg" .
echo 'f20e36ee68074b845e3629e6bced4706ad053804cbaf062fbae60738f854170c  ntfs.tgz' | shasum -a 256 -c -
echo '92c21ef2db4199bcf5bddc8e6efb57b23ecb9715f74ab38cba2c77ab226d3830  macfuse-5.5.0.dmg' | shasum -a 256 -c -
7zz e -y macfuse-5.5.0.dmg 'Install macFUSE.pkg' >/dev/null
xar -xf 'Install macFUSE.pkg' Core.pkg/Payload
mkdir sdk ntfs
tar -xf Core.pkg/Payload -C sdk ./usr/local/include ./usr/local/lib/libfuse.2.dylib
tar -xf ntfs.tgz --strip-components=1 -C ntfs
sdk="$tmp/sdk/usr/local"
export MACOSX_DEPLOYMENT_TARGET=15.4
cd ntfs
patch -p1 < "$root/scripts/filesystems/ntfs.patch"
./configure --disable-shared --enable-static --with-fuse=external --disable-ldconfig \
    --disable-mount-helper --disable-plugins FUSE_MODULE_CFLAGS="-I$sdk/include/fuse -D_FILE_OFFSET_BITS=64 -DFUSE_USE_VERSION=29" \
    FUSE_MODULE_LIBS="$sdk/lib/libfuse.2.dylib"
make -j6 -C libntfs-3g
make -j6 -C src CPPFLAGS=-Dmain=guest_ntfs_main ntfs_3g-ntfs-3g.o ntfs_3g-ntfs-3g_common.o
clang -O2 -Wall -Werror "$root/Tests/FilesystemEngines/native_guest.c" src/ntfs_3g-*.o \
    libntfs-3g/.libs/libntfs-3g.a "$sdk/lib/libfuse.2.dylib" -framework CoreFoundation -o native-guest
codesign --force --sign - native-guest
install -m 755 native-guest "$out/native-guest"
