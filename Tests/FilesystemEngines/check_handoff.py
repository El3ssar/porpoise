"""Sanity checks for freshly generated, closed synthetic images only."""
import hashlib
import os
from pathlib import Path
import stat
import sys
import unicodedata

SIZE = 64 * 1024 * 1024
PAYLOAD = bytes(range(256)) * 32 + b"\x00"
NAME = "renamed-ä.txt"


def matching_name(names):
    matches = [name for name in names if unicodedata.normalize("NFC", name) == NAME]
    require(len(matches) == 1)
    return matches[0]


def fixture(root, kind):
    require(sys.argv[1:] in ([], ["mounted"]))
    if sys.argv[1:]:
        return root / "mounted" / ("guest." + kind)
    return root / "handoff" / ("callback." + kind)


def require(condition):
    if not condition:
        raise ValueError("Unexpected detached filesystem image or result")


def digest(image):
    info = image.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size == SIZE)
    with image.open("rb") as stream:
        result = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
        return result.hexdigest()


def check_export(image, kind):
    require(kind in ("ext4", "ntfs") and image.name == "handoff-" + kind + ".img")
    digest(image)
    raw = image.read_bytes()
    names = (NAME, unicodedata.normalize("NFD", NAME))
    if kind == "ext4":
        require(raw[1080:1082] == b"\x53\xef" and any(n.encode() in raw for n in names))
    else:
        require(raw[3:11] == b"NTFS    " and any(n.encode("utf-16-le") in raw for n in names))
    private_paths = [Path.home(), Path.cwd(), image.parent, Path(os.environ["RUNNER_TEMP"])]
    if "GITHUB_WORKSPACE" in os.environ:
        private_paths.append(Path(os.environ["GITHUB_WORKSPACE"]))
    for path in private_paths:
        require(os.fsencode(path) not in raw and str(path).encode("utf-16-le") not in raw)


if __name__ == "__main__":
    check_export(Path(sys.argv[1]), sys.argv[2])
