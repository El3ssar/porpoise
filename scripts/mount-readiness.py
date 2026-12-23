#!/usr/bin/env python3
"""Reproduce the reviewed packaging blockers offline.

This is not a full inventory. Only the three pinned inputs are covered.
Success reproduces a distribution finding and says nothing about write access.
"""

import argparse
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import stat


# Reinspect the targets, bundle assembly and signing before updating any pin.
PINS = {
    "Package.swift": "ae44ec70f9410c50734c13cbbbfb6f3f2e46f8bb095ca5ab2c0998c23f349051",
    "scripts/make-app.sh": "7b69aa479a7c9fec412f35b69b2dbc7d3bb21971e9df18516785b865fdc73522",
    "Resources/Porpoise.entitlements": "a704f8a07f376aa05fd749bd892371b6f9964ddd5c792e9df9c1aecc8e4332dd",
}

# Pinned upstream references, independent of --root.
ROUTES = {
    "ntfs": ("xntfs", "ntfs-3g", "2da1fc6ae4afc2487f6fba70fc02420af0fca0cc"),
    "ext4": ("xlinuxfs", "LKL", "f9da28e8cfdf6a4574a31e8baa9ba1811ef4c2e4"),
}


def read_input(root, name):
    """Stay under the supplied directory and reject links and special files."""
    path = Path(name)
    with ExitStack() as stack:
        parent = None
        for directory in (root, *path.parts[:-1]):
            parent = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                             dir_fd=parent)
            stack.callback(os.close, parent)
        if not stat.S_ISREG(os.stat(path.name, dir_fd=parent, follow_symlinks=False).st_mode):
            raise ValueError(f"{name} must be a regular file")
        fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        with os.fdopen(fd, "rb") as source:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise ValueError(f"{name} changed type")
            # Bound reads even if a reviewed file was replaced by a large input.
            data = source.read(65537)
            if len(data) > 65536:
                raise ValueError(f"{name} exceeds the reviewed input limit")
            return data


def inspect_package(root):
    evidence = {}
    for name, expected in PINS.items():
        data = read_input(root, name)
        lower = data.lower()
        for marker in (b"xntfs", b"xlinuxfs", b"ntfs-3g", b"lkl", b"fskit", b".appex", b".provisionprofile"):
            if marker in lower:
                raise ValueError(f"{name} now mentions {marker.decode()}")
        if name == "scripts/make-app.sh" and (b"Porpoise Signing" not in data or b" -s -" not in data):
            raise ValueError(f"{name} signing paths changed")
        evidence[name] = hashlib.sha256(data).hexdigest()
        if evidence[name] != expected:
            raise ValueError(f"{name} SHA-256 changed")
    return evidence


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", required=True, type=Path)
    args = parser.parse_args()
    try:
        evidence = inspect_package(args.root)
    except (OSError, ValueError) as error:
        parser.error(f"Packaging reinspection required — {error}")

    report = {}
    for filesystem, (project, engine, revision) in ROUTES.items():
        report[filesystem] = {
            "project": project,
            "engine": engine,
            "revision": revision,
            "status": "blocked",
            "release": False,
            "evidence": evidence,
            "blocker": (
                f"Package.swift omits the {project} module and its {engine} dependency. "
                f"make-app.sh bundles no {project} extension or {engine} engine. "
                "Its Porpoise Signing and ad hoc paths supply no authorizing FSKit profile. "
                "Porpoise.entitlements only disables library validation."
            ),
        }
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
