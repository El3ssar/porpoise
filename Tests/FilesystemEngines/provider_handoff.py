"""Generate two independent callback results without installing an extension."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from check_handoff import SIZE, check_export, digest, require
from guest_mount import BASE, guest


def exercise(work, root, kind, seed, expected):
    require(digest(seed) == expected)
    data = seed.read_bytes()
    require(len(data) == SIZE and hashlib.sha256(data).hexdigest() == expected)
    output = subprocess.run([work / (kind + "-trial"), "handoff"], cwd=work, input=data,
                            stdout=subprocess.PIPE, check=True, timeout=30).stdout
    require(len(output) == SIZE and output != data and digest(seed) == expected)
    if kind == "ntfs":
        require(output[:512] == data[:512] == output[-512:])
    image = work / ("handoff-" + kind + ".img")
    with image.open("xb") as stream:
        stream.write(output)
    check_export(image, kind)
    result = hashlib.sha256(output).hexdigest()
    require(digest(image) == result)
    target = root / "provider" / ("callback." + kind)
    with target.open("xb") as stream:
        stream.write(output)
    require(digest(target) == result)
    return result


def build(work):
    shutil.copyfile(BASE / "cache/ntfs.tgz", work / "ntfs.tgz")
    for archive, source in [
        ("v.tar.gz", "qsw745/volisle/tar.gz/52d33644db5d2e9d6c40ec05db6c0c4de6fc1482"),
        ("ext.tar.gz", "schnierk/ExtBridge/tar.gz/37d2012fb64c66d97a8f20c986a21c6bfaf05afe"),
    ]:
        subprocess.run(["curl", "--fail", "--silent", "--show-error", "--proto", "=https",
                        "--max-time", "75", "--retry", "2", "--output", archive,
                        "https://codeload.github.com/" + source], cwd=work, check=True, timeout=240)
    # The build script checks all three archive hashes before extracting anything.
    subprocess.run([Path(__file__).resolve().parent / "FSKitLab/provider-build.sh"],
                   cwd=work, check=True, timeout=180)


def generate(work, root):
    (root / "provider").mkdir(mode=0o700)
    seed = work / "seed.ext4"
    with seed.open("xb") as stream:
        stream.truncate(SIZE)
    features = "none,has_journal,extent,filetype,metadata_csum,64bit,flex_bg,sparse_super,large_file,huge_file,dir_nlink,extra_isize"
    subprocess.run([BASE / "test-tools/mke2fs", "-q", "-F", "-t", "ext4", "-O", features,
                    "-I", "256", "-b", "4096", seed], cwd=work, check=True, timeout=30)
    # Exercise the actual product parser before any driver modifies either seed.
    tests = Path(__file__).resolve().parent
    native = tests.parents[1] / "scripts/filesystems/native"
    checks = work / "native"
    checks.mkdir()
    windows = root / "seed/seed.ntfs"
    require(digest(windows) == os.environ["SEED_DIGEST"])
    subprocess.run(["bash", native / "build-screen.sh", BASE / "cache/ntfs.tgz"],
                   cwd=checks, check=True, timeout=150)
    subprocess.run(["python3", "-B", tests / "native_screen_test.py", checks / "screen", windows, seed],
                   cwd=checks, check=True, timeout=60)
    return {
        "ntfs": exercise(work, root, "ntfs", root / "seed/seed.ntfs", os.environ["SEED_DIGEST"]),
        "ext4": exercise(work, root, "ext4", seed, digest(seed)),
    }


if __name__ == "__main__":
    guest()
    root = Path(os.environ["RUNNER_TEMP"]).resolve()
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        work = Path(tmp)
        build(work)
        hashes = generate(work, root)
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        for kind, value in hashes.items():
            print(kind + "=" + value, file=out)
    print("Synthetic NTFS and ext4 callback images ready for independent checks. No FSKit mount.")
