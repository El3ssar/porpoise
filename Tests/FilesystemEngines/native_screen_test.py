"""Run only on synthetic regular-file NTFS and ext4 fixtures."""
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

screen, ntfs, ext4 = map(Path, sys.argv[1:])


def run(data, kind, expected, offset=0):
    with tempfile.TemporaryFile() as temp:
        temp.seek(offset)
        temp.write(data)
        temp.flush()
        # A writable fd is rejected even for a clean image.
        command = [screen, kind, str(offset), str(len(data))]
        assert subprocess.run(command, stdin=temp).returncode == 2
    with tempfile.NamedTemporaryFile() as temp:
        temp.seek(offset)
        temp.write(data)
        temp.flush()
        with open(temp.name, "rb") as source:
            result = subprocess.run(command, stdin=source, timeout=15)
            assert result.returncode == expected, (kind, expected, result.returncode)


for kind, path in [("ntfs", ntfs), ("ext4", ext4)]:
    info = path.lstat()
    assert stat.S_ISREG(info.st_mode) and info.st_size == 64 << 20
    data = bytearray(path.read_bytes())
    run(data, kind, 0)
    run(data, kind, 0, 1 << 20)
    run(data, "ext4" if kind == "ntfs" else "ntfs", 1)
    if kind == "ntfs":
        # Set the dirty flag in both Volume Information records.
        def number(start, n):
            return int.from_bytes(data[start:start+n], "little")

        dirty = data.copy()
        for boot in [48, 56]:
            cluster = number(11, 2) * data[13]
            unit = int.from_bytes(data[64:65], "little", signed=True)
            record_size = 1 << -unit if unit < 0 else unit * cluster
            record = number(boot, 8) * cluster + 3 * record_size
            assert data[record:record+4] == b"FILE"
            attr = record + number(record + 20, 2)
            while number(attr, 4) != 0x70:
                length = number(attr + 4, 4)
                assert length and attr + length < record + record_size
                attr += length
            dirty[attr + number(attr + 20, 2) + 10] |= 1
        run(dirty, kind, 1)
        data[-1] ^= 1
    else:
        dirty = data.copy()
        dirty[1024+58] = 0
        run(dirty, kind, 1)
        data[1024+1020] ^= 1
    run(data, kind, 1)
    print(kind, "clean, offset, descriptor, wrong format, dirty and damaged checks passed")
