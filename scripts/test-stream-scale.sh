#!/bin/bash
# Keep long-line and 2 GiB literal and regex tests in an isolated optimized process.
# Other tests allocating memory would invalidate the process footprint measurement.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/porpoise-stream.XXXXXXXX")
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$work"' EXIT
mkdir -p "$work/Sources" "$work/Tests/PorpoiseServicesTests"
cp -R Sources/{PorpoiseCore,PorpoiseFileSystem,PorpoiseHelperKit,PorpoiseServices,CLibArchive} "$work/Sources/"
cp -R Tests/PorpoiseTestSupport "$work/Sources/"
cp Tests/PorpoiseServicesTests/StreamedTextTests.swift "$work/Tests/PorpoiseServicesTests/"
cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "StreamScale",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "PorpoiseCore"),
        .systemLibrary(name: "CLibArchive"),
        .target(name: "PorpoiseHelperKit"),
        .target(name: "PorpoiseFileSystem", dependencies: ["PorpoiseCore", "PorpoiseHelperKit"]),
        .target(name: "PorpoiseServices", dependencies: ["PorpoiseCore", "PorpoiseFileSystem", "PorpoiseHelperKit", "CLibArchive"]),
        .target(name: "PorpoiseTestSupport"),
        .testTarget(name: "PorpoiseServicesTests", dependencies: ["PorpoiseServices", "PorpoiseTestSupport"]),
    ],
    swiftLanguageModes: [.v5]
)
SWIFT
cd "$work"
swift test -c release --no-parallel --filter 'StreamedTextTests/(generatedLogPastSigned32BitOffset|unanchoredPatternsOnLongLines)' 2>&1 | tee results.log
grep -Fq 'Test generatedLogPastSigned32BitOffset(regex:) with 2 test cases passed' results.log
for variant in false true; do
    grep -Eq "regex → $variant to generatedLogPastSigned32BitOffset" results.log
done
grep -Fq 'Test unanchoredPatternsOnLongLines(length:) with 2 test cases passed' results.log
for length in 32768 1048576; do
    grep -Fq "length → $length to unanchoredPatternsOnLongLines" results.log
done
