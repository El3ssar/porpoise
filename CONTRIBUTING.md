# Contributing to Porpoise

Thanks for helping! Bug reports, ideas, themes and pull requests are all welcome.

## Reporting bugs

Use the **Bug report** issue form. Include your macOS version, the Porpoise version (*Porpoise › About*), what you did,
what you expected and what happened. Screenshots help a lot. For failed file jobs, include the relevant Activity
error or an excerpt from operation history. For a crash, attach the Porpoise `.ips` report from Console; for a hang,
use Activity Monitor › Porpoise › Sample Process. Review every attachment first: reports, history and samples can
contain private paths, filenames, server names or account information. Never include passwords, tokens or keys.

## Project layout

| Path | What |
|---|---|
| `Sources/PorpoiseCore` | Shared values and algorithms: items, sorting/grouping, view properties, operation contracts, parsers, in-memory index |
| `Sources/PorpoiseFileSystem` | Local IO: listing/metadata, path resolution, file jobs/Undo, traversal, FSEvents and verification |
| `Sources/PorpoiseHelperKit` | Helper protocol, security/request checks and strict existing-path resolution; no project dependencies |
| `Sources/PorpoiseServices` | Everything but drawing, no AppKit: settings, file operations, locations and places, remotes, previews, system |
| `Sources/Porpoise/App` | App delegate, `ServicesSetup` (what the services ask of the app), system integration, updates, test bridge |
| `Sources/Porpoise/Window` | Main window controller and its extensions (panels, tabs, menu actions), toolbar, tab bar |
| `Sources/Porpoise/Views` | The file view (`ItemListView` + extensions), app library, thumbnails, badges |
| `Sources/Porpoise/Panels` | Places, Folders, Information, Terminal |
| `Sources/Porpoise/Bars`, `Navigator`, `Menus` | Status, filter, search and message bars; breadcrumbs; main menu and menu helpers |
| `Sources/Porpoise/Dialogs`, `FileOperations` | Settings, onboarding, properties and other dialogs; drop menu, jobs panel, conflict dialog |
| `Sources/PorpoiseHelper` | The privileged helper daemon (its binary is committed in `Resources/Helper`) |
| `Vendor/SwiftTerm` | Vendored terminal emulator (MIT) |
| `scripts/` | `make-app.sh`, `make-dmg.sh`, `check-release.sh`, `build-ffmpeg.sh`, `fetch-search-tools.sh`, `setup-signing.sh`, test tools |
| `docs/` | `ARCHITECTURE.md` (layers and rules), `DOLPHIN_SPEC.md` (the KDE Dolphin behaviour Porpoise follows), design notes, plan |
| `docs/site` | The website, published to GitHub Pages on every push to `main` |
| `.github/workflows` | CI (build + tests on every PR), releases, website |

## Building and testing

You need macOS 15+ on Apple Silicon and Xcode 26 or newer. Command Line Tools alone can build and test package targets; release packaging and Shortcuts actions require full Xcode. Local app packaging with Command Line Tools skips Shortcuts metadata with a warning.

```bash
swift build                    # quick compile check
./scripts/fetch-search-tools.sh # checksum-verified fd and ripgrep for search/tests
./scripts/build-ffmpeg.sh       # bundled ffmpeg for video previews/tests
./scripts/test-with-watchdog.sh # full suite, with timeout and hang diagnostics
./scripts/make-app.sh    # full app: build/Porpoise.app (the first run also builds ffmpeg, a few minutes)
open build/Porpoise.app
```

### Tests

Run `scripts/fetch-search-tools.sh` and `scripts/build-ffmpeg.sh` before the full suite so search/video checks
have their bundled tools. CI does this explicitly. `scripts/test-with-watchdog.sh` builds the tests, runs the
resource-sensitive BusyPool/MemoryBudget tests separately, then the main pass. It prints test-process samples on
timeout and crash-report details after a failure. `swift test --filter <SuiteName>` remains useful for a focused
check; report that separately from a full watchdog run.

The Swift test targets are `PorpoiseCoreTests` (models and algorithms), `PorpoiseFileSystemTests` (local IO),
`PorpoiseHelperKitTests` (unprivileged helper/security checks), `PorpoiseServicesTests` (orchestration, locations,
remotes and previews), and `PorpoiseAppTests` (app integration). Filesystem tests use real throwaway files:

- **Scratch folders.** `PorpoiseTestSupport` gives each test a `Scratch` folder in `$TMPDIR` and, where a second
  volume matters (moves across volumes, a volume's own Trash), a `DiskImage`: a small APFS image attached without
  showing in Finder. Both are removed when the test ends. Nothing touches your home folder, your Trash, your
  keychain or `~/.ssh`.
- **Settings.** A suite that reads or writes settings carries `.isolatedSettings`: each test gets an empty store in
  memory, and those tests take turns.
- **Real tools.** SSH tests start a private `sshd` on 127.0.0.1 with its own keys; video tests make short clips with
  the bundled `build/ffmpeg/ffmpeg` (falling back to `PATH`) and are skipped without one; search tests run the real
  fd and ripgrep from `build/search-tools` (`scripts/fetch-search-tools.sh`) and are skipped without them; FTP and adb are replaced by small scripts that record what
  they're given.
- **Timeouts.** Use readiness events and bounded waits in new tests. The watchdog stops stalled test execution
  and prints process samples; compilation happens before its deadline.

A run leaves nothing behind. If you add a test, check: `ls -d $TMPDIR/porpoise-test-*` and `hdiutil info` show
nothing new afterwards.

Coverage of the logic layers (CI fails below its minimum):

```bash
./scripts/test-with-watchdog.sh --enable-code-coverage
python3 scripts/coverage.py --min 92
```

### CI and release validation

The **build-and-test** check reports which checks ran. Routine PRs target five minutes including queue
time. Cold builds, runner availability and broader changes can take longer. CI never treats a timeout as a pass.

| Change | Required checks |
| --- | --- |
| Documentation or website only, on reviewed paths | Workflow tests, local links, site assets and release headings |
| Reviewed Swift files, including Android transfers and selected UI components | The checks above, formatting, tool and helper checks, relevant Swift suites and the optimized filename benchmark |
| Changes to build inputs, CI, dependencies or unmapped libraries, and ambiguous diffs | Full validation, including UI acceptance, shipping build, performance comparisons and the optimized 2 GiB stream tests |

CI examines the actual PR merge against its first parent. See `scripts/pr-test-scope.py` for the reviewed
mappings. Other app edits run the entire app test target. Adding or removing paths from a mapping requires
reviewing downstream consumers and the test inventory. Renames, deletions and package graph drift trigger
full checks. Portable checks run in parallel with macOS jobs. The dependency review workflow runs separately.

Selected builds reuse the instrumented compiler cache from successful full tests. On disposable
runners, `scripts/test-pr-selected.sh` temporarily excludes unrelated test targets when the manifest
and selector match the reviewed graph. For Core and Services it keeps the mapped suites, shared
fixtures and potential extensions. App tests stay together. For non-UI selections the required
tooling job builds the app alongside the tests. CI restores the manifest and never saves a partial build.

Both optimized scale harnesses use separate compiler caches and always run their tests again.
Retry a failed benchmark on the same inputs only after investigating the failure. Local isolated
coverage runs include stream checks inline.

Main and ordinary manual runs require full validation or matching full evidence. Full runs execute the
entire suite, including a serial pass for process-wide and timing-sensitive tests, and enforce 92% combined
logic-layer coverage. A documentation check, filtered PR or timing replay cannot certify a release.

To measure a routine PR on GitHub, supply the full SHA of a two-parent merge already in the branch's
history. The app and dependency inputs must still match that merge. Tests must match too, except for
the separately run filename benchmark. The workflow applies the historical change selection to the
current checkout and requires a filtered result. Measure from workflow creation through completion,
including queue time. For a packaging probe, use a branch with a warm shipping cache. It uses
production compile flags and ad hoc signing without release credentials.

```sh
gh workflow run ci.yml --ref <branch> -f routine_replay=<merge-sha>
gh workflow run ci.yml --ref <branch> -f release_benchmark=true
```

Dependency review requires Settings → Advanced Security → Dependency Graph to be enabled on the repository.
Without it, GitHub's comparison API returns 403 even with the correct read permission. Dependency changes must
pass the real graph review; source-only changes report that no graph-covered dependency changed. An unavailable
scan is not a clean advisory result.

Main pushes changing only `CHANGELOG.md`, `CONTRIBUTING.md`, or `docs/**` skip CI; the website has its own workflow.
Before release, `scripts/ci-proof.py` searches a bounded history of successful main pushes and maintainer-merged PRs.
It binds paths, modes and object IDs for every build, test and security input, ignoring only that documentation
allowlist. PR proof additionally binds the immutable tested merge checkout, its actual base, the merged GitHub PR,
and successful product gates. Squash and rebase merges can reuse the same tested contents even though their commit
identities differ. Changes to `.github/` or `scripts/` cannot certify their own evidence machinery: their first
landing still needs fresh main validation. Newer relevant failed or incomplete evidence prevents older greens
from certifying the same inputs. Missing or ambiguous metadata and API errors cause CI to run full validation.
History is limited to the latest 100 runs; reruns are ordered by their latest recorded activity, with unresolved
results winning ambiguous ties. Publishing requires trusted full CI proof before signing credentials are imported;
if missing, complete full main CI on the same inputs and rerun Release. The packaging-only dry run retains its
local test/coverage fallback, and cannot certify UI or performance. Release signing, disk-image scans and Sparkle
signature verification always run when publishing.

Performance checks separately fingerprint app and benchmark inputs. An unchanged reviewed package graph permits
ordinary test-source and documentation changes to reuse a trusted, actually measured main result. Fixtures,
resources, build scripts, benchmark controls and unknown paths still require measurements. The scope artifact
records the decision and measured origin; an evidence-only job is explicitly identified and cannot create a new
measurement receipt. Unresolved regressions stay blocked. A noisy comparison retries against its original base,
so comparing an app with its identical parent cannot erase a regression. Missing or ambiguous failed evidence
blocks reuse. Manual performance dispatch always requests fresh measurements.

Cold-launch-only recalibration skips unrelated listing and search workloads after the same readiness check.
The seven-pair calibration and comparison cohorts, idle check, performance budgets and noise caps are unchanged.

For local feedback before pushing, run the relevant focused Swift tests and the portable checks you changed:

```sh
scripts/test-with-watchdog.sh --filter 'InformationThumbnailTests|AppearanceLayoutTests/foldersPanelListsLocalFoldersOffTheMainThread'
python3 scripts/test-ci-proof.py
python3 scripts/test-test-completion.py
python3 scripts/test-workflow-pins.py
python3 scripts/test-performance-budgets.py
python3 scripts/test-performance-inputs.py
python3 scripts/test-pr-test-scope.py
python3 scripts/test-ci-profiles.py
python3 scripts/test-pr-selected.py
python3 scripts/test-scale-package.py
python3 scripts/test-check-pr-docs.py
python3 scripts/check-pr-docs.py
```

The Python suites use synthetic fixtures and do not launch Porpoise. A filtered Swift run proves only its selected
cases; it is not a full-suite or coverage receipt. Keep full covered runs separate so a later filtered run cannot
overwrite their profiles. Use `scripts/ci-like.sh` for an explicit loaded reproduction when necessary, rather than
waiting for a timing-dependent failure on the hosted runner.

Test and shipping SwiftPM caches are separate and keyed by OS, architecture, toolchain/OS version, manifest and
lockfile, then commit, with compatible earlier commits as fallbacks. Each cache records actual tracked-file hashes,
modes and timestamps. A restore replays a timestamp only for identical content and mode; changed inputs get fresh
timestamps. Missing or malformed manifests discard that compiler cache. The v3 namespace requires one fresh build
instead of trusting legacy caches. Git author times are never used to certify compiler inputs, including merge
resolutions. The release reuses the shipping cache with
exactly the same compiler flags as CI. SwiftPM still validates its build graph; release signing, path stripping,
DMG scans and Sparkle verification always run. CI and releases share the ffmpeg cache keyed by source SHA-256
and build-script hash. Every restored binary is checked against its recorded SHA-256; a missing or mismatched
digest rebuilds from checksum-verified source. `scripts/build-ffmpeg.sh --force` remains available for a fresh build.

Vendored SwiftTerm does not embed the outer Porpoise repository's changing Git metadata. Its generated source
therefore stays stable across unrelated commits, preserving downstream compiler reuse. The standalone-package
metadata reader and explicit overrides still work; `scripts/test-swiftterm-build-info.py` checks both cases.
The private benchmark compiler cache separately keys compile inputs and measurement-runner code. Trial-only
runner edits can restore compiler state with the same toolchain, package, build script and workload harness.
Both apps are still built and staged afresh, source mtimes are restored only for identical content, and no old
measurement or staged app is reused. Bump the cache namespace if preparation or instrumentation contracts change.

Measured warm compiler reuse on 2026-11-02:

| Observed product build | Time |
| --- | ---: |
| [Before: cache restored, but changing SwiftTerm metadata rebuilt the app](https://github.com/El3ssar/porpoise/actions/runs/41496252362/job/125452149814) | 238.70 s |
| [After: content checked and vendored metadata stable](https://github.com/El3ssar/porpoise/actions/runs/41503685932/job/125478026171) | 15.26 s |

The latter run's covered test prebuild took 15.18 s; all 2,439 executed tests passed with 94.3% logic coverage.
The full suite and strict performance jobs still take minutes. These individual compiler observations do not
measure warm fast-PR latency or guarantee overall CI time. One existing `RemoteProvider` sendability warning
remains for a provider-contract audit; the Node 20 action runtime warnings are resolved.

Measured on 2026-10-18 with identical application/test sources on `ci/ciperf`:

| Run | CI critical path, including the aggregate gate |
| --- | ---: |
| [Prior serial CI](https://github.com/El3ssar/porpoise/actions/runs/39166419453) | 12:02 |
| [First parallel run, empty new SwiftPM caches](https://github.com/El3ssar/porpoise/actions/runs/39170433264) | 9:57 |
| [Warm parallel run](https://github.com/El3ssar/porpoise/actions/runs/39171598510) | 4:30 |

The warm run reduced this measured wall time by 63%; all 1,489 main and 9 isolated tests passed and combined
coverage stayed at 93.7% of 36,527 lines. These are individual runner observations, including cache upload and
the final gate, rather than a statistical latency guarantee. The [nonpublishing packaging probe](https://github.com/El3ssar/porpoise/actions/runs/39171385028)
passed in 1:46 including DMG scanning: the cached shipping build took 10.26 seconds (previous release: 342.60),
and ffmpeg verification took under a second (previous source build: 4:00). These October timings predate the expanded
suite. On November 2, [main's failing baseline](https://github.com/El3ssar/porpoise/actions/runs/41483385421) took
19:57, including 17:17 for the test job and 14:02 for performance; failed waits and queue time are included.
The cold-only retry fix removes 227.65 seconds of unrelated measured workloads from one retained historical trace;
that is avoided work, not a measured hosted after-time. Ad hoc packaging excludes production
identity import, Sparkle signing and publication, so it is separate evidence from an actual published release.

Without a signing identity, `make-app.sh` signs the app ad hoc. That's fine for development, but macOS forgets
privacy grants (Full Disk Access) on every rebuild. Run `./scripts/setup-signing.sh` once to get a stable local
identity. It's git-ignored and only used on your Mac.

### Checking the running app without touching your own setup

Launch a test instance with its own settings domain and test-bridge channel:

```bash
PORPOISE_DEFAULTS_SUITE=app.porpoise.mytest PORPOISE_BRIDGE=mytest \
  build/Porpoise.app/Contents/MacOS/Porpoise /tmp -ApplePersistenceIgnoreState YES &
swiftc -O scripts/dbg.swift -o build/dbg
PORPOISE_BRIDGE=mytest build/dbg "state /tmp/state.json"     # see Sources/Porpoise/App/DebugBridge.swift
PORPOISE_BRIDGE=mytest build/dbg "wsnapshot /tmp/shot.png"
```

The bridge only exists in instances started with `PORPOISE_DEFAULTS_SUITE`; it can dump menus and state, send keys,
run menu items, change settings and take snapshots, all inside the test instance. Delete the suite afterwards
(`defaults delete app.porpoise.mytest`). The bridge and every `PORPOISE_*` test switch (`TestEnvironment`) are compiled
only into debug builds and `make-app.sh`'s local builds: a release (`PORPOISE_RELEASE=1 ./scripts/make-app.sh`) has
none of them, and `scripts/check-release.sh <dmg>` checks that.

Tests and isolated launches (`PORPOISE_DEFAULTS_SUITE` or `PORPOISE_BRIDGE`) keep FTP passwords and Drive refresh tokens
in process memory. These credentials disappear on exit; reconnect the fake Drive account after relaunch. The central
credential policy rejects direct system Keychain access in isolated processes. Normal launches use the system Keychain.

Test instances leave the index off by default. To exercise indexed search, also set
`PORPOISE_TEST_INDEX_DIRECTORY` to a throwaway snapshot directory and put the JSON-encoded
`IndexConfiguration` data in the test suite's `searchIndex.configuration` key before launch. Both the index
configuration and its files then stay isolated from the user's index.

## Sending changes

1. Fork, then create a branch from `main`.
2. Make your change, add focused tests for changed behavior, and run the watchdog for full-suite validation.
   Run strict format lint and `swift build -c release --product Porpoise`. Try visible changes in an isolated app
   instance (see “Checking the running app” above), in light and dark; distinguish structural test results from visual or attended input checks.
3. Open a pull request. CI builds and tests it on macOS. Keep pull requests focused: one fix or feature each.

## Code style

Swift 6 toolchain in Swift 5 language mode, AppKit. The layout is `swift format`'s, configured in `.swift-format`;
CI checks it with `swift format lint --strict -r Sources Tests`, and `swift format -i -r Sources Tests` applies it.
Keep functions small, comment the *why*, and match
the surrounding code. Logic belongs in `PorpoiseCore`, `PorpoiseFileSystem`, `PorpoiseHelperKit` or `PorpoiseServices`, where it's tested; the app target
draws and wires things up (see `docs/ARCHITECTURE.md`). Behaviour should follow KDE Dolphin unless the Mac way is clearly better.

## Releasing (maintainers)

Releases are built, signed and published by GitHub Actions (`.github/workflows/release.yml`). Each one uploads
`Porpoise.pkg` (the website download), `Porpoise.pkg.sha256`, the standalone migration images
`Porpoise-X.Y.Z.dmg` and `Porpoise.dmg`, `SHA256SUMS.txt` and both Sparkle feeds.
Matching app crash symbols are retained separately as an Actions artifact; see
[`docs/CRASH-SYMBOLS.md`](docs/CRASH-SYMBOLS.md) for retention, verification, the current
legacy-helper symbol gap and a non-publishing release workflow rehearsal.

Use **one** release method per version. Every method requires successful full CI evidence for the source being published.

- **Run the workflow.** After the merge passes CI, open Actions › Release › Run workflow. Select `main`,
  enter the version (for example, `0.21.0`) and leave the dry run option off. The workflow creates the tag
  for a new version. Use this method for merged contributions from forks and Dependabot.
- **Label a pull request from this repository.** Before merging into `main`, add exactly one of
  `release:patch`, `release:minor` or `release:major`. Release on merge checks the merge commit, waits for
  full main CI when needed and increments the latest stable tag. For example, `release:minor` takes
  `v0.20.1` to `v0.21.0`. Unlabelled merges, closed unmerged requests, forks and Dependabot skip publishing.
- **Push a tag.** At the verified main commit, run `git tag v0.21.0 && git push origin v0.21.0`, substituting
  the intended version. If a tag already exists, the release workflow builds that tag’s commit.

After publication, run Actions › Published release compatibility with the new tag (including the `v`).
Check both Sparkle feeds against the released downloads. Package installations use `packages.xml` and
standalone installations use `appcast.xml`.

Versions follow [semantic versioning](https://semver.org): patch for fixes, minor for new features, major for
big or breaking changes. Write the changes in `CHANGELOG.md` under a heading that is exactly the version
(`## 0.2.0`) before releasing: that section becomes the release notes and the text in the in-app update window.
Without one, the notes fall back to GitHub's list of merged pull requests (grouped by the `enhancement` and `bug`
labels; `skip-changelog` leaves one out).

### The privileged helper

Porpoise installs its helper once, with the administrator's approval, as `/Library/PrivilegedHelperTools/Porpoise Helper.app`
with the launchd job `/Library/LaunchDaemons/app.porpoise.helper.plist` (outside the app, so updates don't touch it). The
user then switches on "Porpoise Helper" under Full Disk Access, next to Porpoise (setup walks through both).
`Resources/Helper/Porpoise Helper.app` is committed and shipped unchanged in every release: as long as it's the same,
installed copies stay current. Only when its inputs change (`Sources/PorpoiseHelper` and the PorpoiseHelperKit files listed in
`scripts/build-helper.sh`), run `./scripts/build-helper.sh` and commit `Resources/Helper`; users then approve the update
once, the next time it's needed. CI fails while `Resources/Helper/inputs.sha256` doesn't match the inputs, or when the
binary contains a home folder path (`scripts/build-helper.sh --check`). Each release publishes the signed helper's code
hash as `helper-cdhash.txt`.

To remove the helper by hand: `sudo launchctl bootout system/app.porpoise.helper; sudo rm -r /Library/LaunchDaemons/app.porpoise.helper.plist "/Library/PrivilegedHelperTools/Porpoise Helper.app"`.

### Signing and updates

Two keys, both kept in `.signing/` (git-ignored) and in repository secrets:

- **The code-signing identity.** Every release must be signed with it. macOS ties Full Disk Access to it, so a
  different identity makes every user grant access again. It's created once by `scripts/setup-signing.sh`.
- **The update key** (Ed25519, `.signing/sparkle-ed25519.key`). Porpoise updates itself with
  [Sparkle](https://sparkle-project.org). Each release's disk image is signed with this key, and the app only
  installs updates whose signature matches the public key built into it (`SUPublicEDKey` in `make-app.sh`). It was
  made with `swift scripts/sparkle-sign.swift generate`.

| Secret | Value |
|---|---|
| `SIGNING_P12_BASE64` | `base64 -i .signing/porpoise-identity.p12` |
| `SIGNING_P12_PASSWORD` | the contents of `.signing/p12-password` |
| `SPARKLE_ED_PRIVATE_KEY` | the contents of `.signing/sparkle-ed25519.key` |

Keep a backup of `.signing/` somewhere safe. It holds the only copies of both private keys: without them, existing
installs can't be updated.

Build the package first with the app on `packages.xml`. Sign the package with the Sparkle key,
then embed it and its signature in a separately re-signed standalone app on `appcast.xml`.
Standalone users receive that app via the DMG and finish setup in macOS Installer. Package
installs receive the full package on subsequent updates. Keep both feeds in every release.

### Website

`docs/site` is a static page. Preview it with `python3 -m http.server -d docs/site`. Pushing changes to `main`
deploys it to <https://el3ssar.github.io/porpoise/>.
