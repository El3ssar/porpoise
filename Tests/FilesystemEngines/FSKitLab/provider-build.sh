#!/bin/bash
# Called in a fresh private directory with pinned archives. No device backend.
set -euo pipefail
umask 077
[[ $# == 0 && $EUID -ne 0 && $(stat -f '%u:%Lp' .) == "$EUID:700" ]] || exit 1
src=$(cd "$(dirname "$0")" && pwd -P)
shasum -a256 -c <<'END'
0575087d4520b0f782f58471ae52db6544f4134293aaf9c03c178e4e5e71c258  v.tar.gz
671b6e687756ec3d8e03d8c12446d539995857d29a2357cafd055b3cefa72d99  ext.tar.gz
f20e36ee68074b845e3629e6bced4706ad053804cbaf062fbae60738f854170c  ntfs.tgz
END
bash "$src/journal-trial.sh"
mkdir ntfs
tar -xf ntfs.tgz --strip-components=1 -C ntfs
tar -xf v.tar.gz --strip-components=3 volisle-52d33644db5d2e9d6c40ec05db6c0c4de6fc1482/packages/VolisleNTFS/bridge
tar -xf ext.tar.gz --strip-components=1 ExtBridge-37d2012fb64c66d97a8f20c986a21c6bfaf05afe/core
(
    cd ntfs
    ./configure --disable-shared --enable-static --disable-ntfs-3g --disable-ntfsprogs \
        --disable-ldconfig --disable-mount-helper --disable-plugins
    make -j4 -C libntfs-3g
)
clang -O2 -DHAVE_CONFIG_H -Intfs/include -Intfs -DNK_NO_BITLOCKER -c bridge/ntfs_bridge.c
clang -O2 -Wall -Wextra -Werror -Ibridge "$src/VolisleTrial.c" ntfs_bridge.o \
    ntfs/libntfs-3g/.libs/libntfs-3g.a -framework CoreFoundation -o ntfs-trial
clang -O2 -Wall -Wextra -Werror -Icore/include -c "$src/ExtBridgeTrial.c"
clang -O2 -Icore/include core/src/{alloc,cache,crc,dir,extent,hash,inode,journal,ops,super,verify,xattr}.c \
    ExtBridgeTrial.o -lpthread -o ext4-trial
