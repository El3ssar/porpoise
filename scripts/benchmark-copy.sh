#!/bin/bash
# Benchmark FileJob, independent of the app, UI, account state and network dependencies.
# For a source comparison use the same flags and the same Mac, first with --revision HEAD,
# then without it to measure the working tree. Finder is opt-in and may ask for Automation.
set -euo pipefail
cd "$(dirname "$0")/.."
usage() {
    cat <<'HELP'
usage: scripts/benchmark-copy.sh [--revision COMMIT] [--rounds N]
       [--suite standard|large|small|all] [--finder] [--cp] [--fcp] [--clone-only] [--sync] [--pipeline]
  standard (default) includes the original 1k, mixed and 128 MiB workloads.
  small tests 10,000 files as a folder and a selection.
  large tests 2 GiB and 4 x 512 MiB. Allow 6 GiB free. Each round writes at least 8 GiB without clones.
  --clone-only skips the forced byte-copy runs.
  --sync also measure through file fsync (always enabled for large).
  --pipeline adds single-worker read-ahead and serial controls (8 GiB more per round).
  --cp and --fcp add /bin/cp -cRp and installed fcp. CLI startup is timed.
  External tools and Finder participate only in the clone-allowed runs.
HELP
}
rounds=6
revision=
suite=standard
options=()
buildOptions=()
while (($#)); do
    case "$1" in
        --revision) revision=$(git rev-parse --verify --end-of-options "${2:?missing revision}^{commit}"); shift 2 ;;
        --rounds) rounds=${2:?missing round count}; shift 2 ;;
        --suite) suite=${2:?missing suite}; shift 2 ;;
        --finder|--cp|--sync|--clone-only) options+=("$1"); shift ;;
        --pipeline) options+=("$1"); buildOptions+=(-Xswiftc -DCOPY_PIPELINE_BENCHMARK); shift ;;
        --fcp)
            fcp=$(type -P fcp || true)
            [[ "$fcp" == /* && -x "$fcp" ]] || { echo "Install fcp on PATH to use --fcp." >&2; exit 2; }
            export PORPOISE_BENCHMARK_FCP="$fcp"
            options+=("$1"); shift ;;
        --help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
[[ "$rounds" =~ ^([1-9]|1[0-9]|20)$ ]] || { usage >&2; exit 2; }
case "$suite" in standard|large|small|all) ;; *) usage >&2; exit 2 ;; esac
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
echo "source=${revision:-working-tree} rounds=$rounds suite=$suite macOS=$(sw_vers -productVersion) arch=$(uname -m)"
swift build -c release -j 5 --product CopyBenchmark ${buildOptions[@]+"${buildOptions[@]}"}
.build/release/CopyBenchmark "$rounds" "$suite" ${options[@]+"${options[@]}"}
