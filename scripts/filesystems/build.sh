#!/bin/bash
# Local experiment. No install step, system registration or Apple developer account.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
out="$root/build/filesystems"
mkdir -p "$out/cache"
tmp=$(mktemp -d /private/tmp/porpoise-engines.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
export MACOSX_DEPLOYMENT_TARGET=15.0
fetch() {
    local file="$out/cache/$1.tgz"
    if [ ! -f "$file" ]; then
        curl --fail --location --silent --show-error --proto '=https' --proto-redir '=https' --retry 2 --retry-all-errors --connect-timeout 20 --max-time 120 "$2" -o "$tmp/$1.tgz"
        mv "$tmp/$1.tgz" "$file"
    fi
    echo "$3  $file" | shasum -a 256 -c -
    mkdir "$1"
    tar -xf "$file" --strip-components=1 -C "$1"
}
fetch darwin https://codeload.github.com/marcelcotta/DarwinFUSE/tar.gz/93a74b6c3e42be2c735ac87f481f262d4fcf2095 7ba2c7ae06a56c665f5cd3b560bd60f257075a8a08cb8c8f0870813af69017a8
fetch ntfs https://distfiles.macports.org/ntfs-3g/ntfs-3g_ntfsprogs-2022.10.3.tgz f20e36ee68074b845e3629e6bced4706ad053804cbaf062fbae60738f854170c
fetch ext https://mirrors.edge.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v1.47.2/e2fsprogs-1.47.2.tar.gz 7a959221c1b1cc6e28b7d7a4e204a2ffd8ec6d8a2de4461c482b64c5f4463cca

(cd darwin && patch -p1 < "$root/scripts/filesystems/darwinfuse.patch")
# Private Unix socket only. Disallow devices, executable files and setuid bits.
sed -i '' 's/soft,intr,retrycnt=0/soft,intr,retrycnt=0,nodev,nosuid,noexec/g' darwin/src/darwinfuse.c
clang -std=c11 -O2 -D_FILE_OFFSET_BITS=64 -DDFUSE_TCP_FALLBACK=0 -Idarwin/include -Idarwin/src -c darwin/src/*.c
ar rcs libdarwinfuse.a ./*.o
clang -std=c11 -O2 -D_FILE_OFFSET_BITS=64 -DDFUSE_TCP_FALLBACK=0 -Idarwin/include -Idarwin/src \
    -Wl,-dead_strip "$root/Tests/FilesystemEngines/sync_probe.c" inode_table.o nfs4_xdr.o -o check-sync
./check-sync
clang -Idarwin/include -c "$root/Tests/FilesystemEngines/callbacks.c" -o probe.o

(
    cd ntfs
    patch -p1 < "$root/scripts/filesystems/ntfs.patch"
    ./configure --disable-shared --enable-static --with-fuse=external --disable-ldconfig \
        --disable-mount-helper --disable-plugins FUSE_MODULE_CFLAGS="-I$tmp/darwin/include" \
        FUSE_MODULE_LIBS="$tmp/libdarwinfuse.a"
    make -j6 -C libntfs-3g
    lab="$root/Tests/FilesystemEngines/FSKitLab"
    clang -O2 -Wall -Werror -DHAVE_CONFIG_H -I. -Iinclude -Iinclude/ntfs-3g \
        "$lab/MemoryTrial.c" "$lab/MemoryCheck.c" libntfs-3g/.libs/libntfs-3g.a \
        -framework CoreFoundation -o ../memory-check
    make -j6 -C src ntfs-3g
    make -j6 -C ntfsprogs mkntfs ntfsfix
    clang ../probe.o ../fuse_opt.o src/ntfs_3g-*.o libntfs-3g/.libs/libntfs-3g.a -framework CoreFoundation -o ../check-ntfs
    # Compile a separate probe that reports a failure after the real close.
    # Never link this object into either worker.
    sed -i '' 's/if (ntfs_umount(ctx->vol, FALSE)) {/if (ntfs_umount(ctx->vol, FALSE) || (errno = EIO)) {/' src/ntfs-3g.c
    rm src/ntfs_3g-ntfs-3g.o
    make -C src ntfs_3g-ntfs-3g.o
    clang ../probe.o ../fuse_opt.o src/ntfs_3g-*.o libntfs-3g/.libs/libntfs-3g.a -framework CoreFoundation -o ../fault-ntfs
)
(
    cd ext
    patch -p1 < "$root/scripts/filesystems/fuse2fs.patch"
    ./configure --disable-nls --disable-fuse2fs --enable-libuuid --enable-libblkid
    make -j6 libs
    make -j6 -C e2fsck e2fsck
    make -C misc -j6 journal.o recovery.o revoke.o mke2fs
    clang -O2 -Ilib -I../darwin/include -DFUSE_USE_VERSION=29 -c misc/fuse2fs.c -o ../ext.o
    clang ../ext.o misc/{journal,recovery,revoke}.o lib/*.a ../libdarwinfuse.a -o ../fuse2fs
    clang ../ext.o misc/{journal,recovery,revoke}.o lib/*.a ../probe.o ../fuse_opt.o -o ../check-ext4
    clang -O2 -Ilib -I../darwin/include -DFUSE_USE_VERSION=29 -Dext2fs_flush2=probe_flush -Dext2fs_file_close=probe_close -c misc/fuse2fs.c -o ../fault.o
    clang -Ilib -I../darwin/include -DEXT4_FLUSH_FAULT "$root/Tests/FilesystemEngines/"{callbacks,flush_fault}.c \
        ../fault.o misc/{journal,recovery,revoke}.o lib/*.a ../fuse_opt.o -o ../fault-ext4
)

# Separate processes per operation, using ordinary files only. No transport is linked
# into these probes except option parsing and the test callbacks.
mkdir empty
dd if=/dev/urandom of=data bs=8193 count=1 2>/dev/null
for profile in ntfs ext4 handoff-ext4 handoff-ntfs; do
    fs=${profile#handoff-}
    if [ "$profile" != "$fs" ]; then
        python3 -c 'import sys; sys.stdout.buffer.write(bytes(range(256)) * 32 + bytes(1))' > data
    fi
    image="$tmp/$profile.img"
    mkfile -n 64m "$image"
    if [ "$fs" = ntfs ]; then
        ntfs/ntfsprogs/mkntfs -FQ "$image"
        opts=(-o no_detach,no_def_opts,norecover)
        readonly_opts=(-o ro,no_detach,no_def_opts,norecover)
    else
        if [ "$profile" = handoff-ext4 ]; then
            features=none,has_journal,extent,filetype,metadata_csum,64bit,flex_bg,sparse_super,large_file,huge_file,dir_nlink,extra_isize
            ext/misc/mke2fs -q -F -t ext4 -O "$features" -I 256 -b 4096 "$image"
        else
            ext/misc/mke2fs -q -F -t ext4 "$image"
        fi
        opts=(-f -s -o fakeroot)
        readonly_opts=(-f -s -o ro,fakeroot)
    fi
    if [ "$profile" = handoff-ntfs ]; then
        shasum -a 256 "$image" > "$tmp/clean.before"
        for scenario in loop-error volume-error; do
            program=check-ntfs
            if [ "$scenario" = volume-error ]; then program=fault-ntfs; fi
            status=0
            PROBE_MODE="$scenario" "./$program" "$image" "$tmp/empty" "${readonly_opts[@]}" 2>"$tmp/$scenario.log" || status=$?
            test "$status" = 1
            if [ "$scenario" = volume-error ]; then grep -q 'Failed to close volume' "$tmp/$scenario.log"; fi
            shasum -a 256 -c "$tmp/clean.before"
            echo "NTFS worker propagated $scenario"
        done
        copy="$tmp/interrupted-ntfs.img"
        cp "$image" "$copy"
        status=0
        PROBE_MODE=interrupted ./check-ntfs "$copy" "$tmp/empty" "${opts[@]}" < data || status=$?
        test "$status" = 73
        shasum -a 256 "$copy" > "$copy.before"
        PROBE_MODE=read PROBE_RESULT="$copy.out" ./check-ntfs "$copy" "$tmp/empty" "${readonly_opts[@]}"
        cmp data "$copy.out"
        shasum -a 256 -c "$copy.before"
        echo "NTFS interrupted callback recovered flushed bytes read-only without changing the image"
    fi
    if [ "$profile" = handoff-ext4 ]; then
        for scenario in interrupted close-error flush-error shutdown-error; do
            copy="$tmp/$scenario.img"
            cp "$image" "$copy"
            program=check-ext4
            expected=73
            if [ "$scenario" != interrupted ]; then program=fault-ext4; expected=1; fi
            status=0
            PROBE_MODE="$scenario" "./$program" "$copy" "$tmp/empty" "${opts[@]}" < data || status=$?
            test "$status" = "$expected"
            shasum -a 256 "$copy" > "$copy.before"
            status=0
            PROBE_MODE=write ./check-ext4 "$copy" "$tmp/empty" "${opts[@]}" < data 2>"$copy.reason" || status=$?
            test "$status" = 3
            grep -q 'Refusing an unclean volume' "$copy.reason"
            if [ "$scenario" = interrupted ]; then
                PROBE_MODE=read PROBE_RESULT="$copy.out" ./check-ext4 "$copy" "$tmp/empty" "${readonly_opts[@]}"
                cmp data "$copy.out"
            fi
            shasum -a 256 -c "$copy.before"
            echo "ext4 $scenario refused writable reopen without changing bytes"
        done
    fi
    PROBE_MODE=write ./check-"$fs" "$image" "$tmp/empty" "${opts[@]}" < data
    PROBE_MODE=read PROBE_RESULT="$tmp/$profile.out" ./check-"$fs" "$image" "$tmp/empty" "${opts[@]}"
    cmp data "$profile.out"
    PROBE_MODE=rename ./check-"$fs" "$image" "$tmp/empty" "${opts[@]}"
    shasum -a 256 "$image" > "$profile.before"
    PROBE_MODE=verify PROBE_RESULT="$tmp/$profile.moved" ./check-"$fs" "$image" "$tmp/empty" "${readonly_opts[@]}"
    cmp data "$profile.moved"
    shasum -a 256 -c "$profile.before"
    if [ "$fs" = ext4 ]; then ext/e2fsck/e2fsck -fn "$image"; fi
    echo "$profile callback write, sync, close, reopen, read, rename and read-only verification passed"
done
if [ "${PORPOISE_CI_HANDOFF:-0}" = 1 ]; then
    [[ "$GITHUB_ACTIONS" = true && "$RUNNER_ENVIRONMENT" = github-hosted && "$RUNNER_OS" = macOS && $EUID -ne 0 ]]
    mkdir "$RUNNER_TEMP/handoff"
    for fs in ext4 ntfs; do
        image="$tmp/handoff-$fs.img"
        python3 -B "$root/Tests/FilesystemEngines/check_handoff.py" "$image" "$fs"
        cp "$image" "$RUNNER_TEMP/handoff/callback.$fs"
        cmp "$image" "$RUNNER_TEMP/handoff/callback.$fs"
        echo "${fs}_digest=$(shasum -a 256 "$image" | cut -d' ' -f1)" >> "$GITHUB_OUTPUT"
    done
fi
for binary in ntfs/src/ntfs-3g fuse2fs; do
    strip -S "$binary"
    codesign --force --sign - "$binary"
    install -m 755 "$binary" "$out/"
done
mkdir -p "$out/licenses"
cp darwin/LICENSE "$out/licenses/DarwinFUSE-MIT.txt"
cp ntfs/COPYING "$out/licenses/ntfs-3g-COPYING.txt"
cp ntfs/COPYING.LIB "$out/licenses/ntfs-3g-COPYING.LIB.txt"
cp ext/NOTICE "$out/licenses/e2fsprogs-NOTICE.txt"
mkdir -p "$out/test-tools"
install -m 755 memory-check "$out/test-tools/"
install -m 755 ntfs/ntfsprogs/{mkntfs,ntfsfix} ext/misc/mke2fs ext/e2fsck/e2fsck "$out/test-tools/"
