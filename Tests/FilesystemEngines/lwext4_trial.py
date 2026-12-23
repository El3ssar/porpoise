"""Reproducible candidate assessment on disposable files. Never qualifies a driver."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import statistics
import subprocess as sp
import tempfile
import time

from check_handoff import PAYLOAD, SIZE, require

HERE = Path(__file__).resolve().parent
ARCHIVE = HERE.parents[1] / "build/filesystems/cache/lwext4.tgz"
# gkostka/lwext4 b2d8fe025940cf4091fc40334aedd64d56034cdc
PIN = "d6b059a647cdaf3b44ff3c02f259969864c0452406dc8f2de55a0041c6cfd52e"
FEATURES = "none,has_journal,extent,filetype,metadata_csum,64bit,flex_bg,sparse_super,large_file,huge_file,dir_nlink,extra_isize"


def run(*args, expected=0):
    fd = os.open("fixture", os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK) if args[0] == "./trial" else sp.DEVNULL
    try:
        result = sp.run(args, stdin=fd, capture_output=True, timeout=60, env=dict(os.environ, LC_ALL="C"))
    finally:
        if fd != sp.DEVNULL:
            os.close(fd)
    if result.returncode != expected or (
        args[0] == "debugfs" and any(not line.startswith(b"debugfs ") for line in result.stderr.splitlines())
    ):
        raise RuntimeError(f"{args[0]} returned {result.returncode}: {result.stderr[:300]!r}")
    return result.stdout


def inspect(replacing):
    run("e2fsck", "-fn", "fixture")
    rows = run("debugfs", "-R", "ls -p /", "fixture").splitlines()
    files = [r.split(b"/")[5] for r in rows if r and int(r.split(b"/")[1]) != 0]
    files = [name for name in files if name not in (b".", b"..", b"lost+found")]
    if replacing:
        require(b"saved" in files)
        saved = run("debugfs", "-R", "cat /saved", "fixture")
        if saved == b"previous":
            files.remove(b"saved")
        else:
            require(saved == PAYLOAD and files == [b"saved"])
    require(files in ([], [b"first"], [b"saved"]))
    if not files:
        return 0
    data = run("debugfs", "-R", "cat /" + files[0].decode(), "fixture")
    if files == [b"first"] and not data:
        return 1
    require(data == PAYLOAD)
    return 2 if files == [b"first"] else 3


def trial(profile, block_size):
    label = f"{profile}-{block_size}"
    seed = Path("seed-" + label)
    with seed.open("xb") as stream:
        stream.truncate(SIZE)
    options = [] if profile == "default" else ["-O", FEATURES + (",metadata_csum_seed" if profile == "seeded" else "")]
    run("mke2fs", "-q", "-F", "-t", "ext4", "-I", "256", "-b", str(block_size), *options, seed)
    if profile == "seeded":
        run("tune2fs", "-U", "random", seed)
        raw = seed.read_bytes()
        require(int.from_bytes(raw[1120:1124], "little") & 0x2000)
    check_sequence(seed, label, False)
    run("debugfs", "-w", "-R", "write prior /saved", seed)
    require(run("debugfs", "-R", "cat /saved", seed) == b"previous")
    check_sequence(seed, label, True)


def check_sequence(seed, profile, replacing):
    fixture = Path("fixture")
    timings = []
    trace = None
    for _ in range(5):
        shutil.copyfile(seed, fixture)
        start = time.monotonic()
        writes, descriptors, commits, *boundaries = map(int, run("./trial", "0").split())
        observed = (writes, *boundaries)
        require(trace is None or trace == observed)
        trace = observed
        timings.append(time.monotonic() - start)
        require(0 < writes <= 1024 and descriptors == commits == 3 and inspect(replacing) == 3)
    states = []
    for cut in range(1, writes + 1):
        shutil.copyfile(seed, fixture)
        count, expected, *seen = map(int, run("./trial", str(cut), expected=73).split())
        require(count == cut and expected == sum(cut >= boundary for boundary in boundaries))
        require(seen == [b if b <= cut else 0 for b in boundaries])
        fixture.rename("interrupted")
        shutil.copyfile("interrupted", fixture)
        replay_writes = int(run("./trial", "-1").split()[0])
        require(0 <= replay_writes <= 32)
        states.append(inspect(replacing))
        if states[-1] != expected:
            raise RuntimeError(f"Candidate replay at {cut} of {boundaries}: expected {expected}, got {states[-1]}")
        if cut in boundaries:
            require(replay_writes > 0)
            for stop in range(1, replay_writes + 1):
                shutil.copyfile("interrupted", fixture)
                report = run("./trial", str(-stop - 1), expected=73)
                require(int(report.split()[0]) == stop)
                shutil.copyfile(fixture, "replay-cut")
                run("./trial", "-1")
                require(inspect(replacing) == expected)
                Path("replay-cut").replace(fixture)
                run("e2fsck", "-E", "journal_only", "-p", fixture)
                require(inspect(replacing) == expected)
        Path("interrupted").replace(fixture)
        run("e2fsck", "-E", "journal_only", "-p", fixture)
        if inspect(replacing) != expected:
            raise RuntimeError(f"Independent replay at {cut} of {boundaries}: expected {expected}")
    require(states == sorted(states) and set(states) == set(range(4)))
    with seed.open("rb") as stream:
        stream.seek(1024)
        sb = stream.read(1024)
    block = 1024 << int.from_bytes(sb[24:28], "little")
    first = int.from_bytes(sb[20:24], "little")
    per_group = int.from_bytes(sb[32:36], "little")
    groups = (SIZE // block - first + per_group - 1) // per_group
    stride = int.from_bytes(sb[254:256], "little")
    require(stride == 64 and 1 <= groups <= 8)
    checksum = (first + 1) * block + 30
    # Damage the superblock, first descriptor and last descriptor separately.
    for offset in sorted({2047, checksum, checksum + (groups - 1) * stride}):
        shutil.copyfile(seed, fixture)
        with fixture.open("r+b") as stream:
            stream.seek(offset)
            byte = stream.read(1)[0]
            stream.seek(offset)
            stream.write(bytes([byte ^ 1]))
        damaged = fixture.read_bytes()
    print(profile, "replace" if replacing else "create", writes, "write boundaries checked, median subprocess milliseconds",
          round(statistics.median(timings) * 1000, 2), flush=True)


def main():
    profiles = ("restricted", "default", "seeded")
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=profiles)
    selected = parser.parse_args().profile
    require(os.getuid() == os.geteuid() != 0)
    with tempfile.TemporaryDirectory() as work:
        previous = Path.cwd()
        try:
            os.chdir(work)
            shutil.copyfile(ARCHIVE, "source.tgz")
            require(hashlib.sha256(Path("source.tgz").read_bytes()).hexdigest() == PIN)
            run("tar", "-xf", "source.tgz", "--strip-components=1")
            run("patch", "-p1", "-i", HERE / "lwext4-seed.patch")
            run("cc", "-O2", "-DCONFIG_USE_DEFAULT_CFG=1", "-Iinclude",
                HERE / "lwext4_trial.c", *sorted(Path("src").glob("*.c")), "-o", "trial")
            require(sp.run(["./trial", "0"], stdin=sp.DEVNULL, timeout=5).returncode == 77)
            with Path("other").open("x+b") as other, Path("fixture").open("x+b") as target:
                other.truncate(SIZE)
                target.truncate(SIZE)
                require(sp.run(["./trial", "0"], stdin=other, timeout=5).returncode == 77)
                require(sp.run(["./trial", "invalid"], stdin=target, timeout=5).returncode == 77)
            Path("prior").write_bytes(b"previous")
            for profile in ((selected,) if selected else profiles):
                for block_size in (1024, 2048, 4096):
                    trial(profile, block_size)
        finally:
            os.chdir(previous)


if __name__ == "__main__":
    main()
