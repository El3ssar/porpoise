#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
export MACOSX_DEPLOYMENT_TARGET=15.0
mkdir -p build/filesystems
clang -O2 -Wall -Werror scripts/filesystems/ext4-control.c -o build/filesystems/ext4-control
codesign --force --options runtime -s - build/filesystems/ext4-control
clang -O2 -Wall -Werror scripts/filesystems/drive-service.c -framework DiskArbitration \
    -framework CoreFoundation -framework SystemConfiguration -framework IOKit -o build/filesystems/drive-service
codesign --force --options runtime -s - build/filesystems/drive-service
clang -O2 -Wall -Werror Tests/FilesystemEngines/drive.c -framework DiskArbitration -framework CoreFoundation -o build/filesystems/test-drive
xcrun swiftc Tests/FilesystemEngines/VisibleVolume.swift -o build/filesystems/visible-volume
clang -O2 -Wall -Werror Tests/FilesystemEngines/events.c -framework DiskArbitration -framework CoreFoundation -o build/filesystems/test-events
clang -O2 -Wall -Werror -Wno-unused-function Tests/FilesystemEngines/worker_exit.c -framework DiskArbitration -framework CoreFoundation -o build/filesystems/worker-exit
build/filesystems/worker-exit
