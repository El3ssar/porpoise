#!/bin/bash
set -euo pipefail
src=$(cd "$(dirname "$0")" && pwd -P)
cp "$1" ntfs.tgz
echo 'f20e36ee68074b845e3629e6bced4706ad053804cbaf062fbae60738f854170c  ntfs.tgz' | shasum -a 256 -c -
mkdir library
tar -xf ntfs.tgz --strip-components=1 -C library
cd library
export MACOSX_DEPLOYMENT_TARGET=15.4
./configure --disable-shared --enable-static --disable-ntfs-3g --disable-ntfsprogs \
    --disable-ldconfig --disable-mount-helper --disable-plugins >../configure.log
make -j6 -C libntfs-3g >../compile.log
clang -O2 -Wall -Werror -DHAVE_CONFIG_H -I. -Iinclude -Iinclude/ntfs-3g \
    "$src/screen.c" libntfs-3g/.libs/libntfs-3g.a -framework CoreFoundation -o ../screen
# libntfs-3g includes absolute object paths in its debug map. Remove those
# before signing the helper, including for builds inside a home directory.
strip -S ../screen
if LC_ALL=C grep -aFq "$PWD/" ../screen; then exit 1; fi
