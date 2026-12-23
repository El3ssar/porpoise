#!/usr/bin/env python3
"""Check one synthetic receipt offline. No mount, provenance or release verdict."""
import argparse
import json
from pathlib import Path
import re
import sys


# Pinned source revisions for this experiment.
ROUTES = {
    "ntfs": ("xntfs", "2da1fc6ae4afc2487f6fba70fc02420af0fca0cc"),
    "ext4": ("xlinuxfs", "f9da28e8cfdf6a4574a31e8baa9ba1811ef4c2e4"),
}
FLAGS = {"synthetic", "flushed", "closed", "disposable", "isolated",
         "unmounted", "writable", "clean"}
IDS = {"volumeID", "reopenedVolumeID", "mountID", "remountID"}
HASHES = {"imageSHA256", "writtenSHA256", "readSHA256"}
COUNTS = {"bytes", "readBytes"}
FIELDS = FLAGS | IDS | HASHES | COUNTS | {
    "format", "project", "revision", "activeDriver", "reopenedDriver", "writer",
}


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON key")
        result[key] = value
    return result


def validate(row):
    if not isinstance(row, dict) or row.keys() != FIELDS:
        raise ValueError("expected one object with exactly the synthetic receipt fields")
    for key in FLAGS:
        if row[key] is not True:
            raise ValueError(f"{key} must be true")
    for key in COUNTS:
        if type(row[key]) is not int or row[key] <= 0:
            raise ValueError(f"{key} must be a positive integer")
    for key in FIELDS - FLAGS - COUNTS:
        if not isinstance(row[key], str) or not row[key].strip():
            raise ValueError(f"{key} must be a nonblank string")

    if row["format"] not in ROUTES:
        raise ValueError("unknown format")
    project, revision = ROUTES[row["format"]]
    if row["revision"] != revision or row["project"] != project:
        raise ValueError("project or revision does not match format")
    if row["activeDriver"] != project or row["reopenedDriver"] != project:
        raise ValueError("both mounts must use the pinned project")
    if row["writer"] != "external":
        raise ValueError("expected an external writer")
    if row["volumeID"] != row["reopenedVolumeID"]:
        raise ValueError("volume changed")
    if row["mountID"].strip() == row["remountID"].strip():
        raise ValueError("mount sessions must be distinct")
    for key in HASHES:
        if not re.fullmatch("[0-9a-f]{64}", row[key]):
            raise ValueError(f"{key} must be lowercase SHA-256 hex")
    if row["bytes"] != row["readBytes"] or row["writtenSHA256"] != row["readSHA256"]:
        raise ValueError("readback differs from write")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path)
    args = parser.parse_args()
    try:
        validate(json.loads(args.file.read_text(encoding="utf-8"), object_pairs_hook=unique_object))
    except (OSError, ValueError, RecursionError) as error:
        print(f"Receipt rejected: {error}", file=sys.stderr)
        return 1
    print("Synthetic receipt consistent. No real write, remount or release verified.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
