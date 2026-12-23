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

    def test_mount_listing(self):
        fn = SOURCE[SOURCE.index("disconnected()"):SOURCE.index("\ndisconnected\n")]
        for listing, expected in [('echo root', 0), ('return 1', 2), ('echo ""', 2),
                                  ('echo "disk (volisle, local)"', 2), ('echo "disk (extbridge, local)"', 2)]:
            script = 'set -eu\ndiskutil() { echo none; }\nmount() { ' + listing + '; }\n' + fn + '\ndisconnected'
            self.assertEqual(subprocess.run(["/bin/bash", "-c", script]).returncode, expected)


if __name__ == "__main__":
    unittest.main()
