#!/bin/bash
# Offline macOS test after ext4-disc.sh. Supply the pinned NTFS-3G archive
# and Windows seed used by build.sh. Source archives from codeload.github.com
# /schnierk/ExtBridge/tar.gz/37d2012fb64c66d97a8f20c986a21c6bfaf05afe (ext.tar.gz)
# /qsw745/volisle/tar.gz/52d33644db5d2e9d6c40ec05db6c0c4de6fc1482 (v.tar.gz)
# This only exercises callback code. No signed extensions, devices or OS mounts.
set -euo pipefail
umask 077
[[ $# == 0 && $EUID -ne 0 && $(stat -f '%u:%Lp' .) == "$EUID:700" ]] || exit 1
src=$(cd "$(dirname "$0")" && pwd -P)
mkdir callbacks
for f in v.tar.gz ext.tar.gz ntfs.tgz seed.ntfs seed.ext4 ext4-disc/replay/{committed,interrupted}; do
    [[ -f $f && ! -L $f ]] || exit 2
    cp "$f" callbacks/
done
cd callbacks
shasum -a256 -c <<'END'
0575087d4520b0f782f58471ae52db6544f4134293aaf9c03c178e4e5e71c258  v.tar.gz
671b6e687756ec3d8e03d8c12446d539995857d29a2357cafd055b3cefa72d99  ext.tar.gz
f20e36ee68074b845e3629e6bced4706ad053804cbaf062fbae60738f854170c  ntfs.tgz
8a72c4bbdfbd028927415e1bb9878459a2229766bb770ceb8bdfc6f63059e8e5  seed.ntfs
ef96dd97f9e4e2a241c5c2875d7836b0c27937fd9cf3186777c375032c4d0add  seed.ext4
8c1733ad6c93e8fda0675ec44292a9e32ab93ceff697c6722e23afcc3cde8bf1  committed
0f98cf86d9935c634ea3531af41d86cd186d4f88f23848b1d56d2b823765b1d4  interrupted
END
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
./ntfs-trial <seed.ntfs >after.ntfs
7zz t after.ntfs
7zz x -so after.ntfs document | python3 -c 'import sys
if sys.stdin.buffer.read() != bytes((i * 13) % 256 for i in range(65537)):
    raise SystemExit("NTFS data mismatch")'

clang -O2 -Wall -Wextra -Werror -Icore/include -c "$src/ExtBridgeTrial.c"
clang -O2 -Icore/include core/src/{alloc,cache,crc,dir,extent,hash,inode,journal,ops,super,verify,xattr}.c \
    ExtBridgeTrial.o -lpthread -o ext4-trial
cp seed.ext4 before.ext4
./ext4-trial stress <seed.ext4 >after.ext4
perl "$src/Journal.pl"
e2fsck -fn after.ext4
for mode in committed interrupted; do
    ./ext4-trial replay <"$mode" >after.ext4
    perl "$src/Journal.pl" "$mode"
    e2fsck -fn after.ext4
done

# Compare the two replay implementations after each write of an atomic save.
# No sector tearing, reordering or physical durability is modeled here.
printf previous >previous
printf complete >complete
./ext4-trial capture <seed.ext4 | (
    i=0
    committed=0
    while true; do
        perl -e 'my $n = read(STDIN, my $b, 67108864); defined $n or die; print $b or die' >cut.ext4
        [[ -s cut.ext4 ]] || break
        [[ $(stat -f %z cut.ext4) == 67108864 ]] || exit 3
        i=$((i+1))
        cp cut.ext4 reference.ext4
        e2fsck -E journal_only -p reference.ext4
        ./ext4-trial replay <cut.ext4 >recovered.ext4
        for f in reference.ext4 recovered.ext4; do
            e2fsck -fn "$f" >check.log 2>&1 || { cat check.log;exit 1; }
            debugfs -R 'cat /doc' "$f" >"$f.doc" 2>/dev/null
            if cmp -s "$f.doc" previous; then
                [[ $committed == 0 ]] || exit 6
                debugfs -R 'cat /pending' "$f" 2>/dev/null | cmp - complete
            else
                cmp "$f.doc" complete
                [[ $i -gt 1 ]] || exit 6
                committed=1
                debugfs -R 'stat /pending' "$f" 2>&1 | grep -F 'File not found' >/dev/null
            fi
        done
        cmp reference.ext4.doc recovered.ext4.doc
        echo "cut $i: $(cat recovered.ext4.doc)"
    done
    [[ $i -ge 2 && $committed == 1 ]]
)

# Separate build of the proposed core correction. Never patch the signed app.
# Keep the original binary above for comparisons against the published source.
for mode in fault transient; do
    status=0
    ./ext4-trial "$mode" <seed.ext4 2>baseline.log || status=$?
    [[ $status == 9 ]] && grep -Fxq 'Sync retry lost device error' baseline.log || exit 9
    echo "Reproduced original sync error loss ($mode)"
done
patch -p0 -F0 <"$src/extbridge-sync.patch"
clang -O2 -Icore/include core/src/{alloc,cache,crc,dir,extent,hash,inode,journal,ops,super,verify,xattr}.c \
    ExtBridgeTrial.o -lpthread -o corrected-trial
./corrected-trial fault <seed.ext4
./corrected-trial transient <seed.ext4
./corrected-trial stress <seed.ext4 >after.ext4
perl "$src/Journal.pl"
e2fsck -fn after.ext4

# Compile-check the Swift error propagation against the same source revision.
# No app is built, signed or registered here. This requires the macOS 26 SDK.
tar -xf ext.tar.gz --strip-components=1 \
    ExtBridge-37d2012fb64c66d97a8f20c986a21c6bfaf05afe/macos/Shared \
    ExtBridge-37d2012fb64c66d97a8f20c986a21c6bfaf05afe/macos/Extension
patch -p0 -F0 <"$src/extbridge-fskit.patch"
echo 'module L2MCore { header "l2m/l2m.h" export * }' >core/include/module.modulemap
swiftc -parse-as-library -typecheck -Icore/include -target arm64-apple-macos26.0 \
    -module-cache-path "$PWD/ModuleCache" macos/Shared/Shared.swift macos/Extension/*.swift
