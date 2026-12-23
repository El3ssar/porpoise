#!/bin/bash
# Compare the two name scanners in isolation with the shipping optimizer.
# Only copy the core module and the identical scale test, without app dependencies.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/porpoise-scale.XXXXXXXX")
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$work"' EXIT
mkdir -p "$work/Sources" "$work/Tests/PorpoiseCoreTests"
cp -R Sources/PorpoiseCore "$work/Sources/"
cp Tests/PorpoiseCoreTests/FilenameScaleTests.swift "$work/Tests/PorpoiseCoreTests/"
cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "FilenameScale",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "PorpoiseCore"),
        .testTarget(name: "PorpoiseCoreTests", dependencies: ["PorpoiseCore"]),
    ],
    swiftLanguageModes: [.v5]
)
SWIFT
cd "$work"
swift test -c release --no-parallel --filter FilenameScaleTests 2>&1 | tee results.log
grep -Eq 'Test compareFlatScan\(\) passed' results.log
