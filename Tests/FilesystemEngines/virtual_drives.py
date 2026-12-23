"""Simultaneous disposable volumes using local or installed workers, without disk devices."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import hashlib
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time

from mount import base, mounted, run, workers

tools = base / "test-tools"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def format_new(path, fs):
    with path.open("xb") as file:
        file.truncate(128 * 1024 * 1024)
    if fs == "ntfs":
        run(tools / "mkntfs", "-FQ", path)
    else:
        run(tools / "mke2fs", "-q", "-F", "-t", "ext4", path)


def verify(path, fs):
    if fs == "ntfs":
        run(tools / "ntfsfix", "-n", path)
    else:
        run(tools / "e2fsck", "-fn", path)


@contextmanager
def volume(root, fs):
    path = root / fs
    point = root / (fs + "-mount")
    require(not point.exists(), "unexpected mount point")
    proc = sp.Popen([base / "test-drive", path, point], cwd=workers)
    try:
        for _ in range(150):
            require(proc.poll() is None, f"{fs} exited during startup")
            if mounted(point):
                break
            time.sleep(.05)
        else:
            raise TimeoutError(fs)
        run(base / "visible-volume", point)
        yield point
    finally:
        if mounted(point):
            run("/sbin/umount", point)
        require(proc.wait(timeout=15) == 0 and not mounted(point), f"{fs} cleanup failed")
    verify(path, fs)


def write_one(job):
    source, target = job
    stage = target.with_suffix(".partial")
    run("/bin/cp", "-X", source, stage)
    run("/bin/mv", stage, target)
    run("/usr/bin/cmp", source, target)


def populate(point, sources):
    folder = point / "A résumé 文件"
    folder.mkdir()
    return [(source, folder / source.name) for source in sources]


def save_document(point, sources):
    target = point / "document.bin"
    stage = point / ".pending-save"
    target.write_bytes(b"old contents")
    with stage.open("xb") as f:
        f.write(sources[-2].read_bytes())
        f.flush()
        os.fsync(f.fileno())
    try:
        with stage.open("xb"):
            raise RuntimeError("exclusive create opened an existing file")
    except FileExistsError:
        pass
    run("/usr/bin/cmp", sources[-2], stage)
    os.replace(stage, target)
    run("/usr/bin/cmp", sources[-2], target)
    with target.open("r+b") as f:
        f.seek(4093)
        f.write(b"changed")
        f.truncate(65539)
        f.flush()
        os.fsync(f.fileno())


def check_data(point, sources):
    run("/usr/bin/cmp", sources[-2], point / "Foundation document.bin")
    expected = bytearray(sources[-2].read_bytes()[:65539])
    expected[4093:4100] = b"changed"
    require((point / "document.bin").read_bytes() == expected, "saved document mismatch")
    require(not (point / ".pending-save").exists(), "rename left temporary file")
    for source in sources:
        run("/usr/bin/cmp", source, point / "A résumé 文件" / source.name)


def reject(path, point, expected):
    before = hashlib.sha256(path.read_bytes()).digest()
    proc = sp.Popen([base / "test-drive", path, point], cwd=workers)
    try:
        status = proc.wait(timeout=5)
    except sp.TimeoutExpired:
        if mounted(point):
            run("/sbin/umount", point)
        proc.wait(timeout=15)
        raise
    require(status == expected and not mounted(point), "unexpected mount")
    require(hashlib.sha256(path.read_bytes()).digest() == before, "rejected disk was modified")
    if point.exists():
        point.rmdir()


def dirty_ntfs(path):
    # Mark the resident $Volume information attribute dirty on our scratch NTFS.
    with path.open("r+b") as f:
        boot = f.read(512)
        sector = int.from_bytes(boot[11:13], "little")
        cluster = sector * boot[13]
        record = int.from_bytes(boot[64:65], "little", signed=True)
        size = 1 << -record if record < 0 else record * cluster
        start = int.from_bytes(boot[48:56], "little") * cluster + 3 * size
        f.seek(start)
        entry = f.read(size)
        require(entry[:4] == b"FILE", "missing volume record")
        offset = int.from_bytes(entry[20:22], "little")
        while offset + 24 <= size:
            kind = int.from_bytes(entry[offset:offset+4], "little")
            length = int.from_bytes(entry[offset+4:offset+8], "little")
            require(length >= 24 and offset + length <= size, "bad attribute")
            if kind == 0x70:
                value = int.from_bytes(entry[offset+20:offset+22], "little")
                flag = offset + value + 10
                require(entry[offset+8] == 0 and flag < offset + length and
                        flag % sector < sector - 2, "unexpected volume information")
                # $MFTMirr also holds record 3. A mismatch would mask the dirty-bit test.
                mirror = int.from_bytes(boot[56:64], "little") * cluster + 3 * size
                f.seek(mirror)
                require(f.read(size) == entry and not entry[flag] & 1, "invalid baseline")
                for position in (start, mirror):
                    f.seek(position + flag)
                    f.write(bytes([entry[flag] | 1]))
                return
            offset += length
    raise RuntimeError("no volume information")


def main():
    require(os.getuid() != 0, "run without sudo")
    root = Path(tempfile.mkdtemp(dir="/private/tmp"))
    print(root, flush=True)
    for fs in ("ntfs", "ext4"):
        format_new(root / fs, fs)
    sources = []
    for i, size in enumerate([0, 1, 511, 512, 513, 4095, 4096, 4097, 65535, 65536,
                              65537, 1048577, 8388609, 16777219]):
        source = root / f"payload {i}.bin"
        source.write_bytes(os.urandom(size))
        sources.append(source)
    with volume(root, "ext4") as ext:
        with volume(root, "ntfs") as nt:
            jobs = list(zip(populate(nt, sources), populate(ext, sources)))
            with ThreadPoolExecutor(max_workers=6) as pool:
                list(pool.map(write_one, [job for pair in jobs for job in pair]))
            for point in (nt, ext):
                save_document(point, sources)
                run(base / "visible-volume", point, sources[-2])
        check_data(ext, sources)
        write_one((sources[-1], ext / "after-eject.bin"))
        with volume(root, "ntfs") as nt:
            check_data(nt, sources)
    with volume(root, "ext4") as ext:
        check_data(ext, sources)
        run("/usr/bin/cmp", sources[-1], ext / "after-eject.bin")
    print("Concurrent writes, save, independent eject and remount passed", flush=True)
    dirty_ntfs(root / "ntfs")
    reject(root / "ntfs", root / "rejected", 5)
    print("Dirty NTFS rejected unchanged", flush=True)
    with (root / "ext4").open("r+b") as f:
        f.seek(1120)
        flags = f.read(1)[0]
        f.seek(1120)
        f.write(bytes([flags | 4]))
    reject(root / "ext4", root / "rejected", 3)
    print("Pending ext4 journal rejected unchanged", flush=True)
    # Never recursively clean up a mount point.
    for path in sources + [root / "ntfs", root / "ext4"]:
        path.unlink()
    root.rmdir()


if __name__ == "__main__":
    main()
