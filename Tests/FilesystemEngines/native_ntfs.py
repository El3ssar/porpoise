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
    require(len(partition) == SIZE and partition[3:11] == b"NTFS    "
            and struct.unpack_from("<HHI", partition, 24) == (17, 4, 2048)
            and partition[510:512] == b"\x55\xaa" and partition[:512] == partition[-512:])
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


if __name__ == "__main__":
    require(sys.platform == "win32" and len(sys.argv) == 1 and os.getenv("GITHUB_ACTIONS") == "true"
            and os.getenv("RUNNER_ENVIRONMENT") == "github-hosted" and os.getenv("RUNNER_OS") == "Windows")
    root = Path(os.environ["RUNNER_TEMP"]).resolve()
    image = root / "mounted" / "guest.ntfs"
    expected = os.environ["IMAGE_DIGEST"]
    require(digest(image) == expected)
    # On a failed detach, leave the fixture for VM teardown. Never delete
    # a container without verifying it is detached, including on timeout.
    work = Path(tempfile.mkdtemp(dir=root))
    vhd = work / "fixture.vhd"
    frame(image.read_bytes(), vhd)
    before = hashlib.sha256(vhd.read_bytes()).digest()
    script = Path(__file__).resolve().with_name("native_ntfs.ps1")
    command = ["pwsh", "-NoProfile", "-NonInteractive", "-File", script]
    try:
        subprocess.run(command, env=dict(os.environ, PAYLOAD_DIGEST=hashlib.sha256(PAYLOAD).hexdigest()),
                       cwd=work, check=True, timeout=160)
    finally:
        subprocess.run(command + ["-Cleanup"], cwd=work, check=True, timeout=35)
    require(hashlib.sha256(vhd.read_bytes()).digest() == before and digest(image) == expected)
    print("Windows NTFS read and CHKDSK passed. Detached image unchanged. No release qualification.")
