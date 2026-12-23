"""Run from the repository root with FIXTURE TRIALS OUTPUT. Python 3.9+."""

import argparse
import json
import os
from pathlib import Path
import re
import selectors
import subprocess
import time
import unicodedata

SEARCH_TIMEOUT = 300
SPOTLIGHT_TIMEOUT = 30


def bundled_versions():
    script = Path("scripts/fetch-search-tools.sh").read_text(encoding="utf-8")
    pins = dict(re.findall(r"^(FD|RG)_VER=([0-9.]+)\s", script, re.MULTILINE))
    return {tool: pins[tool.upper()] for tool in ("fd", "rg")}


def commands(root):
    common = ["--hidden", "--no-ignore", "--one-file-system",
              "--ignore-case", "--fixed-strings"]
    fd = ["fd", *common, "--absolute-path", "--print0", "--"]
    rg = ["rg", "--no-config", *common, "--files-with-matches", "--null", "--"]
    md = ["mdfind", "-0", "-onlyin", root]
    return {
        "fd": [[*fd, "needle", root]],
        "fd+rg": [[*fd, "quartz", root], [*rg, "quartz", root]],
        "dfdu": [["dfdu", "scan", "--no-history", "--no-rules", "--format", "ndjson",
                  "--one-file-system", root]],
        "mdfind": {
            "needle": [[*md, 'kMDItemFSName == "*needle*"c']],
            "quartz": [[*md, '(kMDItemFSName == "*quartz*"c || kMDItemTextContent == "*quartz*"c)']],
        },
    }


def relative(root, path):
    # Lexical only. A symlink and its target are distinct entries.
    name = Path(path).relative_to(root)
    if ".." in name.parts or not name.parts:
        raise ValueError(f"Invalid result path {path!r}")
    return unicodedata.normalize("NFC", str(name))


def resources(usage):
    processes = {
        tool: dict(peakBytes=r.ru_maxrss or None, userMs=r.ru_utime * 1000,
                   systemMs=r.ru_stime * 1000)
        for tool, r in usage.items()
    }
    peaks = [p["peakBytes"] for p in processes.values()]
    return dict(processes=processes, peakBytes=max(peaks) if all(peaks) else None,
                userMs=sum(p["userMs"] for p in processes.values()),
                systemMs=sum(p["systemMs"] for p in processes.values()))


def measure(batch, timeout=SEARCH_TIMEOUT):
    """Drain concurrent commands without waiting for either one's first hit."""
    scan = batch[0][0] == "dfdu"
    children = []
    usage = {}
    buffers = []
    first = None
    cursor = 0
    with selectors.DefaultSelector() as selector:
        start = time.monotonic_ns()

        def remaining():
            left = timeout - (time.monotonic_ns() - start) / 1e9
            if left <= 0:
                raise subprocess.TimeoutExpired(batch, timeout)
            return left

        try:
            for argv in batch:
                child = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
                children.append(child)
                buffers.append(bytearray())
                selector.register(child.stdout, selectors.EVENT_READ, buffers[-1])
            while selector.get_map():
                for key, _ in selector.select(remaining()):
                    chunk = os.read(key.fd, 65536)
                    if not chunk:
                        selector.unregister(key.fileobj)
                        continue
                    buf = key.data
                    buf.extend(chunk)
                    if first is not None:
                        continue
                    if not scan:
                        if b"\0" in chunk:
                            first = time.monotonic_ns()
                        continue
                    # Skip the header and the depth-zero scan root. Defer
                    # decoding the rest of the manifest until after exit.
                    while (end := buf.find(b"\n", cursor)) >= 0:
                        record = json.loads(buf[cursor:end])
                        cursor = end + 1
                        if record["record"] == "entry" and record["depth"] > 0:
                            first = time.monotonic_ns()
                            break
            for child in children:
                # EOF can precede exit. Keep the deadline without letting
                # Popen.wait or poll reap the child and discard its rusage.
                while True:
                    pid, raw_status, stats = os.wait4(child.pid, os.WNOHANG)
                    if pid:
                        break
                    time.sleep(min(0.0001, remaining()))
                child.returncode = status = os.waitstatus_to_exitcode(raw_status)
                usage[child.args[0]] = stats
                if status and not (child.args[0] == "rg" and status == 1):
                    raise subprocess.CalledProcessError(status, child.args)
            finish = time.monotonic_ns()
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            if len(batch) == 1 and buffers:
                error.output = bytes(buffers[0])
            raise
        finally:
            for child in children:
                if child.returncode is None:
                    child.kill()
                    child.wait()
                child.stdout.close()

    timing = {"first": None if first is None else (first - start) / 1e6,
              "complete": (finish - start) / 1e6,
              "resources": resources(usage)}
    return timing, buffers


def manifest(root, output):
    lines = output.splitlines()
    summary = json.loads(lines[-1])
    if (summary["record"] != "summary" or summary["complete"] is not True
            or summary["totals"]["errors"]):
        raise ValueError("Incomplete dfdu scan")
    tree = {}
    for line in lines[:-1]:
        item = json.loads(line)
        if item["record"] == "header":
            continue
        if item["record"] != "entry" or item["errors"]:
            raise ValueError(f"Unexpected dfdu entry {item}")
        if item["depth"] == 0:
            continue
        name = relative(root, item["path"])
        if name in tree:
            raise ValueError(f"Duplicate dfdu path {name}")
        tree[name] = item["type"]
    return tree


def stream_paths(root, buf):
    seen = set()
    *records, tail = buf.split(b"\0")
    for raw in records:
        try:
            name = relative(root, raw.decode())
        except ValueError as error:
            # Keep absolute paths out of the report.
            raise ValueError("Invalid or out-of-scope result path") from error
        if name in seen:
            raise ValueError("Duplicate result path")
        seen.add(name)
        yield name
    if tail:
        raise ValueError("Truncated path stream")


def paths(root, buffers):
    hits = set()
    for buf in buffers:
        # A name and content match may legitimately refer to the same file.
        hits.update(stream_paths(root, buf))
    return sorted(hits)


def row(tool, query, trial, state, timing, **results):
    if timing["first"] is None:
        raise ValueError(f"No first path for {tool} {query}")
    return dict(tool=tool, backend=tool, query=query, trial=trial, state=state,
                input="cli", origin="launch", **timing, **results)


def spotlight(root, batches, expected, trials, rows):
    # Use the complete unindexed sets (also checked against fixture truth
    # by the caller's verifier). Discard a whole series if coverage changes.
    coverage = {}
    samples = {q: [] for q in batches}
    for trial in range(-1, trials):
        for query in sorted(batches, reverse=trial % 2 == 1):
            if query in coverage and coverage[query]["status"] != "exact":
                continue
            for state in (["probe"] if trial == -1 else ["cold", "warm"]):
                errors = []
                try:
                    timing, buffers = measure(batches[query], SPOTLIGHT_TIMEOUT)
                except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
                    if isinstance(error, subprocess.TimeoutExpired):
                        errors.append(f"mdfind timed out after {error.timeout} seconds.")
                    else:
                        errors.append(f"mdfind exited with status {error.returncode}.")
                    buffers = [error.output or b""]
                except OSError as error:
                    errors.append(f"mdfind unavailable ({error.strerror}).")
                    buffers = []

                # Retain complete, valid paths up to the first bad record.
                found = []
                try:
                    for buf in buffers:
                        found.extend(stream_paths(root, buf))
                except ValueError as error:
                    errors.append(f"mdfind: {error}.")
                found.sort()
                exact = not errors and found == expected[query]
                result = dict(paths=found, count=len(found), expected=len(expected[query]),
                              status="exact" if exact else "coverage-gap")
                coverage[query] = result
                if not exact:
                    result["reason"] = " ".join(errors + ["Timings excluded."]) if errors else (
                        "Scoped index results differ from the unindexed fixture search. "
                        "Temporary or hidden files and text may be unindexed or pending. "
                        "No indexing changes or retries. Timings excluded.")
                    result["missing"] = sorted(set(expected[query]) - set(found))
                    result["extra"] = sorted(set(found) - set(expected[query]))
                    break
                if trial >= 0:
                    samples[query].append(row("mdfind", query, trial, state, timing, paths=found))
    for query, result in coverage.items():
        if result["status"] == "exact":
            rows.extend(samples[query])
    return coverage


def run(root, trials, timeout=SEARCH_TIMEOUT):
    def identify(*argv):
        return subprocess.check_output(argv, text=True, timeout=15).splitlines()[0]

    batches = commands(str(root))
    data = {
        "revision": identify("git", "rev-parse", "HEAD:Sources"),
        "versions": {t: identify(t, "--version") for t in ("fd", "rg", "dfdu")},
        "bundledVersions": bundled_versions(),
        "spotlightOS": identify("sw_vers", "-productVersion"),
        "spotlightOSBuild": identify("sw_vers", "-buildVersion"),
        "commands": commands("<fixture>"),
        "trials": trials,
        "rows": [],
        "method": {
            "timeoutSeconds": {"searchBatch": timeout, "mdfind": SPOTLIGHT_TIMEOUT},
            "resources": "os.wait4 per launched process. macOS ru_maxrss in bytes (null if "
                         "unavailable), ru_utime and ru_stime in ms. fd+rg sums CPU and reports "
                         "the larger individual peak RSS, not simultaneous combined memory. "
                         "Excludes Python and Spotlight services.",
            "energy": "Unavailable because wait4 has no per-process energy counter.",
            "disk": "Unavailable because wait4 does not report physical I/O bytes and "
                    "the existing Spotlight index is shared. No private index is built.",
            "timing": "Monotonic ms from launch through first delimited result and all exits. "
                      "Includes startup and pipe transfer, excludes final validation and sorting.",
            "states": "Cold starts a new process pair or single command. Warm repeats immediately "
                      "with fresh processes. OS caches and the Spotlight index persist.",
            "scope": "Single-volume text fixture, literal case-insensitive basename search, "
                     "plus concurrent rg text matches for quartz. No UI or input delay measured.",
            "versions": "versions.fd identifies standalone PATH fd, also injected into FolderSearch "
                        "by the verifier. bundledVersions records release pins from "
                        "scripts/fetch-search-tools.sh. Bundled binaries were not timed. "
                        "The macOS build identifies the system mdfind release.",
            "matching": "Porpoise folds case and accents. fd and rg ignore case only. "
                        "Accent folding does not change the fixture matches.",
            "volumes": "fd, rg and dfdu use --one-file-system and do not follow links. "
                       "The fixture manifest checks dfdu reports the directory symlink "
                       "without descendants. FolderSearch omits that flag "
                       "and may cross volume boundaries.",
            "content": "Porpoise excludes descendants of apps and other packages, omits "
                       "browsable folders in + Contents and reads at most 5 MB per file. "
                       "fd can return folders and package descendants. rg searches whole "
                       "text files and skips files it detects as binary.",
            "limits": "fd, rg and mdfind have no configured result cap. Porpoise stops at "
                      "5,000 results. The separate Porpoise cap probe flags truncation.",
            "dfdu": "Full enumeration including size accounting and NDJSON formatting. "
                    "First includes harness JSON decoding through the first non-root entry. "
                    "Root excluded. No byte comparison or separate traversal timing.",
            "dfduRefresh": "Unavailable in this scan protocol. History disabled and each scan starts fresh.",
        },
    }
    expected = {}
    cases = [("fd", "needle"), ("fd+rg", "quartz"), ("dfdu", "tree")]
    for trial in range(trials):
        for tool, query in (cases if trial % 2 == 0 else reversed(cases)):
            for state in ("cold", "warm"):
                timing, buffers = measure(batches[tool], timeout)
                if tool == "dfdu":
                    tree = manifest(root, buffers[0])
                    if tree != data.setdefault("tree", tree):
                        raise ValueError("dfdu manifest changed between scans")
                    results = {"entries": len(tree)}
                else:
                    found = paths(root, buffers)
                    if found != expected.setdefault(query, found):
                        raise ValueError(f"Inconsistent {tool} results")
                    results = {"paths": found}
                data["rows"].append(row(tool, query, trial, state, timing, **results))
    data["spotlight"] = spotlight(root, batches["mdfind"], expected, trials, data["rows"])
    return data


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixture", type=Path)
    parser.add_argument("trials", type=int)
    parser.add_argument("output", type=Path)
    parser.add_argument("--timeout", type=int, default=SEARCH_TIMEOUT,
                        help="Seconds per non-Spotlight batch (default %(default)s)")
    args = parser.parse_args()
    if args.trials < 1 or args.timeout < 1 or not args.fixture.is_dir():
        parser.error("Provide a fixture directory, positive trial count and positive timeout")
    report = run(args.fixture.resolve(strict=True), args.trials, args.timeout)
    args.output.write_text(json.dumps(report, allow_nan=False) + "\n", encoding="utf-8")
