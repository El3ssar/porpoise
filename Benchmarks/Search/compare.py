"""Validate the M1 fixture streams and summarize paired observations (Python 3.9+)."""

import argparse
import json
import math
from pathlib import Path
import re
import subprocess
import sys
import unicodedata

sys.dont_write_bytecode = True
import references

TRIALS = 20
STATES = ("cold", "warm")
BACKENDS = {"indexed": "SearchIndex", "folder": "FolderSearch", "replace": "FolderSearch",
            "crawl": "IndexCrawler", "refresh": "SearchIndex"}
ORIGINS = {"cli": "launch", "api": "call", "type": "keystroke", "return": "submit"}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def unique(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "duplicate JSON key")
    return result


def finite(token):
    value = float(token)
    require(math.isfinite(value), "nonfinite number")
    return value


def read(path):
    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique,
                      parse_float=finite, parse_constant=finite)


def positive(value):
    require(type(value) in (float, int) and math.isfinite(value) and value > 0,
            "expected positive measurement")
    return value


def count(value, expected):
    require(type(value) is int and value == expected, "wrong count")


def description(value):
    require(isinstance(value, str) and value.strip(), "missing description")


def truth(tree):
    # Only the random directory token comes from the streams.
    sub, = [name for name in tree if re.fullmatch(r"sub [0-9a-f]{8}", name)]
    hits = {"needle": sorted([".needle.txt", "NEEDLE-é.txt", sub + "/needle.txt"]),
            "quartz": sorted([".hidden.txt", "quartz.txt", sub + "/body.txt"])}
    expected = {name: "file" for name in hits["needle"] + hits["quartz"]}
    expected.update({sub: "dir", "link": "symlink", "noise.txt": "file", "twin.txt": "file"})
    for n in range(100):
        directory = f"batch{n:03d}"
        expected[directory] = "dir"
        for i in range(100):
            expected[f"{directory}/record{i:03d}.txt"] = "file"
    require(tree == expected, "invalid fixture manifest")
    return hits


def coverage(result, paths):
    found = result["paths"]
    require(found == sorted(set(found)), "duplicate or unordered Spotlight paths")
    for path in found:
        require(unicodedata.normalize("NFC", path) == path and "\0" not in path
                and not {"", ".", ".."}.intersection(path.split("/")), "invalid relative path")
    count(result["count"], len(found))
    count(result["expected"], len(paths))
    if found == paths:
        require(result["status"] == "exact" and set(result) == {"status", "count", "expected", "paths"},
                "incorrect exact coverage")
        return True
    require(result["status"] == "coverage-gap"
            and result["missing"] == sorted(set(paths) - set(found))
            and result["extra"] == sorted(set(found) - set(paths)), "incorrect coverage gap")
    description(result["reason"])
    return False


def footprint(pair):
    require(isinstance(pair, list) and len(pair) == 2, "missing footprint pair")
    for value in pair:
        require(type(value) is int and value > 0, "invalid footprint")


def percentiles(values):
    ordered = sorted(values)
    return [ordered[math.ceil(len(values) * p / 100) - 1] for p in (50, 95)]


def check_costs(app):
    costs = app["costs"]
    require(set(costs) == {"buildMs", "loadMs", "loadsMs", "peakBytes", "indexBytes",
                           "buildFootprintBytes", "loadFootprintBytes", "energy",
                           "buildMethod", "memoryMethod"}, "unexpected cost schema")
    positive(costs["buildMs"])
    for key in ("peakBytes", "indexBytes"):
        require(type(costs[key]) is int and costs[key] > 0, key)
    footprint(costs["buildFootprintBytes"])
    loads = costs["loadsMs"]
    require(len(loads) == len(costs["loadFootprintBytes"]) == 4 * TRIALS, "missing loads")
    for value, pair in zip(loads, costs["loadFootprintBytes"]):
        positive(value)
        footprint(pair)
    require(positive(costs["loadMs"]) == percentiles(loads)[0], "wrong load median")
    for key in ("memoryMethod", "buildMethod"):
        description(costs[key])
    energy = costs["energy"]
    if set(energy) == {"unavailable"}:
        description(energy["unavailable"])
        require(len(energy["unavailable"].strip()) > 15, "missing energy explanation")
    else:
        require(set(energy) == {"joules", "method"}, "ambiguous energy")
        positive(energy["joules"])
        description(energy["method"])
    cap = app["cap"]
    require(set(cap) == {"total", "returned", "truncated"}, "unexpected cap schema")
    count(cap["total"], 5001)
    count(cap["returned"], 5000)
    require(cap["truncated"] is True and app["refreshFound"] is True
            and app["staleRejected"] is True, "failed correctness probe")


def resources(data, tool):
    processes = data["processes"]
    require(set(processes) == set(tool.split("+")), "missing process")
    for usage in [data, *processes.values()]:
        peak = usage["peakBytes"]
        require(peak is None or (type(peak) is int and peak > 0), "invalid RSS")
        for key in ("userMs", "systemMs"):
            value = usage[key]
            require(type(value) in (int, float) and math.isfinite(value) and value >= 0, key)
    peaks = [p["peakBytes"] for p in processes.values()]
    require(data["peakBytes"] == (max(peaks) if all(peaks) else None), "wrong RSS")
    for key in ("userMs", "systemMs"):
        require(data[key] == sum(p[key] for p in processes.values()), "wrong CPU total")
    return {key: data[key] for key in ("peakBytes", "userMs", "systemMs")}


def observation(row, hits, entries):
    tool, query, mode = row["tool"], row["query"], row["input"]
    require(row["backend"] == BACKENDS.get(tool, tool) and row["origin"] == ORIGINS[mode],
            "backend or origin mismatch")
    if query == "tree":
        count(row["entries"], entries)
    elif query == "addition":
        require(row["paths"] == [f"added-{row['state']}-{row['trial']}.txt"], "refresh missed")
    else:
        require(row["paths"] == hits[query], "incorrect search results")

    first, complete = positive(row["first"]), positive(row["complete"])
    require(first <= complete, "completion before first result")
    times = dict(first=first, complete=complete)
    extra = {}
    if mode == "cli":
        extra = resources(row["resources"], tool)
    elif mode == "api":
        require(first == complete, "unexpected intermediate API publication")
        if tool == "crawl":
            extra["constructionMs"] = positive(row["constructionMs"])
    else:
        dispatch = positive(row["dispatch"])
        draw = positive(row["renderFirst"])
        final = positive(row["renderComplete"])
        require(dispatch <= first <= draw <= final and complete <= final, "invalid UI timing")
        if mode == "type":
            minimum = 10 if (tool, query) == ("indexed", "needle") else 270
            require(dispatch >= minimum, "debounce bypassed")
        times.update(dispatch=dispatch, renderFirst=draw, renderComplete=final,
                     engineFirst=first-dispatch, engineComplete=complete-dispatch)
        footprint(row["footprintBytes"])
        extra["beforeBytes"], extra["afterBytes"] = row["footprintBytes"]
        if tool == "replace":
            drained = positive(row["lateBatchDrainedMs"])
            require(dispatch <= drained <= first and row["rejectedPaths"] == ["noise.txt"],
                    "invalid replacement evidence")
            extra["lateBatchDrainedMs"] = drained
    return times, extra


def groups(rows, cases, hits, entries):
    expected = {(tool, query, state, mode, i) for tool, query, mode in cases
                for state in STATES for i in range(TRIALS)}
    require(isinstance(rows, list), "expected rows")
    samples, auxiliary = {}, {}
    for row in rows:
        key = tuple(row[k] for k in ("tool", "query", "state", "input", "trial"))
        require(type(key[-1]) is int and key in expected, "unexpected or duplicate trial")
        expected.remove(key)
        group = "/".join(key[:-1])
        times, extra = observation(row, hits, entries)
        for table, metrics in ((samples, times), (auxiliary, extra)):
            for name, value in metrics.items():
                series = table.setdefault(group, {}).setdefault(name, [None] * TRIALS)
                series[key[-1]] = value
    require(not expected, "missing trial")
    return samples, auxiliary


def summarize(table):
    return {group: {name: percentiles(values) if None not in values else None
                    for name, values in metrics.items()} for group, metrics in table.items()}


def identify(*args):
    return subprocess.check_output(args, text=True, timeout=15).splitlines()[0]


def compare(ref, app):
    require(ref["revision"] == app["revision"] == identify("git", "rev-parse", "HEAD:Sources"),
            "source mismatch")
    versions = {tool: identify(tool, "--version") for tool in ("fd", "rg", "dfdu")}
    require(ref["versions"] == app["versions"] == versions, "version mismatch")
    require(ref["commands"] == references.commands("<fixture>")
            and ref["bundledVersions"] == references.bundled_versions(), "reference configuration")
    for key in ("spotlightOS", "spotlightOSBuild"):
        description(ref[key])
    for key in ("resources", "energy", "disk", "timing", "states", "scope", "versions",
                "matching", "volumes", "content", "limits", "dfdu", "dfduRefresh"):
        description(ref["method"][key])
    for key in ("searchBatch", "mdfind"):
        positive(ref["method"]["timeoutSeconds"][key])
    for key in ("timing", "capScope", "replacement"):
        description(app[key])
    count(ref["trials"], TRIALS)
    require(ref["tree"] == app["tree"], "manifest mismatch")
    hits = truth(ref["tree"])
    entries = len(ref["tree"])
    check_costs(app)
    controls = [("fd", "needle", "cli"), ("fd+rg", "quartz", "cli"), ("dfdu", "tree", "cli")]
    require(set(ref["spotlight"]) == set(hits), "Spotlight queries")
    for query, paths in hits.items():
        if coverage(ref["spotlight"][query], paths):
            controls.append(("mdfind", query, "cli"))
    cases = [(tool, query, mode) for tool in ("indexed", "folder")
             for query in hits for mode in ("type", "return")]
    cases.extend([("crawl", "tree", "api"), ("refresh", "addition", "api"),
                  ("replace", "needle", "type")])
    samples, auxiliary = groups(ref["rows"], controls, hits, entries)
    timings, details = groups(app["rows"], cases, hits, entries)
    samples.update(timings)
    auxiliary.update(details)
    return dict(revision=ref["revision"], versions=versions, trials=TRIALS, entries=entries,
                matches={q: len(paths) for q, paths in hits.items()}, spotlight=ref["spotlight"],
                cap=app["cap"], costs=app["costs"], staleRejected=True, refreshFound=True,
                samples=samples, stats=summarize(samples), auxiliaryStats=summarize(auxiliary))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", action="store_true",
                        help="retain only counts and status for Spotlight, omitting fixture paths")
    for name in ("references", "porpoise", "summary"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    try:
        result = compare(read(args.references), read(args.porpoise))
        if args.baseline:
            result["spotlight"] = {
                query: {key: evidence[key] for key in ("count", "expected", "status")}
                for query, evidence in result["spotlight"].items()
            }
        output = json.dumps(result, indent=2, sort_keys=True, allow_nan=False)
        args.summary.write_text(output + "\n", encoding="utf-8")
    except (ValueError, KeyError, TypeError, OverflowError, OSError, subprocess.SubprocessError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
