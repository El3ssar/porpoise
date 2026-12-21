"""Independent NTFS reader on Windows. No attachment, native mount or repair."""
import os
from pathlib import Path
import re
import subprocess
import sys

from check_handoff import PAYLOAD, digest, fixture, matching_name, require


def inspect(image, expected, reader, seed=False):
    require(re.fullmatch("[0-9a-f]{64}", expected) and digest(image) == expected)

    def read(*args):
        return subprocess.run([reader, *args], stdin=subprocess.DEVNULL, capture_output=True,
                              cwd=image.parent, timeout=60, check=True).stdout

    # Technical listing only. Never use image-supplied names as output paths.
    listing = read("l", "-tNTFS", "-slt", "-ba", "-sccUTF-8", image).decode("utf-8").replace("\r\n", "\n")
    members = {}
    for block in listing.strip("\n").split("\n\n"):
        fields = {}
        for line in block.splitlines():
            key, separator, value = line.partition(" = ")
            require(separator and key not in fields)
            fields[key] = value
        name = fields["Path"].replace("\\", "/")
        if name == "[SYSTEM]" or name.startswith("[SYSTEM]/"):
            continue
        require(name not in members and fields["Deleted"] == "-" and fields["Alternate Stream"] == "-")
        members[name] = fields
    if seed:
        # Windows can create volume identifiers even without a drive letter.
        # Inspect offline so protected directory ACLs cannot hide extra files.
        info = "System Volume Information"
        if members:
            require(members[info]["Folder"] == "+")
        for entry, fields in members.items():
            if entry == info:
                continue
            require(entry in {info + "/IndexerVolumeGuid", info + "/WPSettings.dat"})
            require(fields["Folder"] == "-" and 0 < int(fields["Size"]) <= 128)
            value = read("x", "-so", "-tNTFS", "-spd", image, entry.replace("/", os.sep))
            if entry.endswith("IndexerVolumeGuid"):
                require(re.fullmatch(r"\{?[0-9A-Fa-f-]{36}\}?\x00?", value.decode("utf-16-le")))
            else:
                require(len(value) == 12)
        require(digest(image) == expected)
        return
    name = matching_name(n[7:] for n in members if n.startswith("folder/"))
    target = "folder/" + name
    require(set(members) == {"folder", target} and members["folder"]["Folder"] == "+")
    require(members[target]["Folder"] == "-" and members[target]["Size"] == str(len(PAYLOAD)))
    require(read("x", "-so", "-tNTFS", "-spd", image, os.path.join("folder", name)) == PAYLOAD)
    require(digest(image) == expected)


if __name__ == "__main__":
    require(sys.platform == "win32" and os.getenv("RUNNER_ENVIRONMENT") == "github-hosted"
            and os.getenv("GITHUB_ACTIONS") == "true")
    root = Path(os.environ["RUNNER_TEMP"]).resolve()
    reader = Path(os.environ["ProgramFiles"]) / "7-Zip" / "7z.exe"
    inspect(fixture(root, "ntfs"), os.environ["IMAGE_DIGEST"], reader)
    print("Windows verified detached Mac NTFS bytes using 7-Zip. No native mount or release qualification.")
