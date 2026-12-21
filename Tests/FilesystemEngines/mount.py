"""Mount disposable raw files via the real worker. Never attach a disk device."""
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import time

base = Path(__file__).resolve().parents[2] / "build/filesystems"


workers = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else base


def run(*args):
    sp.run(args, check=True, timeout=30, stdout=sp.DEVNULL)


def mounted(point):
    table = sp.check_output(["/sbin/mount"], timeout=5).decode()
    return any(f" on {point} (nfs," in line for line in table.splitlines())


def exercise(volume, point, source, phase):
    proc = sp.Popen([base / "test-drive", volume, point], cwd=workers)
    try:
        for _ in range(150):
            if proc.poll() is not None:
                raise RuntimeError(f"mount failed ({proc.returncode})")
            if mounted(point):
                break
            time.sleep(.05)
        else:
            raise TimeoutError("mount")
        run(base / "visible-volume", point)
        folder = point / "Test folder"
        item = folder / "résumé.bin"
        if phase == 0:
            run("/bin/mkdir", folder)
            run("/bin/cp", "-X", source, folder / "data")
            run("/bin/mv", folder / "data", item)
        if phase <= 1:
            run("/usr/bin/cmp", source, item)
        if phase == 1:
            run("/bin/rm", item)
            run("/bin/rmdir", folder)
        if phase == 2:
            run("/bin/test", "!", "-e", folder)
    finally:
        if mounted(point):
            run("/sbin/umount", point)
        if proc.wait(timeout=15) or mounted(point):
            raise RuntimeError("unclean worker exit")


def test(fs):
    # No automatic recursive removal, even if a mount or unmount fails.
    root = Path(tempfile.mkdtemp(dir="/private/tmp"))
    print(f"Testing {fs} in {root}", flush=True)
    source = root / "payload"
    source.write_bytes(os.urandom(1048579))
    volume = root / "volume"
    with volume.open("xb") as file:
        file.truncate(64 * 1024 * 1024)
    if fs == "ntfs":
        run(base / "test-tools/mkntfs", "-FQ", volume)
    else:
        run(base / "test-tools/mke2fs", "-q", "-F", "-t", "ext4", volume)
    for phase in range(3):
        exercise(volume, root / "mount", source, phase)
        if fs == "ntfs":
            run(base / "test-tools/ntfsfix", "-n", volume)
        else:
            run(base / "test-tools/e2fsck", "-fn", volume)
    if fs == "ext4":
        with volume.open("r+b") as file:
            file.seek(1082)
            file.write(b"\0")
        if sp.run([base / "test-drive", volume, root / "mount"], cwd=workers, timeout=5).returncode != 3:
            raise RuntimeError("accepted dirty ext4")
    volume.unlink()
    source.unlink()
    root.rmdir()
    print(f"{fs} passed", flush=True)


if __name__ == "__main__":
    if not os.getuid():
        raise SystemExit("Run without sudo")
    for name in ("ntfs", "ext4"):
        test(name)
