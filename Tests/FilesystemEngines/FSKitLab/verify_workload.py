"""Read back the guest workload from an independently mounted, read-only test image."""
import hashlib
from pathlib import Path
import sys
import stat


def expected():
    for index in range(1, 5):
        state = 71 + index
        for _ in range(16):
            state = (1664525 * state + 1013904223) & 0xFFFFFFFF
        length = (1, 511, 4096, 8193, 65537)[state % 5]
        yield f"document-{index}", bytes([(state >> 8) & 255]) * length
    yield "recovered", b"space restored"


def verify(directory):
    if not stat.S_ISDIR(directory.lstat().st_mode):
        raise ValueError("Missing workload directory")
    for name, data in saved_files():
        path = directory.parent / name
        info = path.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_size != len(data)
                or path.read_bytes() != data):
            raise ValueError(f"Incorrect saved file {name}")
    for name in ("lock", "fill", *(f"new-{i}" for i in range(1, 5))):
        path = directory / name
        try:
            path.lstat()
        except FileNotFoundError:
            continue
        raise ValueError(f"Stale workload file {name}")


def saved_files():
    yield "Foundation document.bin", b"Porpoise synthetic payload\n"
    for name, data in expected():
        yield "Workload/" + name, data


if __name__ == "__main__":
    if sys.argv[1:] == ["--checksums"]:
        # For minimal guests. Check absence of temporary files separately.
        for name, data in saved_files():
            print(hashlib.sha256(data).hexdigest(), " " + name)
    elif len(sys.argv) == 2:
        verify(Path(sys.argv[1]) / "Workload")
    else:
        sys.exit("Specify the test volume root or --checksums")
