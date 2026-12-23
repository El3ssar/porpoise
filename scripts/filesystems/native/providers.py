#!/usr/bin/env python3
"""Stage unmodified FSKit providers and source into a private, offline package root."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

VOL = "https://github.com/qsw745/volisle/releases/download/v0.9.28/"
EXT = "https://github.com/schnierk/ExtBridge/releases/download/v0.9.3/"
REV = "37d2012fb64c66d97a8f20c986a21c6bfaf05afe"
INPUTS = {
    "volisle.dmg": (VOL + "Volisle-0.9.28-universal.dmg",
                    "17ff420dc1d726b66c915bff815920f1617750f91d676652ac50395c5363a243"),
    "Volisle-0.9.28-source.tar.gz": (VOL + "Volisle-0.9.28-source.tar.gz",
                                    "8442bf7a6e10bc1797391e06ffa21f7d6c214f4705f8cfa41d222c90951d0035"),
    "ExtBridge.zip": (EXT + "ExtBridge-0.9.3.zip",
                      "53757fc1623aa3c2b0f84f38ce2080392ed79a8d950ff66ac03732d2e8e65142"),
    "ext.tar.gz": ("https://codeload.github.com/schnierk/ExtBridge/tar.gz/" + REV,
                   "671b6e687756ec3d8e03d8c12446d539995857d29a2357cafd055b3cefa72d99"),
}
PROVIDERS = {
    "Volisle": ("0.9.28", "6N5T3G6H33", "top.qisw.volisle", "filesystem",
                "fd180e43f450806157ca667c5b0c3ae00f836dc7", "8067d4f344a07d5df33587f89912e7c86e2a8c10"),
    "ExtBridge": ("0.9.3", "JQ2539H8ZH", "de.nexami.ExtBridge", "FSModule",
                  "9c4e465ace25a41abdd4b058b5894317abcf2faf", "ff7d15c9a6bd74c52ac8315ea7b3c985d9c63ff5"),
}


def require(ok):
    if not ok:
        raise ValueError("Driver package verification failed")


def verify(name, app):
    version, team, identifier, suffix, bundle, module = PROVIDERS[name]
    for path in app.rglob("*"):
        if path.is_symlink():
            require(not os.path.isabs(os.readlink(path)) and path.resolve(strict=True).is_relative_to(app.resolve()))
    plugin = app / "Contents/Extensions" / (name + "FS.appex")
    for item, identity, pin in [(app, identifier, bundle), (plugin, identifier + "." + suffix, module)]:
        info = plistlib.loads((item / "Contents/Info.plist").read_bytes())
        require(info["CFBundleShortVersionString"] == version and info["CFBundleIdentifier"] == identity)
        rule = f'anchor apple generic and identifier "{identity}" and certificate leaf[subject.OU] = "{team}"'
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", "--all-architectures",
                        "-R=" + rule, item], check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--arch", "arm64",
                        "-R=cdhash H\"" + pin + "\"", item], check=True)


def fetch(cache):
    cache.mkdir(mode=0o700)
    for name, (url, pin) in INPUTS.items():
        with urllib.request.urlopen(url, timeout=90) as response:
            require(response.geturl().startswith("https://"))
            data = response.read(64 << 20)
        require(hashlib.sha256(data).hexdigest() == pin)
        (cache / name).write_bytes(data)


def stage(cache, root):
    root.mkdir(mode=0o700)
    apps = root / "Applications/Porpoise Drivers"
    notices = root / "Library/Application Support/Porpoise/Driver Sources"
    apps.mkdir(parents=True)
    notices.mkdir(parents=True)
    with tempfile.TemporaryDirectory(dir=root.parent) as temp:
        work = Path(temp)
        for name, (_, pin) in INPUTS.items():
            src = cache / name
            require(stat.S_ISREG(src.lstat().st_mode) and src.stat().st_size <= 64 << 20)
            data = src.read_bytes()
            require(hashlib.sha256(data).hexdigest() == pin)
            (work / name).write_bytes(data)
        # No host mounts or execution of provider code. Preserve signed nested frameworks.
        subprocess.run(["7zz", "x", "-sns-", "-bd", "volisle.dmg", "盘屿 0.9.28/Volisle.app/*"],
                       cwd=work, check=True, stdout=subprocess.DEVNULL)
        subprocess.run(["/usr/bin/ditto", "-x", "-k", "ExtBridge.zip", "."], cwd=work, check=True)
        for name, parent in [("Volisle", work / "盘屿 0.9.28"), ("ExtBridge", work)]:
            dest = apps / (name + ".app")
            (parent / dest.name).rename(dest)
            verify(name, dest)
        resources = apps / "Volisle.app/Contents/Resources"
        manifest = json.loads((resources / "SourceProvenance.json").read_bytes())["files"]
        archive = "Volisle-0.9.28-source.tar.gz"
        with tarfile.open(work / archive) as source:
            records = {}
            for entry in source:
                if entry.isfile():
                    require(entry.name.startswith("Volisle/") and entry.name[8:] not in records)
                    records[entry.name[8:]] = hashlib.sha256(source.extractfile(entry).read()).hexdigest()
            require(records == {k: v["sha256"] for k, v in manifest.items()})
            for name in ("LICENSE", "LICENSE_SCOPE.md", "apps/extension/UPSTREAM.md"):
                (notices / ("Volisle-" + Path(name).name)).write_bytes(source.extractfile("Volisle/" + name).read())
        shutil.copyfile(resources / "Sparkle-LICENSE", notices / "Sparkle-LICENSE")
        shutil.copyfile(work / archive, notices / archive)
        shutil.copyfile(work / "ext.tar.gz", notices / "ExtBridge-0.9.3-source.tar.gz")
        with tarfile.open(work / "ext.tar.gz") as source:
            (notices / "ExtBridge-LICENSE").write_bytes(source.extractfile("ExtBridge-" + REV + "/LICENSE").read())
        (notices / "Origins.json").write_text(json.dumps(INPUTS, indent=2) + "\n")
        for path in notices.iterdir():
            path.chmod(0o644)


if __name__ == "__main__":
    require(os.geteuid() != 0 and sys.platform == "darwin" and len(sys.argv) in (3, 4))
    if sys.argv[1] == "fetch" and len(sys.argv) == 3:
        fetch(Path(sys.argv[2]))
    elif sys.argv[1] == "stage" and len(sys.argv) == 4:
        stage(Path(sys.argv[2]), Path(sys.argv[3]))
    else:
        sys.exit("Expected fetch CACHE or stage CACHE NEW_ROOT")
