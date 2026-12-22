#!/bin/bash
# Called by provider-build.sh after archive pin verification.
set -euo pipefail
umask 077
[[ $# == 0 && $EUID -ne 0 && $(stat -f '%u:%Lp' .) == "$EUID:700" ]] || exit 1
echo '0575087d4520b0f782f58471ae52db6544f4134293aaf9c03c178e4e5e71c258  v.tar.gz' | shasum -a256 -c -
src=$(cd "$(dirname "$0")" && pwd -P)
prefix=volisle-52d33644db5d2e9d6c40ec05db6c0c4de6fc1482/apps/extension/Sources
mkdir journal
cd journal
tar -xf ../v.tar.gz --strip-components=4 "$prefix"/{WriteJournal,WriteJournalStore,NTFSVolume}.swift
sed '/^final class JournaledIO/,$d' WriteJournal.swift >Session.swift
for mode in ORIGINAL PATCHED; do
    echo "Testing $mode sync behavior in isolation"
    mkdir "$mode"
    if [[ $mode == PATCHED ]]; then
        # Always start a checkpoint on sync, preserve failure across retries.
        # Test-only modification. The signed extension remains unchanged.
        sed -i '' -e '821,825d' -e '828c\
                : checkpointJournal(force: true)
' -e '831,840d' NTFSVolume.swift
    fi
    {
        echo 'import Foundation'
        echo 'import FSKit'
        echo 'import os'
        echo 'extension Volume {'
        sed -n '/^    func synchronize(flags:/,/^    }$/p; /^    fileprivate func checkpointJournal(force:/,/^    }$/p' NTFSVolume.swift
        echo '}'
    } >Methods.swift
    swiftc -D "$mode" -target arm64-apple-macos15.4 "$src/JournalTrial.swift" \
        Session.swift WriteJournalStore.swift Methods.swift -o "$mode/trial"
    (cd "$mode" && mkdir records-{1,2,4} && ./trial)
done
