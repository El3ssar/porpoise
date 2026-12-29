"""Exercise the installer's ownership decision on temporary files without any system operations."""
from pathlib import Path
import hashlib
import subprocess
import tempfile
import unittest


SOURCE = (Path(__file__).resolve().parents[2] / "scripts/filesystems/native/lifecycle.sh").read_text()


class RemovalTests(unittest.TestCase):
    def test_ownership(self):
        # Only the read-only verification functions run. Exclude launchd and removal entirely.
        verify = SOURCE[SOURCE.index("keep_app=false"):SOURCE.index("stop() {")]
        branch = SOURCE.split("    remove-porpoise)")[1].split("        verify\n")[0]
        branch = branch[branch.index("        if [[ -L $app"):]
        script = """
set -euo pipefail
id=test
app=Applications/Porpoise.app
helper=helper
drivers=drivers
setup=setup
files=("$helper" "$app")
stat() { echo 0; }
codesign() { return 0; }
""" + (verify + branch).replace("cd / &&", "cd . &&") + '\nverify\necho "$keep_app"\n'
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            app = root / "Applications/Porpoise.app/Contents/main"
            service = root / "helper/drive-service"
            for item in (app, service):
                item.parent.mkdir(parents=True)
                item.write_bytes(b"original")
            (root / "helper/owner").write_text("test")
            (root / "helper/files.sha256").write_text("".join(
                f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.relative_to(root)}\n" for p in (app, service)))

            def check():
                return subprocess.run(["/bin/bash", "-c", script], cwd=root, capture_output=True, text=True)

            for value, expected in [(b"original", "false"), (b"replacement", "true"), (None, "true")]:
                if value is None:
                    app.unlink()
                else:
                    app.write_bytes(value)
                result = check()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip().splitlines()[-1], expected)
            service.write_bytes(b"changed")
            self.assertNotEqual(check().returncode, 0)

    def test_legacy_migration(self):
        verify = SOURCE[SOURCE.index("verify_legacy()"):SOURCE.index("stop_legacy()")]
        script = """
set -eu
legacy=app.porpoise.drives
old_job=job
old_tools=tools
stat() { echo 0; }
pgrep() { return "$worker"; }
pkgutil() {
    echo Library/LaunchDaemons/$legacy.plist
    echo Library/PrivilegedHelperTools/$legacy/drive-service
    return "$receipt_status"
}
worker=$1
receipt_status=$2
""" + verify + "\nverify_legacy"
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / "tools").mkdir()
            job = root / "job"
            job.write_bytes((Path(__file__).resolve().parents[2] / "scripts/filesystems/app.porpoise.drives.plist").read_bytes())

            def check(worker="1", receipt="0"):
                return subprocess.run(["/bin/bash", "-c", script, "test", worker, receipt], cwd=root).returncode

            self.assertEqual(check(), 0)
            self.assertEqual(check(worker="0"), 2)
            self.assertEqual(check(worker="2"), 2)
            self.assertEqual(check(receipt="1"), 7)
            job.write_bytes(b"other service")
            self.assertEqual(check(), 7)

    def test_setup_mode(self):
        # Exercise the actual pre/post branches without access to system jobs or applications.
        cases = SOURCE[SOURCE.index('case "${0##*/}" in'):SOURCE.index("    remove-porpoise)")]
        script = """
set -eu
upgrade=./upgrade
helper=./helper
setup=./setup
id=test
app=app
files=(app)
legacy_present() { return 1; }
pkgutil() { return 0; }
verify() { return "$verification"; }
stop() { :; }
stop_legacy() { :; }
retire_legacy() { :; }
installed() { [[ $0 == postinstall ]]; }
stat() { echo 501; }
launchctl() { if [[ $1 == asuser ]]; then echo "${@: -1}"; fi; }
""" + cases.replace('/Applications/', './') + "esac"
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / "helper").mkdir()
            def hook(name, verified=True):
                return subprocess.run(["/bin/bash", "-c", script, name, "", "", "/"],
                                      cwd=root, env={"verification": "0" if verified else "1"},
                                      text=True, capture_output=True)
            marker = root / "upgrade"
            marker.mkdir()
            self.assertEqual(hook("preinstall").returncode, 0)
            self.assertEqual(hook("postinstall").stdout.strip(), "--initialize-provider")
            (root / "helper/owner").touch()
            self.assertNotEqual(hook("preinstall", False).returncode, 0)
            self.assertFalse(marker.exists())
            self.assertEqual(hook("preinstall").returncode, 0)
            self.assertTrue(marker.exists())
            self.assertEqual(hook("preinstall").returncode, 0)
            self.assertEqual(hook("postinstall").stdout.strip(), "--upgrade")
            self.assertFalse(marker.exists())

    def test_mount_listing(self):
        fn = SOURCE[SOURCE.index("disconnected()"):SOURCE.index("\ndisconnected\n")]
        for listing, expected in [('echo root', 0), ('return 1', 2), ('echo ""', 2),
                                  ('echo "disk (volisle, local)"', 2), ('echo "disk (extbridge, local)"', 2)]:
            script = 'set -eu\ndiskutil() { echo none; }\nmount() { ' + listing + '; }\n' + fn + '\ndisconnected'
            self.assertEqual(subprocess.run(["/bin/bash", "-c", script]).returncode, expected)


if __name__ == "__main__":
    unittest.main()
