"""Frame the exact guest partition in an MBR and fixed VHD for hosted Windows."""
import hashlib
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import uuid

from check_handoff import SIZE, PAYLOAD, digest, require

OFFSET = 2048 * 512
CAPACITY = 2048 * 4 * 17 * 512


def frame(partition, target):
    require(len(partition) == SIZE)
    if any(partition):
        require(partition[3:11] == b"NTFS    " and struct.unpack_from("<I", partition, 28)[0] == 2048
                and partition[510:512] == bytes([85, 170]) and partition[:512] == partition[-512:])
    mbr = bytearray(512)
    mbr[440:444] = os.urandom(4)
    struct.pack_into("<B3sB3sII", mbr, 446, 0, b"\xfe\xff\xff", 7, b"\xfe\xff\xff", 2048, SIZE // 512)
    mbr[510:] = b"\x55\xaa"
    footer = bytearray(512)
    struct.pack_into(">8sIIQI4sI4sQQHBBII16s", footer, 0,
                     b"conectix", 2, 0x10000, 0xffffffffffffffff, 0, b"prps", 0x10000,
                     b"Wi2k", CAPACITY, CAPACITY, 2048, 4, 17, 2, 0, uuid.uuid4().bytes)
    struct.pack_into(">I", footer, 64, ~sum(footer) & 0xffffffff)
    with target.open("xb") as stream:
        stream.write(mbr)
        stream.seek(OFFSET)
        stream.write(partition)
        stream.seek(CAPACITY)
        stream.write(footer)
    require(target.read_bytes()[OFFSET:OFFSET + SIZE] == partition)
    return int.from_bytes(mbr[440:444], "little")


def run_guest(work, mode, signature):
    script = Path(__file__).resolve().with_name("native_ntfs.ps1")
    command = ["pwsh", "-NoProfile", "-NonInteractive", "-File", script]
    try:
        subprocess.run(command + mode, env=dict(os.environ, SIGNATURE=str(signature),
                       PAYLOAD_DIGEST=hashlib.sha256(PAYLOAD).hexdigest()), cwd=work, check=True, timeout=160)
    finally:
        subprocess.run(command + ["-Cleanup"], cwd=work, check=True, timeout=35)



if __name__ == "__main__":
    require(sys.platform == "win32" and sys.argv[1:] in ([], ["seed"], ["memory"], ["provider"]) and os.getenv("GITHUB_ACTIONS") == "true"
            and os.getenv("RUNNER_ENVIRONMENT") == "github-hosted" and os.getenv("RUNNER_OS") == "Windows")
    root = Path(os.environ["RUNNER_TEMP"]).resolve()
    # Never attach a received image writable. Only create a new, empty VHD
    # locally in the producer VM. Read-only verification uses another wrapper.
    seed = sys.argv[1:] == ["seed"]
    if seed:
        directory = root / "seed"
        directory.mkdir()
        image = directory / "seed.ntfs"
        work = Path(tempfile.mkdtemp(dir=root))
        vhd = work / "fixture.vhd"
        signature = frame(bytes(SIZE), vhd)
        require(signature > 0)
        run_guest(work, ["-CreateBlank"], signature)
        raw = vhd.read_bytes()[OFFSET:OFFSET + SIZE]
        for path in (root, Path.home(), Path.cwd(), work):
            for encoding in ("utf-8", "utf-16-le"):
                require(str(path).encode(encoding) not in raw)
        with image.open("xb") as output:
            output.write(raw)
        expected = digest(image)
    elif sys.argv[1:] == ["provider"]:
        image = root / "provider" / "callback.ntfs"
        expected = os.environ["IMAGE_DIGEST"]
    else:
        image = root / "mounted" / ("memory.ntfs" if sys.argv[1:] == ["memory"] else "guest.ntfs")
        expected = os.environ["IMAGE_DIGEST"]
    require(digest(image) == expected)
    work = Path(tempfile.mkdtemp(dir=root))
    vhd = work / "fixture.vhd"
    signature = frame(image.read_bytes(), vhd)
    before = hashlib.sha256(vhd.read_bytes()).digest()
    run_guest(work, ["-Baseline"] if seed else [], signature)
    require(hashlib.sha256(vhd.read_bytes()).digest() == before and digest(image) == expected)
    if seed:
        from verify_ntfs_handoff import inspect
        inspect(image, expected, Path(os.environ["ProgramFiles"]) / "7-Zip" / "7z.exe", seed=True)
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            print("digest=" + expected, file=output)
    print("Windows NTFS read and CHKDSK passed. Detached image unchanged. No release qualification.")
