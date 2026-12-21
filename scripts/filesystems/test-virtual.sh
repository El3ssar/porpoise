#!/bin/bash
# Run as the logged-in user. Only test binaries accept virtual drive events.
set -euo pipefail
cd "$(dirname "$0")/../.."
[[ $EUID -ne 0 ]] || { echo "Run without sudo." >&2; exit 1; }
if [[ $# -eq 1 && $1 == --offline ]]; then
    echo "Synthetic checks only. Independent filesystem qualification remains required."
    exec python3 -B Tests/FilesystemEngines/ext4_policy_tests.py
fi
echo "Virtual mount and package testing held pending independent qualification. Use --offline for synthetic checks." >&2
exit 1

# Retain the lab requirements for separate review before any release.
scripts/filesystems/build-service.sh
workers="$PWD/build/filesystems"
if [[ $# -eq 1 ]]; then
    stage=$(mktemp -d "$PWD/build/drive-test.XXXXXXXX")
    trap 'rm -rf "$stage"' EXIT
    pkgutil --expand-full "$1" "$stage/pkg"
    workers="$stage/pkg/Payload/Library/PrivilegedHelperTools/app.porpoise.drives"
    for binary in drive-service fuse2fs ntfs-3g; do
        codesign --verify --strict "$workers/$binary"
    done
    cmp scripts/filesystems/drive-control "$workers/drive-control"
elif [[ $# -gt 1 ]]; then
    echo "Usage: $0 [Porpoise-Drives.pkg]" >&2
    exit 1
fi
for suite in mount virtual_drives events full_volume; do
    echo "Running $suite"
    # Keep driver protocol traces out of normal output. Show the last diagnostics on failure.
    if ! result=$(python3 -B "Tests/FilesystemEngines/$suite.py" "$workers" 2>&1 |
        awk '!/^\[DarwinFUSE\]/'); then
        echo "$result" | tail -30 >&2
        exit 1
    fi
    echo "$result" | grep -E 'passed|rejected unchanged'
done
