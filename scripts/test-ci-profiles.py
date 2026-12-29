#!/usr/bin/env python3
"""Execute the required-check shell across fast/full failure combinations."""
import os
import json
import re
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parent.parent
CI = (ROOT / '.github/workflows/ci.yml').read_text()
RELEASE = (ROOT / '.github/workflows/release.yml').read_text()
ON_MERGE = (ROOT / '.github/workflows/release-on-merge.yml').read_text()


def step(workflow, name):
    return re.split(r'\n      - (?:name|id|uses):', workflow.split(f'      - name: {name}\n', 1)[1], maxsplit=1)[0]


class ProfileTests(unittest.TestCase):
    def aggregate(self, **changes):
        values = dict(INTEGRITY='success', TOOLING='success', PROFILE='full', PROOF='false', PROOF_STATUS='success', TESTS='success', FILENAME='success', STREAM='success',
                      SHIPPING='success', PERFORMANCE='success', UI='success')
        values.update(changes)
        script = textwrap.dedent(step(CI, 'Require every CI gate').split('        run: |\n', 1)[1])
        with tempfile.TemporaryDirectory() as folder:
            environment = dict(os.environ, **values, GITHUB_STEP_SUMMARY=str(Path(folder) / 'summary'))
            return subprocess.run(['bash', '-e', '-c', script], env=environment,
                                  capture_output=True, text=True).returncode

    def test_full_gate_requires_every_product_gate(self):
        self.assertEqual(self.aggregate(), 0)
        for key in ['INTEGRITY', 'TOOLING', 'TESTS', 'FILENAME', 'STREAM', 'SHIPPING', 'PERFORMANCE', 'UI', 'PROOF_STATUS']:
            for result in ['failure', 'cancelled', 'skipped', '']:
                with self.subTest(key=key, result=result):
                    self.assertNotEqual(self.aggregate(**{key: result}), 0)

    def test_fast_gate_requires_tests_and_explicitly_skipped_full_gates(self):
        fast = dict(PROFILE='filtered', STREAM='skipped', SHIPPING='skipped', PERFORMANCE='skipped', UI='skipped')
        self.assertEqual(self.aggregate(**fast), 0)
        for key in ['INTEGRITY', 'TOOLING', 'TESTS', 'FILENAME', 'PROOF_STATUS']:
            for result in ['failure', 'cancelled', 'skipped', '']:
                with self.subTest(key=key, result=result):
                    self.assertNotEqual(self.aggregate(**dict(fast, **{key: result})), 0)
        for key in ['STREAM', 'SHIPPING', 'PERFORMANCE', 'UI']:
            for result in ['failure', 'cancelled', 'success', '']:
                with self.subTest(key=key, result=result):
                    self.assertNotEqual(self.aggregate(**dict(fast, **{key: result})), 0)
        self.assertNotEqual(self.aggregate(PROFILE=''), 0)

    def test_optimized_checks_have_independent_required_jobs(self):
        aggregate = CI.split('  build-and-test:', 1)[1]
        dependencies = aggregate.split('needs: [', 1)[1].split(']', 1)[0].split(', ')
        for key in ['filename', 'stream']:
            job = key + '-scale'
            body = re.split(r'\n  [a-z-]+:', CI.split(f'\n  {job}:\n', 1)[1], 1)[0]
            self.assertIn(f'run: scripts/test-{job}.sh', body)
            self.assertIn("needs.proof.outputs.passed != 'true'", body)
            self.assertEqual("needs.proof.outputs.profile == 'full'" in body, key == 'stream')
            self.assertIn(job, dependencies)
            self.assertIn(key.upper() + ': ${{ needs.' + job + '.result }}', aggregate)
        self.assertIn('PORPOISE_STREAM_GATE=separate', step(CI, 'Tests'))

    def test_only_successful_proof_lookup_can_replace_checks(self):
        empty = dict(PROOF='true', TOOLING='skipped', TESTS='skipped', FILENAME='skipped', STREAM='skipped', SHIPPING='skipped', PERFORMANCE='skipped', UI='skipped')
        self.assertEqual(self.aggregate(**empty), 0)
        self.assertNotEqual(self.aggregate(**dict(empty, PROOF_STATUS='failure')), 0)

    def test_docs_and_reuse_require_exact_job_sets(self):
        skipped = {k: 'skipped' for k in ['TOOLING', 'TESTS', 'FILENAME', 'STREAM', 'SHIPPING', 'PERFORMANCE', 'UI']}
        for variant in [dict(PROFILE='docs'), dict(PROOF='true')]:
            values = dict(skipped, **variant)
            self.assertEqual(self.aggregate(**values), 0)
            for key in skipped:
                for status in ['success', 'failure', 'cancelled', '']:
                    self.assertNotEqual(self.aggregate(**dict(values, **{key: status})), 0)
            for key in ['PROOF_STATUS', 'INTEGRITY']:
                self.assertNotEqual(self.aggregate(**dict(values, **{key: 'failure'})), 0)
        self.assertNotEqual(self.aggregate(**skipped, PROFILE='docs', PROOF='true'), 0)
        self.assertNotEqual(self.aggregate(PROOF=''), 0)
        self.assertNotEqual(self.aggregate(PROOF='true'), 0)

    def test_timing_replay_can_only_select_filtered_on_matching_code(self):
        choose = step(CI, 'Select relevant PR tests; full validation on main')
        self.assertIn('[[ "$REPLAY" =~ ^[0-9a-f]{40}$ ]]', choose)
        self.assertIn('git merge-base --is-ancestor "$REPLAY" HEAD', choose)
        self.assertIn('git diff --exit-code --quiet "$REPLAY" HEAD -- Sources Tests', choose)
        self.assertIn("grep -qx 'mode=filtered'", choose)
        self.assertIn('scripts/test-pr-selected.sh "$TEST_FILTER"', step(CI, 'Tests'))
        self.assertNotIn('-fast', step(CI, 'Restore build cache'))

    def test_integrity_and_tooling_are_independent_required_jobs(self):
        self.assertIn('needs: [proof, integrity, tooling, tests,', CI)
        self.assertNotIn('needs:', CI.split('  integrity:\n', 1)[1].split('  tooling:\n', 1)[0])
        for name in ['integrity', 'tooling']:
            self.assertIn(name.upper() + ': ${{ needs.' + name + '.result }}', CI)
        for job in ['filename-scale', 'tooling', 'tests']:
            body = CI.split('  ' + job + ':\n', 1)[1].split('    runs-on:', 1)[0]
            self.assertIn("needs.proof.outputs.profile != 'docs'", body)

    def test_non_ui_suites_still_require_the_main_app_to_build(self):
        self.assertIn("steps.scope.outputs.mode == 'filtered' && !contains(steps.scope.outputs.filter, 'PorpoiseAppTests')", CI)
        self.assertIn("PORPOISE_SEPARATE_APP_BUILD: ${{ needs.proof.outputs.separate_app == 'true' && '1' || '0' }}", step(CI, 'Tests'))
        tooling = CI.split('  tooling:\n', 1)[1].split('  filename-scale:\n', 1)[0]
        build = step(tooling, 'Compile the main app in parallel with non-UI tests')
        self.assertIn("if: needs.proof.outputs.separate_app == 'true'", build)
        self.assertIn('--product Porpoise', build)
        self.assertNotIn('actions/cache/save', tooling)

    def test_fast_checks_cannot_attest_or_publish(self):
        for name in ['Attest the tested source tree', 'Retain trusted CI evidence']:
            self.assertIn("if: needs.proof.outputs.passed != 'true' && needs.proof.outputs.profile == 'full'", step(CI, name))
        self.assertIn("if: needs.proof.outputs.profile == 'full'", step(CI, 'Coverage of the logic layers'))
        guard = step(RELEASE, 'Require full CI before publication')
        self.assertIn("if: inputs.dry_run != true && steps.ci.outputs.passed != 'true'", guard)
        self.assertIn('exit 1', guard)
        self.assertLess(RELEASE.index('- name: Find trusted CI proof'), RELEASE.index('- name: Require full CI before publication'))
        self.assertLess(RELEASE.index('- name: Require full CI before publication'), RELEASE.index('- name: Import signing identity'))

    def test_failed_test_build_cannot_seed_a_later_link(self):
        cache = step(CI, 'Restore build cache')
        self.assertEqual(cache.count('-tests-verified'), 2)
        save = step(CI, 'Save successful test compiler state')
        self.assertIn("if: ${{ success() && needs.proof.outputs.profile == 'full' && steps.test-cache.outputs.cache-primary-key", save)
        self.assertIn('key: ${{ steps.test-cache.outputs.cache-primary-key }}', save)

    def test_every_normal_compiler_cache_checks_content(self):
        workflows = [CI, RELEASE, (ROOT / '.github/workflows/ui-acceptance.yml').read_text()]
        for workflow, jobs in zip(workflows, [3, 1, 1]):
            self.assertNotIn('git-restore-mtime-action', workflow)
            self.assertNotIn('spm-v2-', workflow)
            # The parallel app compile reads the full test cache without writing it.
            self.assertEqual(workflow.count('cache-source-times.py restore'), jobs + int(workflow == CI))
            self.assertEqual(workflow.count('cache-source-times.py save'), jobs)
            # Every .build restore must verify sources immediately after its cache settings.
            for block in workflow.split('          restore-keys: spm-v3-')[1:]:
                self.assertTrue(block.split('\n', 1)[1].startswith('      - name: Restore content-checked source timestamps\n'))

    def test_full_attestation_checkout_keeps_merge_parents(self):
        aggregate = CI.split('  build-and-test:\n', 1)[1].split('  release-benchmark:\n', 1)[0]
        checkout = aggregate.split('      - uses: actions/checkout@', 1)[1].split('      - name:', 1)[0]
        self.assertIn('fetch-depth: 2', checkout)


class ReleaseWaitTests(unittest.TestCase):
    def run_wait(self, delayed=False, watch_status=0, missing=False, api_error=False):
        script = textwrap.dedent(step(ON_MERGE, 'Wait for full main CI before releasing').split('        run: |\n', 1)[1])
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            gh = root / 'gh'
            gh.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
path = pathlib.Path(os.environ['CALLS'])
calls = json.loads(path.read_text()) if path.exists() else []
calls.append(sys.argv[1:])
path.write_text(json.dumps(calls))
if sys.argv[2] == 'watch':
    sys.exit(int(os.environ['WATCH_STATUS']))
if os.environ['API_ERROR'] == '1':
    sys.exit(1)
if os.environ['MISSING'] != '1' and (os.environ['DELAYED'] != '1' or len(calls) > 1):
    print('1234')
''')
            gh.chmod(0o755)
            sleep = root / 'sleep'
            sleep.write_text('#!/bin/sh\nexit 0\n')
            sleep.chmod(0o755)
            environment = dict(os.environ, COMMIT='a' * 40, CALLS=str(root / 'calls'),
                               WATCH_STATUS=str(watch_status), DELAYED=str(int(delayed)),
                               MISSING=str(int(missing)), API_ERROR=str(int(api_error)),
                               PATH=str(root) + os.pathsep + os.environ['PATH'])
            process = subprocess.run(['bash', '-e', '-c', script], env=environment,
                                     capture_output=True, text=True, timeout=10)
            calls = json.loads((root / 'calls').read_text())
            for call in calls:
                if call[1] == 'list':
                    self.assertIn('--branch', call)
                    self.assertEqual(call[call.index('--branch') + 1], 'main')
                    self.assertEqual(call[call.index('--event') + 1], 'push')
                    self.assertEqual(call[call.index('--commit') + 1], 'a' * 40)
            return process.returncode, calls

    def test_waits_for_creation_then_requires_success(self):
        status, calls = self.run_wait(delayed=True)
        self.assertEqual(status, 0)
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[-1], ['run', 'watch', '1234', '--interval', '30', '--exit-status'])

    def test_failed_full_ci_stops_labelled_release(self):
        self.assertNotEqual(self.run_wait(watch_status=1)[0], 0)

    def test_missing_run_is_bounded_and_api_errors_fail(self):
        status, calls = self.run_wait(missing=True)
        self.assertNotEqual(status, 0)
        self.assertEqual(len(calls), 12)
        status, calls = self.run_wait(api_error=True)
        self.assertNotEqual(status, 0)
        self.assertEqual(len(calls), 1)


if __name__ == '__main__':
    unittest.main()
