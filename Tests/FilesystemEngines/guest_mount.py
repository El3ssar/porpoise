"""GitHub-hosted Mac VM only. Synthetic arrival, real unprivileged OS mount.

Never accepts a backing file, device, destination, worker or command as input.
Disposable VM teardown owns leftovers on failure. Never force or recursively clean up.
"""
from concurrent.futures import ThreadPoolExecutor
import errno
import fcntl
import os
from pathlib import Path
import plistlib
import random
import re
import select
import shutil
import stat
import subprocess as sp
import sys
import tempfile
import time

from check_handoff import NAME, PAYLOAD, check_export, digest, matching_name

BASE = Path(__file__).resolve().parents[2] / "build/filesystems"


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def guest():
    require(sys.platform == "darwin" and os.getuid() == os.geteuid() != 0
            and os.environ.get("GITHUB_ACTIONS") == "true"
            and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
            and os.environ.get("RUNNER_OS") == "macOS"
            and os.environ.get("RUNNER_ARCH") == "ARM64", "Requires disposable hosted Mac VM")
    model = sp.check_output(["/usr/sbin/sysctl", "-n", "hw.model"], timeout=5).strip()
    require(model.startswith(b"VirtualMac"), "Guest hardware identity unavailable")


def run(*args):
    sp.run(args, stdin=sp.DEVNULL, check=True, timeout=30, stdout=sp.DEVNULL)


def mounted(point):
    table = sp.check_output(["/sbin/mount"], timeout=5).decode()
    return any(f" on {point} (nfs," in row and "/darwinfuse." in row for row in table.splitlines())


def handoff(image, fs):
    detached = image.with_name(f"handoff-{fs}.img")
    image.rename(detached)
    check_export(detached, fs)
    expected = digest(detached)
    directory = Path(os.environ["RUNNER_TEMP"]).resolve() / "mounted"
    directory.mkdir(mode=0o700, exist_ok=True)
    info = directory.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid()
            and info.st_mode & 0o077 == 0, "Unsafe handoff directory")
    target = directory / f"guest.{fs}"
    with detached.open("rb") as source, target.open("xb") as output:
        shutil.copyfileobj(source, output)
    require(digest(target) == expected, "Detached image changed")
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print(f"digest={expected}", file=output)


def locking_probe(path):
    child = """import errno, fcntl, sys
with open(sys.argv[1], "r+b") as stream:
    try:
        fcntl.lockf(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        sys.exit(42 if exc.errno in (errno.EACCES, errno.EAGAIN) else 43)
"""
    def attempt():
        return sp.run([sys.executable, "-I", "-c", child, path], stdin=sp.DEVNULL, timeout=10).returncode

    with path.open("r+b") as stream:
        fcntl.lockf(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        blocked = attempt()
    available = attempt()
    require(blocked == 42 and available == 0, "Record lock contention or release failed")
    print("Guest record locking exclusive", blocked == 42, "released", available == 0, flush=True)


def metadata_probe(path, write):
    key, value = "org.porpoise.fixture", b"guest-metadata"
    if write:
        result = sp.run(["/usr/bin/xattr", "-ws", key, value.decode(), path], capture_output=True, timeout=10)
        require(result.returncode == 0, "Extended attribute save failed")
    result = sp.run(["/usr/bin/xattr", "-ps", key, path], capture_output=True, timeout=10)
    require(result.returncode == 0, "Missing extended attribute")
    require(result.stdout.rstrip(b"\n") == value, "Unexpected metadata value")
    print("Guest xattr", "save" if write else "reopen", "verified", flush=True)


def parallel_saves(folder, reopen):
    # Separate writers share the directory. Reconstruct expected bytes from a
    # fixed seed after reconnect, independent of the order of the saves.
    def writer(index):
        rng = random.Random(217 + index)
        target = folder / f"writer-{index}"
        temp = folder / f"pending-{index}"
        for _ in range(12):
            payload = rng.randbytes(rng.choice((1, 511, 4096, 8193, 65537)))
            if not reopen:
                with temp.open("xb") as stream:
                    require(stream.write(payload) == len(payload), "Short save")
                    stream.flush()
                    os.fsync(stream.fileno())
                temp.replace(target)
                require(target.read_bytes() == payload, "Concurrent replacement mismatch")
        if reopen:
            require(target.read_bytes() == payload, "Concurrent save changed after reconnect")
            target.unlink()

    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(writer, range(4)))
    print("Concurrent saves", "reopened" if reopen else "flushed", flush=True)


def exhaust_fixture(point, original):
    guest()
    require(mounted(point) and point.stat().st_dev != point.parent.stat().st_dev, "Missing guest volume")
    pending = point / "space-test"
    chunk = bytes(range(256)) * 4096
    stream = pending.open("xb", buffering=0)
    try:
        with stream:
            require(os.fstat(stream.fileno()).st_dev == point.stat().st_dev and mounted(point),
                    "Unexpected low-space destination")
            for _ in range(66):
                written = stream.write(chunk)
                require(written and written <= len(chunk), "Invalid write count")
                os.fsync(stream.fileno())
    except OSError as error:
        if error.errno != errno.ENOSPC:
            raise
    else:
        raise RuntimeError("64 MiB image did not report ENOSPC")
    require(mounted(point) and original.read_bytes() == PAYLOAD, "Existing data lost at capacity")
    pending.unlink()
    with pending.open("xb") as stream:
        stream.write(PAYLOAD)
        stream.flush()
        os.fsync(stream.fileno())
    require(pending.read_bytes() == PAYLOAD, "Retry after ENOSPC failed")
    pending.unlink()
    print("Guest ENOSPC, existing contents and retry verified", flush=True)


def interrupt_save(folder):
    # Abrupt client exit after flushing a partial replacement, before atomic rename.
    child = """import os
fd = os.open("unfinished", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
assert os.write(fd, b"partial") == 7
os.fsync(fd)
os._exit(73)
"""
    result = sp.run([sys.executable, "-I", "-c", child], cwd=folder, stdin=sp.DEVNULL, timeout=15)
    require(result.returncode == 73, "Interrupted save did not reach the flush")


def disk_arrival(root, image, fs, source):
    guest()
    # DiskImages owns the read-only representation. The observer waits for
    # a successful eject AND disappearance before opening the regular file.
    observer = sp.Popen([BASE / "guest-arrival", root, fs], cwd=BASE, stdin=sp.PIPE,
                        stdout=sp.PIPE, text=True, env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                        "RUNNER_ENVIRONMENT": os.environ["RUNNER_ENVIRONMENT"],
                        "GITHUB_ACTIONS": os.environ["GITHUB_ACTIONS"]})

    def receive():
        require(select.select([observer.stdout], [], [], 30)[0], "Disk Arbitration timeout")
        line = observer.stdout.readline().strip()
        require(line, "Disk Arbitration observer failed")
        return line

    point = None
    try:
        require(receive() == "ready", "Observer did not start")
        receipt = sp.check_output(["/usr/bin/hdiutil", "attach", "-nomount", "-readonly",
                                   "-imagekey", "diskimage-class=CRawDiskImage", "-plist", image],
                                  timeout=25, stdin=sp.DEVNULL)
        entities = plistlib.loads(receipt)["system-entities"]
        require(len(entities) == 1 and not entities[0].get("mount-point"), "Unexpected disk layout")
        device = entities[0]["dev-entry"]
        require(re.fullmatch(r"/dev/disk[0-9]+", device) and device == "/dev/" + receive(),
                "Arrival did not match the generated image")
        print(fs, "Disk Arbitration observed the attached image", flush=True)
        observer.stdin.write("Y")
        observer.stdin.flush()
        target = Path(receive())
        label = "NTFS" if fs == "ntfs" else "ext4"
        require(target.parent == root and re.fullmatch("Porpoise-" + label + "-guest-[0-9a-f]+", target.name),
                "Unexpected mount destination")
        for _ in range(150):
            require(observer.poll() is None, "Arrival worker exited")
            if mounted(target):
                break
            time.sleep(0.1)
        require(mounted(target), "Automatic image mount failed")
        point = target
        run(BASE / "visible-volume", point, source)
        saved = point / "Foundation document.bin"
        run("/usr/bin/cmp", source, saved)
        run("/bin/mv", saved, point / "renamed.bin")
        run("/bin/rm", point / "renamed.bin")
        run("/usr/bin/cmp", source, point / "folder" / matching_name(os.listdir(point / "folder")))
        run("/sbin/umount", point)
        require(not mounted(point), "Automatic volume remained mounted")
        point = None
        require(observer.wait(timeout=15) == 0, "Arrival worker did not exit cleanly")
        print(fs, "automatic virtual image handoff, client save and clean eject passed", flush=True)
    finally:
        observer.stdin.close()
        if point and mounted(point):
            sp.run(["/sbin/umount", point], timeout=15, check=False)
        try:
            status = observer.wait(timeout=10)
        except sp.TimeoutExpired:
            raise RuntimeError("Observer release unconfirmed. Leave cleanup to disposable VM teardown")
        if status:
            print("Guest handoff failed at observer exit", status, file=sys.stderr)


def exercise(fs):
    guest()
    seeded = fs == "windows"
    if seeded:
        fs = "ntfs"
    require(fs in ("ntfs", "ext4"), "Unknown format")
    root = Path(tempfile.mkdtemp(prefix="porpoise-guest-", dir="/private/tmp"))
    require(root.resolve() == root and root.stat().st_mode & 0o077 == 0, "Unsafe scratch directory")
    image = root / fs
    with image.open("xb") as file:
        if seeded:
            seed = Path(os.environ["RUNNER_TEMP"]).resolve() / "seed" / "seed.ntfs"
            require(digest(seed) == os.environ["SEED_DIGEST"], "Wrong Windows image")
            with seed.open("rb") as supplied:
                shutil.copyfileobj(supplied, file)
        else:
            file.truncate(64 * 1024 * 1024)
    if seeded:
        require(digest(image) == os.environ["SEED_DIGEST"], "Seed copy changed")
    elif fs == "ntfs":
        run(BASE / "test-tools/mkntfs", "-FQ", "-p", "2048", "-H", "4", "-S", "17", image)
    else:
        features = "none,has_journal,extent,filetype,metadata_csum,64bit,flex_bg,sparse_super,large_file,huge_file,dir_nlink,extra_isize"
        run(BASE / "test-tools/mke2fs", "-q", "-F", "-t", "ext4", "-O", features, "-I", "256", "-b", "4096", image)
    source = root / "pattern"
    source.write_bytes(PAYLOAD)
    service = sp.Popen([BASE / "guest-events", root], cwd=BASE, stdin=sp.PIPE, stdout=sp.PIPE, text=True,
                       env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_CTYPE": "en_US.UTF-8"})
    point = None

    def event(action, identity):
        service.stdin.write(f"{action} {identity}\n")
        service.stdin.flush()
        require(select.select([service.stdout], [], [], 10)[0], "Event timeout")
        return int(service.stdout.readline())

    try:
        for identity in (1, 2):
            info = image.lstat()
            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.getuid()
                    and info.st_size == 64 * 1024 * 1024, "Unexpected backing file")
            candidate = root / f"Porpoise-{'NTFS' if fs == 'ntfs' else 'ext4'}-disk99s1-{identity:x}"
            require(not os.path.lexists(candidate), "Occupied mount point")
            print(fs, "injecting attachment", identity, flush=True)
            pid = event(fs, identity)
            require(pid > 0 and event(fs, identity) == pid, "Expected exactly one worker")
            for _ in range(150):
                if mounted(candidate):
                    break
                require(event("tick", identity) == pid, "Worker exited during mount")
                time.sleep(0.1)
            require(mounted(candidate), "No matching DarwinFUSE mount")
            point = candidate
            print(fs, "macOS NFS mount present", flush=True)
            folder, saved = point / "folder", point / "Foundation document.bin"
            item = folder / NAME
            if identity == 1:
                if seeded:
                    original = set(os.listdir(point))
                    require(original <= {"System Volume Information"}, "Unexpected Windows seed files")
                run(BASE / "visible-volume", point, source)
                run("/bin/mkdir", folder)
                run("/bin/mv", saved, item)
                if fs == "ext4":
                    run("/bin/chmod", "0700", folder)
                    run("/bin/chmod", "0600", item)
                interrupt_save(folder)
                locking_probe(folder / "unfinished")
                metadata_probe(folder / "unfinished", True)
                parallel_saves(folder, False)
                if not seeded:
                    exhaust_fixture(point, item)
                run("/bin/cp", "-X", source, point / "temporary")
                run("/bin/rm", point / "temporary")
                require(not (point / "temporary").exists(), "Delete failed")
            else:
                run(BASE / "visible-volume", point)
                unfinished = folder / "unfinished"
                require(unfinished.read_bytes() == b"partial", "Interrupted write was lost")
                metadata_probe(unfinished, False)
                parallel_saves(folder, True)
                run("/bin/rm", unfinished)
                roots = {"folder", "lost+found"} if fs == "ext4" else {"folder"}
                if seeded:
                    roots.update(original)
                require(set(os.listdir(point)) == roots, "Unexpected volume contents")
                names = os.listdir(folder)
                require(len(names) == 1, "Unexpected folder contents")
                item = folder / matching_name(names)
            run("/usr/bin/cmp", source, item)
            with item.open("rb") as held:
                require(held.read() == PAYLOAD, "Payload mismatch")
                if identity == 1:
                    attempt = sp.run(["/sbin/umount", point], capture_output=True, timeout=15)
                    require(attempt.returncode != 0 and mounted(point), "Busy volume did not stay mounted")
                    held.seek(0)
                    require(held.read() == PAYLOAD, "Busy volume changed")
            require(mounted(point), "Lost mount before eject")
            run("/sbin/umount", point)
            require(not mounted(point), "Volume remained mounted")
            for _ in range(150):
                result = event("tick", identity)
                require(result in (0, pid), "Abnormal worker exit")
                if result == 0:
                    break
                time.sleep(0.1)
            else:
                raise TimeoutError("Worker did not exit after eject")
            require(event(fs, identity) == 0, "Ejected medium remounted before disconnect")
            require(event("gone", identity) == -1, "Disconnected medium still registered")
            print(fs, "visible, bytes verified, ejected", identity, flush=True)
            point = None
    finally:
        if point and mounted(point):
            sp.run(["/sbin/umount", point], timeout=15, check=False)
        service.stdin.close()
        require(service.wait(timeout=10) == 0, "Event service failed")
    if seeded or fs == "ext4":
        disk_arrival(root, image, fs, source)
    if fs == "ext4":
        run(BASE / "test-tools/e2fsck", "-fn", image)
    handoff(image, fs)
    print(fs, "guest mount and remount passed with simulated arrival. Not USB qualification.")


if __name__ == "__main__":
    require(len(sys.argv) == 2, "Expected fixture format")
    exercise(sys.argv[1])
