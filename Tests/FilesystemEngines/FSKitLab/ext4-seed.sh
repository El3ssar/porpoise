#!/bin/bash
# Offline fixture generator. Run in an empty private lab directory with e2fsprogs 1.47.4.
set -euo pipefail
umask 077
[[ $# == 0 && $EUID -ne 0 && ! -e seed.ext4 && ! -L seed.ext4 ]] || exit 1
[[ $(stat -f '%u:%Lp' .) == "$EUID:700" ]] || exit 1
work=$(mktemp -d ./ext4-seed.XXXXXXXX)
E2FSPROGS_FAKE_TIME=1700000000 mke2fs -q -t ext4 -b 4096 -I 256 -L PorpoiseLabExt \
    -U 891913ea-b0b8-4a81-900a-75f58b1f1656 \
    -E hash_seed=8247a182-22d1-408c-a309-1923e2205aec,lazy_itable_init=0,lazy_journal_init=0,nodiscard \
    -O none,has_journal,extent,filetype,metadata_csum,64bit,flex_bg,sparse_super,large_file,huge_file,dir_nlink,extra_isize \
    "$work/fixture" 16384
echo "ef96dd97f9e4e2a241c5c2875d7836b0c27937fd9cf3186777c375032c4d0add  $work/fixture" | shasum -a 256 -c -
e2fsck -fn "$work/fixture"
python3 -c 'import os,sys; os.link(sys.argv[1], "seed.ext4", follow_symlinks=False)' "$work/fixture"
unlink "$work/fixture"
rmdir "$work"
