"""Inspect a single generated Mac callback image without mounting or extracting it."""
import hashlib
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile

SIZE = 64 * 1024 * 1024
PAYLOAD = bytes(range(256)) * 32 + b"\x00"
NAME = "renamed-ä.txt"


def require(condition):
    if not condition:
        raise ValueError("Unexpected detached ext4 image or result")


def digest(image):
    info = image.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size == SIZE)
    with image.open("rb") as stream:
        result = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
        return result.hexdigest()


def inspect(image, expected, scratch):
    require(re.fullmatch("[0-9a-f]{64}", expected) and digest(image) == expected)
    env = dict(os.environ, LC_ALL="C")

    def run(*args, data=b""):
        return subprocess.run(args, input=data, capture_output=True, check=True, timeout=60, cwd=scratch, env=env).stdout

    probe = scratch / "screen"
    run("cc", "-std=c11", "-Wall", "-Werror", Path(__file__).resolve().with_name("ext4_reference.c"), "-o", probe)
    with image.open("rb") as stream:
        require(run(probe, data=stream.read(4096)) == b"candidate\n")
    run("e2fsck", "-fn", image)

    def debug(command):
        return run("debugfs", "-R", command, image)

    def listing(directory):
        rows = {}
        for line in debug("ls -p " + directory).splitlines():
            if not line:
                continue
            fields = line.split(b"/")
            require(len(fields) == 8 and fields[0] == fields[-1] == b"")
            name = fields[5].decode("utf-8")
            # Deleted directory slots have inode zero.
            if int(fields[1]) == 0:
                continue
            require(name not in rows)
            rows[name] = (int(fields[1]), int(fields[2], 8), fields[6])
        return rows

    root = listing("/")
    require(set(root) == {".", "..", "lost+found", "folder"})
    folder = listing("/folder")
    require(set(folder) == {".", "..", NAME})
    require(root["folder"][0] == folder["."][0] and root["."][0] == folder[".."][0])
    require(root["folder"][1] == stat.S_IFDIR | 0o700)
    require(folder[NAME][1:] == (stat.S_IFREG | 0o600, str(len(PAYLOAD)).encode()))
    require(debug("cat /folder/" + NAME) == PAYLOAD)
    require(digest(image) == expected)


if __name__ == "__main__":
    require(sys.platform == "linux" and os.getenv("RUNNER_ENVIRONMENT") == "github-hosted"
            and os.getenv("GITHUB_ACTIONS") == "true" and os.geteuid() != 0)
    root = Path(os.environ["RUNNER_TEMP"]).resolve()
    with tempfile.TemporaryDirectory(dir=root) as work:
        inspect(root / "handoff" / "callback.ext4", os.environ["IMAGE_DIGEST"], Path(work))
    print("Linux verified the exact detached Mac callback image. No mount or release qualification.")
