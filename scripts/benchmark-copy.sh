#!/bin/bash
# Benchmark FileJob, independent of the app, UI, account state and network dependencies.
# For a source comparison use the same flags and the same Mac, first with --revision HEAD,
# then without it to measure the working tree. Finder is opt-in and may ask for Automation.
set -euo pipefail
cd "$(dirname "$0")/.."
usage() { echo "usage: scripts/benchmark-copy.sh [--revision COMMIT] [--rounds N] [--finder]"; }
rounds=6
revision=
finder=0
while (($#)); do
    case "$1" in
        --revision) revision=$(git rev-parse --verify --end-of-options "${2:?missing revision}^{commit}"); shift 2 ;;
        --rounds) rounds=${2:?missing round count}; shift 2 ;;
        --finder) finder=1; shift ;;
        --help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
[[ "$rounds" =~ ^([1-9]|1[0-9]|20)$ ]] || { usage >&2; exit 2; }
work=$(mktemp -d /private/tmp/porpoise-copy.XXXXXXXX)
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$work"' EXIT
mkdir -p "$work/Sources" "$work/tmp"
modules=(Sources/PorpoiseCore Sources/PorpoiseHelperKit Sources/PorpoiseFileSystem)
if [[ -n "$revision" ]]; then
    git archive "$revision" -- "${modules[@]}" | tar -xf - -C "$work"
else
    cp -R "${modules[@]}" "$work/Sources/"
fi
cp -R Benchmarks/CopyBenchmark "$work/Sources/"
cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
import PackageDescription
let package = Package(name: "CopyCheck", platforms: [.macOS(.v15)], targets: [
    .target(name: "PorpoiseCore"),
    .target(name: "PorpoiseHelperKit"),
    .target(name: "PorpoiseFileSystem", dependencies: ["PorpoiseCore", "PorpoiseHelperKit"]),
    .executableTarget(name: "CopyBenchmark", dependencies: ["PorpoiseFileSystem"])
], swiftLanguageModes: [.v5])
SWIFT
cd "$work"
export TMPDIR="$work/tmp/"
echo "source=${revision:-working-tree} rounds=$rounds macOS=$(sw_vers -productVersion) arch=$(uname -m)"
swift build -c release -j 5 --product CopyBenchmark
.build/release/CopyBenchmark "$rounds" "$finder"
