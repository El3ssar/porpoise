#!/usr/bin/env python3
"""Exercise filtered graph selection and restoration with a recording watchdog."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
FILTER = r'^(PorpoiseCoreTests\.RemoteParsingTests[./]|PorpoiseServicesTests\.AndroidBatchTests[./])'


class SelectedBuildTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        scripts = self.root / 'scripts'
        scripts.mkdir()
        for name in ['pr-test-scope.py', 'test-pr-selected.sh', 'check-test-completion.py']:
            shutil.copy2(HERE / name, scripts / name)
        self.watchdog = scripts / 'test-with-watchdog.sh'
        self.watchdog.write_text('''#!/bin/bash
[[ "$PORPOISE_REQUIRE_PR_SUITES" == 1 ]] || exit 17
cp Package.swift observed
printf '%s\\n' "$@" > arguments
if [[ "$INTERRUPT" == yes ]]; then kill -TERM "$PPID"; fi
exit "${EXIT_STATUS:-0}"
''')
        self.watchdog.chmod(0o755)
        self.manifest = self.root / 'Package.swift'
        shutil.copy2(HERE.parent / 'Package.swift', self.manifest)
        self.git('init', '-q')
        self.commit()

    def git(self, *args):
        return subprocess.check_output(['git', *args], cwd=self.root, text=True).strip()

    def commit(self):
        self.git('add', 'Package.swift')
        self.git('-c', 'user.name=CI', '-c', 'user.email=ci@example.invalid', 'commit', '-qm', 'fixture')

    def metadata(self):
        st = self.manifest.stat()
        return self.manifest.read_bytes(), st.st_mode, st.st_mtime_ns

    def invoke(self, pattern=FILTER, expected=0, **changes):
        env = dict(os.environ, GITHUB_ACTIONS='true', RUNNER_ENVIRONMENT='github-hosted',
                   RUNNER_OS='macOS', GITHUB_WORKSPACE=str(self.root), GITHUB_EVENT_NAME='pull_request',
                   PORPOISE_ROUTINE_REPLAY='', INTERRUPT='', EXIT_STATUS='0')
        env.update(changes)
        observed = self.root / 'observed'
        observed.unlink(missing_ok=True)
        before = self.metadata()
        result = subprocess.run(['bash', 'scripts/test-pr-selected.sh', pattern], cwd=self.root, env=env,
                                text=True, capture_output=True, timeout=15)
        self.assertEqual(self.metadata(), before)
        self.assertFalse(list(self.root.glob('.pr-tests.*')))
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        if observed.exists():
            self.assertEqual((self.root / 'arguments').read_text().splitlines(), ['--enable-code-coverage', '--filter', pattern])
            return observed.read_bytes()

    def test_strict_filter_keeps_whole_selected_targets_on_success_failure_and_interrupt(self):
        self.manifest.chmod(0o640)
        os.utime(self.manifest, ns=(1234567890123456789, 1234567890123456789))
        expected = self.manifest.read_bytes() + (
            b'\npackage.targets.removeAll { $0.type == .test && !["PorpoiseCoreTests", "PorpoiseServicesTests"].contains($0.name) }\n')
        self.assertEqual(self.invoke(), expected)
        self.assertEqual(self.invoke(EXIT_STATUS='7', expected=7), expected)
        self.assertEqual(self.invoke(INTERRUPT='yes', expected=143), expected)

    def test_replay_needs_explicit_opt_in(self):
        self.assertIsNone(self.invoke(expected=2, GITHUB_EVENT_NAME='workflow_dispatch'))
        observed = self.invoke(r'^(PorpoiseAppTests\.)', GITHUB_EVENT_NAME='workflow_dispatch', PORPOISE_ROUTINE_REPLAY='1')
        self.assertIn(b'!["PorpoiseAppTests"].contains', observed)

    def test_unsafe_context_refused(self):
        for env in [dict(GITHUB_ACTIONS=''), dict(GITHUB_EVENT_NAME='push'), dict(RUNNER_OS='Linux'),
                    dict(RUNNER_ENVIRONMENT='self-hosted'), dict(GITHUB_WORKSPACE='/tmp')]:
            self.assertIsNone(self.invoke(expected=2, **env))
        self.manifest.write_text('// uncommitted changes')
        self.assertIsNone(self.invoke(expected=1))

    def test_unknown_regex_graph_or_dependency_uses_intact_manifest(self):
        for pattern in ['one|two', r'^(PorpoiseAppTests\.|Unknown\.)', r'^(PorpoiseCoreTests\.Name.*)',
                        r'^(PorpoiseAppTests\.)|.*', r'^(PorpoiseCoreTests\.Name[./]|.*)']:
            self.assertEqual(self.invoke(pattern), self.manifest.read_bytes())
        self.manifest.write_text(self.manifest.read_text().replace('"Porpoise", "PorpoiseFileSystem",', '"PorpoiseServicesTests", "Porpoise", "PorpoiseFileSystem",'))
        self.commit()
        self.assertEqual(self.invoke(), self.manifest.read_bytes())
        # Simulate updating the scope hash without reviewing the test dependency.
        with (self.root / 'scripts/pr-test-scope.py').open('a') as script:
            script.write('\nPACKAGE_BLOB = ' + json.dumps(self.git('rev-parse', 'HEAD:Package.swift')) + '\n')
        self.assertEqual(self.invoke(), self.manifest.read_bytes())


if __name__ == '__main__':
    unittest.main()
