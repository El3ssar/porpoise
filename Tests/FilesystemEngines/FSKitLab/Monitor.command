#!/bin/bash
# Nonprivileged diagnostic for the offline guest. No disk commands.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
[[ $# == 0 && $EUID -ne 0 && $(sysctl -n hw.model) == VirtualMac* ]] || exit 1
cd "$(dirname "$0")"
[[ $(pwd -P) == /Volumes/PORPOISEPROBE ]] || exit 2
mount | grep -F " on $(pwd -P) (" | grep -Fq 'read-only' || exit 2
shasum -a 256 -c checksums
echo "Waiting for the guest FSKit probe. Silence is inconclusive."
exec /usr/bin/log stream --style compact --predicate 'subsystem == "app.porpoise.drivelab.module" AND category == "fixture"'
