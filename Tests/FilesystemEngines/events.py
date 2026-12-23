"""Simulate repeated arrival, pause, eject, BSD name reuse and session changes."""
import os
from pathlib import Path
import select
import subprocess as sp
import tempfile
import time

from mount import base, mounted, run, workers
from virtual_drives import format_new, require, verify


def main():
    require(os.getuid(), "run without sudo")
    root = Path(tempfile.mkdtemp(dir="/private/tmp"))
    print(root, flush=True)
    for fs in ("ntfs", "ext4"):
        format_new(root / fs, fs)
    service = sp.Popen([base / "test-events", root], cwd=workers, stdin=sp.PIPE,
                       stdout=sp.PIPE, text=True)
    points = []

    def event(action, identity):
        service.stdin.write(f"{action} {identity}\n")
        service.stdin.flush()
        require(select.select([service.stdout], [], [], 5)[0], "event timeout")
        return int(service.stdout.readline())

    def connect(fs, identity):
        label = "NTFS" if fs == "ntfs" else "ext4"
        point = root / f"Porpoise-{label}-disk99s1-{identity:x}"
        points.append(point)
        pid = event(fs, identity)
        require(pid > 0 and event(fs, identity) == pid, "duplicate worker")
        run(base / "visible-volume", point)
        require(mounted(point), "missing mount")
        return point

    def wait_for(action, identity, expected):
        for _ in range(100):
            if event(action, identity) == expected:
                return
            time.sleep(.05)
        raise TimeoutError((action, identity, expected))

    try:
        marker = root / "paused"
        marker.touch()
        require(event("ntfs", 1) == -1, "paused service started worker")
        marker.unlink()
        nt = connect("ntfs", 1)
        marker.touch()
        require(event("ext4", 2) == -1, "pause ignored on second device")
        (nt / "original").write_bytes(b"first connection")
        marker.unlink()
        run("/sbin/umount", nt)
        # Reuse the name before the first worker has been reaped.
        ext = connect("ext4", 2)
        wait_for("tick", 1, 0)
        require(event("ntfs", 1) == 0, "ejected disk remounted")
        wait_for("gone", 1, -1)
        (ext / "sentinel").write_bytes(b"second disk")
        wait_for("logout", 2, 0)
        require(not mounted(ext), "logout left mount behind")
        wait_for("gone", 2, -1)
        nt = connect("ntfs", 3)
        require((nt / "original").read_bytes() == b"first connection", "lost data")
        run("/sbin/umount", nt)
        wait_for("gone", 3, -1)
        ext = connect("ext4", 4)
        require((ext / "sentinel").read_bytes() == b"second disk", "wrong disk")
        wait_for("gone", 4, -1)
        require(not mounted(ext), "disconnect left a mount behind")
    finally:
        for point in points:
            if mounted(point):
                run("/sbin/umount", point)
        service.stdin.close()
        require(service.wait(timeout=5) == 0, "event harness failed")
    for fs in ("ntfs", "ext4"):
        verify(root / fs, fs)
        (root / fs).unlink()
    root.rmdir()
    print("Pause, duplicate events, eject, name reuse, reconnect, logout and disconnect passed")


if __name__ == "__main__":
    main()
