#!/bin/bash
# CI-only: SwiftPM on Xcode 26 links all test targets into one bundle even
# with --filter. Keep recovery probes and all selected App test sources.
# Only omit the app executable if a separate required job builds it.
# Never save this partial cache.
set -euo pipefail
[[ $# == 1 && -n "$1" ]] || { echo 'Expected a non-empty PR filter' >&2; exit 2; }
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && ${RUNNER_OS:-} == macOS &&
   ${GITHUB_WORKSPACE:-} == "$PWD" &&
   ( ${GITHUB_EVENT_NAME:-} == pull_request ||
     ( ${GITHUB_EVENT_NAME:-} == workflow_dispatch && ${PORPOISE_ROUTINE_REPLAY:-} == 1 ) ) ]] ||
    { echo 'Filtered builds require a disposable macOS PR or replay checkout' >&2; exit 2; }

# Only the exact selector grammar can prove an entire target irrelevant.
# A different graph or filter gets a normal all-product build instead.
projection=$(python3 - "$1" <<'PY'
import json, os, re, runpy, subprocess, sys
from pathlib import Path

scope = runpy.run_path("scripts/pr-test-scope.py")
manifest = Path("Package.swift")
if not manifest.is_file() or manifest.is_symlink():
    sys.exit("Expected a regular Swift package manifest")
def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()

if git("hash-object", "--no-filters", "Package.swift") != git("rev-parse", "HEAD:Package.swift"):
    sys.exit("Refusing to replace a modified manifest")
if git("rev-parse", "HEAD:Package.swift") != scope["PACKAGE_BLOB"]:
    sys.exit(0)
arms = runpy.run_path("scripts/check-test-completion.py")["pr_filter_arms"](sys.argv[1])
targets = scope["TARGETS"]
selected = {arm.split("\\.", 1)[0] for arm in arms}
if not selected or not selected <= targets:
    sys.exit(0)
# Each test target must occur exactly once, in its declaration. Refuse to
# prune the graph if any target has gained a dependency on another test.
text = manifest.read_text()
if any(text.count('"' + target + '"') != 1 for target in targets):
    sys.exit(0)
if selected != targets:
    print('package.targets.removeAll { $0.type == .test && !' + json.dumps(sorted(selected)) + '.contains($0.name) }')
if 'PorpoiseAppTests' not in selected and os.environ.get('PORPOISE_SEPARATE_APP_BUILD') == '1':
    print('package.products.removeAll { $0.name == "Porpoise" }')
    print('package.targets.removeAll { $0.name == "Porpoise" }')

# Compile the union of reviewed suites, their fixture providers, and *all*
# files that could declare an extension, including through a typealias.
# New dependencies must compile. Each selected arm must still be discovered.
helpers = {
    'PorpoiseCoreTests': set(),
    'PorpoiseServicesTests': {'DriveMutationTests.swift', 'OneDriveParityTests.swift',
                              'MemoryBudgetTests.swift', 'DriveOfflineTests.swift', 'ConnectedOutageTests.swift'},
}
for target in sorted(selected & helpers.keys()):
    suites = {name for owner, name in scope['REVIEWED'] if owner == target}
    allowed = {target + r'\.' + name + '[./]' for name in suites}
    if any(arm.startswith(target + r'\.') and arm not in allowed for arm in arms):
        continue  # whole-target or unreviewed selector
    folder = Path('Tests', target)
    files = set(folder.rglob('*.swift'))
    if any(path.parent != folder or path.is_symlink() or not re.fullmatch(r'[A-Za-z0-9_+.-]+\.swift', path.name)
           for path in files):
        continue
    keep = {Path(scope['suite_file'](target, name)) for name in suites}
    keep.update(folder / name for name in helpers[target])
    if not keep <= files:
        continue
    exclude = sorted(path.name for path in files - keep if b'extension' not in path.read_bytes())
    print(f'package.targets.first {{ $0.name == "{target}" }}!.exclude += {json.dumps(exclude)}')
PY
)
if [[ -n "$projection" ]]; then
    work=$(mktemp -d .pr-tests.XXXXXXXX)
    restore() {
        if [[ -f "$work/original" ]]; then mv -f "$work/original" Package.swift || exit 1; fi
        rm -rf "$work"
    }
    trap restore EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    cp Package.swift "$work/selected"
    printf '\n%s\n' "$projection" >> "$work/selected"
    # Same-volume rename preserves the original mode and nanosecond mtime.
    mv Package.swift "$work/original"
    mv "$work/selected" Package.swift
    echo "Filtered test products: ${projection%%$'\n'*}"
fi
PORPOISE_REQUIRE_PR_SUITES=1 scripts/test-with-watchdog.sh --enable-code-coverage --filter "$1"
