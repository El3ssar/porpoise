#!/usr/bin/env python3
"""Exercise release metadata guards and rehearse versioning using local fixtures."""
import json
import os
import plistlib
import sys
import textwrap
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent


class ReleaseDryRunTests(unittest.TestCase):
    def google_metadata(self, config=None, **values):
        source = (ROOT / 'scripts/make-app.sh').read_text()
        start = source.index('GOOGLE_KEYS=$(')
        end = source.index('\n# Public Dropbox', start)
        script = source[start:end] + '\nprintf "%s" "$GOOGLE_KEYS"'
        with tempfile.TemporaryDirectory() as folder:
            if config is not None:
                (Path(folder) / '.google-oauth.json').write_text(config)
            # Only synthetic inputs, even if the caller has release credentials in the environment.
            env = {'PATH': os.environ['PATH'], **values}
            return subprocess.run(['/bin/bash', '-eu', '-c', script], cwd=folder, env=env, capture_output=True)

    def test_google_desktop_metadata(self):
        missing = self.google_metadata()
        self.assertEqual((missing.returncode, missing.stdout, missing.stderr), (0, b'', b''))
        config = json.dumps({'installed': {'client_id': 'example&desktop', 'client_secret': 'test<a&b>'}})
        for result, expected in [
            (self.google_metadata(config), {'GoogleDriveClientID': 'example&desktop', 'GoogleDriveClientSecret': 'test<a&b>'}),
            (self.google_metadata('{"installed":{"client_id":"test"}}'), {'GoogleDriveClientID': 'test'}),
            (self.google_metadata(config, PORPOISE_GOOGLE_CLIENT_ID='env'), {'GoogleDriveClientID': 'env'}),
            (self.google_metadata(PORPOISE_GOOGLE_CLIENT_ID='env', PORPOISE_GOOGLE_CLIENT_SECRET='fixture&only'),
             {'GoogleDriveClientID': 'env', 'GoogleDriveClientSecret': 'fixture&only'}),
        ]:
            self.assertEqual(result.returncode, 0)
            self.assertEqual(result.stderr, b'')
            self.assertEqual(plistlib.loads(b'<plist version="1.0"><dict>' + result.stdout + b'</dict></plist>'), expected)

    def test_google_rejects_non_desktop_or_invalid_metadata_without_disclosure(self):
        web = {'client_id': 'example', 'client_secret': 'never-print'}
        for config in [json.dumps({'web': web}), json.dumps({'installed': web, 'web': web}),
                       '{"installed": "never-print"}', '{"installed":{"client_id":" "}}',
                       '{"installed":{"client_id":"example","client_secret":123}}', 'malformed never-print']:
            result = self.google_metadata(config)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, b'')
            self.assertNotIn(b'never-print', result.stderr)

    def test_release_refuses_bundled_box_credentials(self):
        workflow = (ROOT / '.github/workflows/release.yml').read_text()
        self.assertNotIn('secrets.BOX_CLIENT', workflow)
        self.assertNotIn('PORPOISE_BOX_CLIENT', (ROOT / 'scripts/make-app.sh').read_text())
        guard = workflow.split("python3 -I - <<'PYTHON'\n", 1)[1].split('\n          PYTHON', 1)[0]
        with tempfile.TemporaryDirectory() as folder:
            info = Path(folder) / 'build/Porpoise.app/Contents/Info.plist'
            info.parent.mkdir(parents=True)
            for key in ('OneDriveClientID', 'BoxClientID', 'BoxClientSecret'):
                info.write_bytes(plistlib.dumps({key: 'fixture'}))
                check = subprocess.run([sys.executable, '-I', '-c', textwrap.dedent(guard)], cwd=folder, capture_output=True)
                self.assertEqual(check.returncode == 0, key == 'OneDriveClientID')
                if key.startswith('Box'):
                    self.assertIn(b'Box credentials must be configured locally', check.stderr)

    def test_existing_version_never_leaves_selected_branch_or_calls_github(self):
        workflow = (ROOT / '.github/workflows/release.yml').read_text()
        step = workflow.split('      - name: Work out the version\n', 1)[1].split('\n      #', 1)[0]
        script = step.split('        run: |\n', 1)[1]
        script = '\n'.join(line[10:] for line in script.splitlines())
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            def git(*args):
                return subprocess.check_output(['git', *args], cwd=root, text=True).strip()
            git('init', '-q')
            git('config', 'user.email', 'release-dry-run@example.invalid')
            git('config', 'user.name', 'Release dry run')
            git('commit', '--allow-empty', '-qm', 'Tagged version')
            git('tag', 'v0.0.0')
            git('switch', '-qc', 'dry-run-branch')
            git('commit', '--allow-empty', '-qm', 'Branch under review')
            head = git('rev-parse', 'HEAD')
            # Any GitHub access here is a failure: a dry run must avoid release lookup/publication.
            gh = root / 'gh'
            gh.write_text('#!/bin/sh\ntouch "$GH_CALLED"\nexit 99\n')
            gh.chmod(0o755)
            output = root / 'output'
            environment = dict(os.environ, INPUT_VERSION='0.0.0', DRY_RUN='true',
                               GITHUB_OUTPUT=str(output), GH_CALLED=str(root / 'called'),
                               PATH=str(root) + os.pathsep + os.environ['PATH'])
            subprocess.run(['/bin/bash', '-eu', '-c', script], cwd=root, env=environment, check=True)
            self.assertEqual(git('rev-parse', 'HEAD'), head)
            self.assertEqual(git('branch', '--show-current'), 'dry-run-branch')
            self.assertFalse((root / 'called').exists())
            self.assertEqual(output.read_text(), 'version=0.0.0\n')
        for name in ['Sign the update and write the feed', 'Publish the release']:
            step = workflow.split(f'      - name: {name}\n', 1)[1].split('\n      - name:', 1)[0]
            self.assertRegex(step, r'^        if: inputs\.dry_run != true\n')
        self.assertEqual(len(re.findall(r'      dry_run:\n', workflow)), 2)


if __name__ == '__main__':
    unittest.main()
