"""Exhaust only bounded, newly created virtual volumes. Never fill host storage."""
import errno
import os
from pathlib import Path
import tempfile

from virtual_drives import format_new, require, volume


def test(fs):
    root = Path(tempfile.mkdtemp(dir="/private/tmp"))
    print(root, fs, flush=True)
    format_new(root / fs, fs)
    original = os.urandom(65539)
    chunk = os.urandom(1024 * 1024)
    with volume(root, fs) as point:
        require(point.stat().st_dev != root.stat().st_dev, "missing virtual volume")
        with (point / "original").open("xb") as f:
            f.write(original)
            f.flush()
            os.fsync(f.fileno())
        try:
            with (point / "pending").open("xb", buffering=0) as f:
                # A hard limit protects the host even if a driver misreports capacity.
                for _ in range(132):
                    written = f.write(chunk)
                    require(written == len(chunk), f"short write ({written})")
                    os.fsync(f.fileno())
        except OSError as error:
            if error.errno != errno.ENOSPC:
                raise
        else:
            raise RuntimeError("volume failed to report ENOSPC")
        require((point / "original").read_bytes() == original, "existing file changed")
        (point / "pending").unlink()
        with (point / "retry").open("xb") as f:
            f.write(chunk)
            f.flush()
            os.fsync(f.fileno())
    with volume(root, fs) as point:
        require((point / "original").read_bytes() == original, "original changed on remount")
        require((point / "retry").read_bytes() == chunk, "retry changed on remount")
        require(not (point / "pending").exists(), "partial file reappeared")
    (root / fs).unlink()
    root.rmdir()
    print(fs, "disk full, original preservation and retry passed", flush=True)


if __name__ == "__main__":
    require(os.getuid(), "run without sudo")
    for name in ("ntfs", "ext4"):
        test(name)
