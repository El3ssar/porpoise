"""Independent guest preflight. No Porpoise driver, attachment or release verdict."""
import ctypes
import os
from pathlib import Path
import subprocess
import sys
import tempfile

DATA = bytes(range(256)) * 17 + b"\0"
NAME = "sample \u00e9 \u6771.bin"


def require(condition):
    if not condition:
        raise RuntimeError("Reference check failed")


def windows(root):
    from ctypes import wintypes
    volume = ctypes.create_unicode_buffer(256)
    info = ctypes.WinDLL("kernel32", use_last_error=True).GetVolumeInformationW
    info.argtypes = [wintypes.LPCWSTR, wintypes.LPWSTR, wintypes.DWORD, wintypes.LPDWORD,
                     wintypes.LPDWORD, wintypes.LPDWORD, wintypes.LPWSTR, wintypes.DWORD]
    info.restype = wintypes.BOOL
    require(info(root.anchor, None, 0, None, None, None, volume, len(volume)))
    require(volume.value == "NTFS")
    source = root / NAME
    with source.open("xb") as file:
        file.write(DATA)
        file.flush()
        os.fsync(file.fileno())
    Path(str(source) + ":fixture").write_bytes(b"second stream")
    target = root / "renamed.bin"
    source.rename(target)
    require(not source.exists() and target.read_bytes() == DATA)
    require(Path(str(target) + ":fixture").read_bytes() == b"second stream")
    print("Native NTFS scratch-file preflight passed. No cross-guest qualification.")


def linux(root):
    def tool(*args):
        return subprocess.run(args, cwd=root, env=dict(os.environ, LC_ALL="C"), stdin=subprocess.DEVNULL, capture_output=True,
                              check=True, timeout=60).stdout

    seed = root / "seed"
    seed.mkdir()
    original = seed / "sample"
    original.write_bytes(DATA)
    original.chmod(0o640)
    (seed / NAME).write_bytes(DATA[::-1])
    os.link(original, seed / "second")
    (seed / "link").symlink_to("sample")
    with (root / "reference.ext4").open("xb") as image:
        image.truncate(64 * 1024 * 1024)
    tool("mke2fs", "-q", "-t", "ext4", "-d", "seed", "reference.ext4")
    tool("e2fsck", "-fn", "reference.ext4")
    restored = root / "restored"
    restored.mkdir()
    tool("debugfs", "-R", "rdump / restored", "reference.ext4")
    require((restored / "sample").read_bytes() == DATA)
    require((restored / NAME).read_bytes() == DATA[::-1])
    require((restored / "sample").stat().st_mode & 0o777 == 0o640)
    require(os.readlink(restored / "link") == "sample")
    # rdump may expand hard links. Check the original inode numbers on the image.
    def inode(name):
        fields = tool("debugfs", "-R", "stat /" + name, "reference.ext4").split()
        require(fields[:1] == [b"Inode:"] and fields[1].isdigit())
        return int(fields[1])
    require(inode("sample") == inode("second") > 0)
    print("Detached ext4 preflight passed. No cross-guest qualification.")


if __name__ == "__main__":
    require(os.getenv("GITHUB_ACTIONS") == "true" and os.getenv("RUNNER_ENVIRONMENT") == "github-hosted")
    require(sys.platform in ("win32", "linux"))
    with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as folder:
        (windows if sys.platform == "win32" else linux)(Path(folder).resolve())
