# Sourced by the two isolated release-optimization scale tests from the checkout root.
# Keep the package, results log and process fresh. Only SwiftPM compiler state may
# survive across GitHub jobs; the two harnesses never share an output directory.
scale_prepare() {
    case "$1" in filename|stream) ;; *) return 1 ;; esac
    scale_root="$PWD"
    if [[ "${PORPOISE_SCALE_CACHE:-}" = 1 ]]; then
        # Timestamp restoration is for a disposable runner checkout only.
        [[ "${GITHUB_ACTIONS:-}" = true && "${GITHUB_WORKSPACE:-}" = "$scale_root" ]] || {
            echo "Scale caches require an isolated GitHub Actions checkout" >&2
            return 1
        }
        scale_cache=".build-$1-scale"
        work="$scale_root/.scale-package-$1"
        mkdir "$work" || return 1
    else
        scale_cache=''
        work=$(mktemp -d "${TMPDIR:-/tmp}/porpoise-$1.XXXXXXXX")
    fi
    trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$work"' EXIT
    if [[ -n "$scale_cache" ]]; then
        python3 scripts/cache-source-times.py restore --build-dir "$scale_cache"
    fi
}

scale_run() {
    if [[ -n "$scale_cache" ]]; then
        # The manifest is a literal in the harness, which is also in the cache key.
        touch -r "scripts/test-$1-scale.sh" "$work/Package.swift"
        cd "$work"
        swift test --scratch-path "$scale_root/$scale_cache" -c release --no-parallel --filter "$2" 2>&1 | tee results.log
    else
        cd "$work"
        swift test -c release --no-parallel --filter "$2" 2>&1 | tee results.log
    fi
}

scale_save() {
    if [[ -n "$scale_cache" ]]; then
        cd "$scale_root"
        python3 scripts/cache-source-times.py save --build-dir "$scale_cache"
    fi
}
