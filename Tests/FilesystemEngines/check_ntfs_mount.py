"""Compile the standalone policy and run generated-data checks. No devices or mounts."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
ENGINE = ROOT / "scripts" / "filesystems"


def main():
    if sys.platform not in ("darwin", "linux"):
        raise SystemExit("Use macOS or Linux for the POSIX decoder")
    with tempfile.TemporaryDirectory() as work:
        library = Path(work) / ("policy.dylib" if sys.platform == "darwin" else "policy.so")
        flags = ["-dynamiclib"] if sys.platform == "darwin" else ["-shared", "-fPIC"]
        subprocess.run(["cc", "-Wall", "-Werror", *flags, ENGINE / "ntfs-policy.c",
                        ENGINE / "ntfs-diagnose.c", ENGINE / "ntfs-mount.c", "-o", library], check=True)
        probe = Path(work) / "commit-probe"
        subprocess.run(["cc", "-Wall", "-Werror", Path(__file__).with_name("ntfs_commit_probe.c"),
                        ENGINE / "ntfs-policy.c", ENGINE / "ntfs-diagnose.c", "-o", probe], check=True)
        subprocess.run([probe, Path(work) / "private"], check=True)
        for suite in ("ntfs_policy_tests.py", "ntfs_mount_tests.py", "ntfs_lab_tests.py"):
            subprocess.run([sys.executable, "-B", "-m", "unittest", "discover",
                            "-s", str(Path(__file__).resolve().parent), "-p", suite],
                           env=dict(os.environ, M7_POLICY_LIBRARY=str(library)), check=True)
    print("Synthetic NTFS checks only. No driver qualification.")


if __name__ == "__main__":
    main()
