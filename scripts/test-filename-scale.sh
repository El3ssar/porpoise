#!/bin/bash
# Compare the two name scanners in isolation with the shipping optimizer.
# Only copy the core module and the identical scale test, without app dependencies.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/scale-package.sh
scale_prepare filename
mkdir -p "$work/Sources" "$work/Tests/PorpoiseCoreTests"
cp -pR Sources/PorpoiseCore "$work/Sources/"
cp -p Tests/PorpoiseCoreTests/FilenameScaleTests.swift "$work/Tests/PorpoiseCoreTests/"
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
scale_run filename FilenameScaleTests
grep -Eq 'Test compareFlatScan\(\) passed' results.log
scale_save
