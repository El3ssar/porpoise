# Local Mac search baseline

**The loaded index won on callback latency. FolderSearch lost to both command-line controls.**
The clearest user-visible gain was for a repeated + Contents search with Return.
The first matching rows appeared at 9.297 ms with the index and 217.034 ms with
FolderSearch. The final rendered state includes waiting for the list's
layout animation (a 0.3 s glide). Warm indexed Return trials showed a
floor of about 470 ms for the settled list, even though the engine took
about 2 ms. Above that indexed baseline, FolderSearch took an extra
242 ms for + Contents (713.336 vs 470.886 ms) and 19 ms for names
(493.666 vs 474.567 ms).
These are medians on one generated tree and one arm64 Mac running macOS 27.2.1
(build 26B131, also the system mdfind version). Hardware model and memory
capacity were not recorded in the streams.

Measured at commit `54a1ac2ea3c4b9c4223e288dc50db3dbd5b31953`, Sources tree
`2c3b25faae381a52f1d762373ba1ef542a179437`. PATH versions were **fd 10.5.2**,
**ripgrep 16.0.0 (rev 669cb4c755)** and **dfdu 0.6.1**. FolderSearch used that
same fd. Release bundle pins fd 10.5.0 and rg 15.2.0 were not timed.

## Search results

Both Porpoise backends and the corresponding unindexed controls returned
all three expected paths every time for each query. The name query `needle`
included a hidden file, a mixed-case Unicode name and a nested match.
`quartz` matched one basename and two file bodies, one hidden.
Spotlight returned **0 of 3 for each** with `mdfind -0 -onlyin` and
case-insensitive substring predicates on kMDItemFSName, adding an OR on
kMDItemTextContent for quartz. Temporary or hidden files and content may
have been unindexed or pending. No retries, indexing changes or timing rank.

Return, median milliseconds from FolderSearch dispatch to last callback
versus CLI launch to exit, with direction from Porpoise's perspective

- needle cold 24.389 vs 13.217 ms slower
- needle warm 20.483 vs 12.890 ms slower
- quartz cold 249.806 vs 89.274 ms slower
- quartz warm 245.606 vs 89.614 ms slower

The following pairs are p50 / p95 in monotonic milliseconds. CLI first
means first NUL-delimited path. Completion includes startup, pipe transfer
and all child exits, excluding subsequent validation and sorting.

| Control | Cold first | Cold complete | Warm first | Warm complete |
|---|---:|---:|---:|---:|
| fd | 12.900 / 14.492 | 13.217 / 14.836 | 12.533 / 13.960 | 12.890 / 14.324 |
| concurrent fd + rg union | 14.074 / 18.204 | 89.274 / 94.644 | 15.305 / 18.012 | 89.614 / 92.555 |

### Return

Both Porpoise tables report p50 / p95 in milliseconds. Engine completion
runs from dispatch (runner configuration exit) to the last callback.
First draw marks the first matching name drawn. Settled list requires all
sorted names to be drawn after the layout transition ends. The test did
not time sorted rows separately while the animation was running.

For Return, both draw times start at submission. The cold FolderSearch
quartz engine alone took 1.099 seconds at p95.

| Backend and query | Session | Engine complete | First draw | Settled list |
|---|---|---:|---:|---:|
| Indexed needle | cold | 8.110 / 13.863 | 170.921 / 197.329 | 500.601 / 520.375 |
| Indexed needle | warm | 1.732 / 4.023 | 10.104 / 13.569 | 474.567 / 482.792 |
| Folder needle | cold | 24.389 / 103.075 | 184.437 / 326.103 | 511.457 / 627.522 |
| Folder needle | warm | 20.483 / 72.511 | 27.995 / 81.248 | 493.666 / 539.789 |
| Indexed quartz | cold | 9.362 / 17.166 | 156.433 / 191.434 | 504.902 / 543.585 |
| Indexed quartz | warm | 1.846 / 5.166 | 9.297 / 15.661 | 470.886 / 480.803 |
| Folder quartz | cold | 249.806 / 1099.183 | 301.900 / 709.760 | 722.971 / 1568.110 |
| Folder quartz | warm | 245.606 / 881.681 | 217.034 / 575.757 | 713.336 / 1351.135 |

### Typing

Dispatch and both draw times start at the final keystroke and include
SearchBar debounce. For warm indexed quartz, the median wait for dispatch
was 303.932 ms, compared with 2.140 ms of engine time. Return dispatch
medians were under 0.2 ms across the warm cases.

| Backend and query | Session | Dispatch | Engine complete | First draw | Settled list |
|---|---|---:|---:|---:|---:|
| Indexed needle | cold | 16.062 / 20.463 | 0.859 / 4.252 | 175.397 / 208.230 | 504.616 / 528.476 |
| Indexed needle | warm | 18.168 / 19.024 | 1.209 / 1.967 | 26.957 / 28.823 | 490.809 / 498.669 |
| Folder needle | cold | 304.656 / 305.326 | 28.732 / 38.598 | 488.910 / 523.731 | 819.638 / 847.874 |
| Folder needle | warm | 304.712 / 305.459 | 26.993 / 107.064 | 338.661 / 422.489 | 806.353 / 885.373 |
| Indexed quartz | cold | 302.581 / 304.571 | 0.902 / 6.800 | 453.615 / 469.873 | 791.578 / 810.501 |
| Indexed quartz | warm | 303.932 / 305.275 | 2.140 / 3.591 | 313.559 / 318.175 | 777.858 / 784.355 |
| Folder quartz | cold | 303.451 / 306.547 | 283.953 / 855.526 | 625.823 / 1168.778 | 1056.025 / 1633.647 |
| Folder quartz | warm | 304.521 / 306.272 | 240.616 / 631.288 | 513.261 / 563.326 | 1016.280 / 1403.730 |

### AppKit measurement and limitations

The test drives SearchBar, ViewContainer and SearchRunner locally in AppKit.
It checks backend selection, observes callbacks through synchronous progress
writes after sort dispatch and samples matching drawn names on display ticks
through final sorted state. This render proxy excludes physical scanout.
Main-thread observation, layout and paired bitmap draws can delay measurements.
CLI tools do no such UI work. In all 40 replacement trials the delayed
noise result drained after cancellation without displacing needle or its
status. Replacement timings include shell startup and the forced drain.
A separate SearchIndex probe returned 5,000 of 5,001 hits, **truncated**.
It establishes neither UI nor FolderSearch behavior at the cap.

## Traversal and costs

Both manifests matched all 10,110 root-relative NFC paths and entry types,
including both hard-link names, the symlink without descendants and 10,000
distractor files across 100 directories. No size comparison was made.

| Stage | Cold p50 / p95 ms | Warm p50 / p95 ms |
|---|---:|---:|
| IndexCrawler full listing, single publication | 8.260 / 9.540 | 5.907 / 7.028 |
| Subsequent NameIndex construction | 1.420 / 1.657 | 0.677 / 0.889 |
| dfdu first decoded non-root entry | 11.483 / 13.158 | 11.379 / 21.624 |
| dfdu scan through exit | 31.856 / 32.924 | 32.677 / 45.839 |
| Separate scratch addition to confirmed hit | 354.844 / 456.175 | 342.836 / 364.940 |

Cold median throughput was about 1.22 million entries/s for the listing
and 317,000 entries/s for the complete dfdu command. The latter includes
launch, size accounting and NDJSON formatting. These boundaries prevent
attributing the gap to traversal algorithms. The command was
`dfdu scan --no-history --no-rules --format ndjson --one-file-system`
on the fixture.

**dfdu refresh.** The interactive browser in dfdu 0.6.1 can open a cached
scan and refresh it in the background. The `scan` subcommand exposes no
cached refresh option. We measured only fresh scans, so there is no dfdu
refresh timing to compare with Porpoise.
Porpoise refresh used two successive writes per scratch index with FSEvents
and query polling, separate from the large tree.

- The content index took 473.672 ms to build through persistence once and
  occupied 595,515 encoded bytes. Across 80 snapshot loads including watcher
  setup and readiness polling, p50 / p95 was 6.052 / 13.796 ms. Indexed query
  times exclude both costs. A one-off query starting without an index would
  pay more for this build alone than either CLI search.
- Darwin getrusage peak RSS was 293,240,832 bytes across the Swift test.
  proc_pid_rusage v6 physical footprint went from 24,085,368 to 29,049,768
  bytes across build. Before/after readings include other process activity.
  The ri_energy_nj delta was 569.430 J from traversal through UI trials,
  excluding child processes. This aggregate cannot price an individual query.
- CLI wait4 cold median peak RSS was 9,404,416 bytes for fd, 9,306,112 for
  fd + rg and 12,320,768 for dfdu. Median user / system CPU ms were
  8.154 / 28.007, 29.570 / 657.447 and 12.955 / 16.158 respectively.
  The union sums CPU and takes the larger individual RSS peak. Python and
  Spotlight services are excluded. wait4 supplies neither energy nor physical
  I/O bytes. Memory scopes differ, so these numbers cannot rank total cost.

## Protocol and reproduction

Each group has 20 pairs with alternating query order. Cold uses a new pane
and, where applicable, a freshly loaded fixture snapshot. Warm repeats in
that session. CLI repeats start fresh processes. OS caches persist throughout.
The fixture is single-volume and links are never followed. Controls use
`--hidden --no-ignore --one-file-system --ignore-case --fixed-strings`,
with fd `--absolute-path --print0` and rg `--no-config --files-with-matches --null`.
FolderSearch uses fd `--hidden --no-ignore --absolute-path --print0` for
discovery and performs its own filtering and bounded content reads.
It can cross volumes. Accent folding, packages, browsable folders, binary
detection and Porpoise's 5 MB read limit can change parity on other trees.
This sample does not establish scaling, cold-storage performance or a
general winner.

The archived run used a temporary fixture and traced the reference tools.
It ran SearchBaselineTests with private defaults, bridge and index, excluding
compilation. To compare existing producer outputs with Python 3.9+
without starting searches, set RAW to their directory and run

```sh
python3 Benchmarks/Search/compare.py "$RAW/references.json" "$RAW/porpoise.json" "$RAW/summary.json"
```

Keep that summary local because it preserves Spotlight path evidence.
Use `--baseline` with output `Benchmarks/Search/baseline.json` for the
path-free version. Samples are in trial order. Stats use nearest ranks
10 and 19 per group, with engine offsets subtracted per observation before
ranking. Auxiliary stats cover resources, construction and replacement drain.
The saved series describe this run only. Tail estimates depend heavily on
individual trials and subsequent runs can vary with load.
