"""Return a separate synthetic NTFS partition for read-only native verification."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile

from check_handoff import SIZE, check_export, digest, require
from guest_mount import BASE, guest


def exercise(seed, expected, target):
    require(digest(seed) == expected)
    original = seed.read_bytes()
    require(len(original) == SIZE and hashlib.sha256(original).hexdigest() == expected)
    result = subprocess.run([BASE / "test-tools/memory-check"], input=original,
                            stdout=subprocess.PIPE, check=True, timeout=30).stdout
    require(len(result) == SIZE and result != original and digest(seed) == expected)
    require(result[:512] == original[:512] == result[-512:])
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        detached = Path(tmp) / "handoff-ntfs.img"
        with detached.open("xb") as stream:
            stream.write(result)
        check_export(detached, "ntfs")
        returned = hashlib.sha256(result).hexdigest()
        require(digest(detached) == returned)
    target.parent.mkdir(mode=0o700)
    with target.open("xb") as stream:
        stream.write(result)
    require(digest(target) == returned)
    return returned


if __name__ == "__main__":
    guest()
    root = Path(os.environ["RUNNER_TEMP"]).resolve()
    value = exercise(root / "seed/seed.ntfs", os.environ["SEED_DIGEST"], root / "mounted/memory.ntfs")
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print("digest=" + value, file=output)
    print("In-memory NTFS reopen and flush failure checks passed. No FSKit mount.")
