#!/usr/bin/env python3
"""Offline selector regressions: real Git merge graphs, no Swift build or app launch."""
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('scope', HERE / 'pr-test-scope.py')
scope = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scope)


class ScopeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.previous = Path.cwd()
        os.chdir(self.temp.name)
        self.addCleanup(self.cleanup)
        self.git('init', '-q')
        self.git('config', 'user.email', 'ci@example.invalid')
        self.git('config', 'user.name', 'CI fixture')
        Path('Package.swift').write_bytes((HERE.parent / 'Package.swift').read_bytes())
        self.write('Sources/Porpoise/Panels/InformationPanel.swift', 'initial')
        # Model the actual many-to-one relation between Swift suites and files.
        suites = {}
        for target, name in sorted(scope.REVIEWED):
            suites.setdefault(scope.suite_file(target, name), []).append(name)
        for path, names in suites.items():
            self.write(path, ''.join(f'struct {name} {{\n @Test func example() {{}}\n}}\n' for name in names))
        self.base = self.commit()
        self.branch = self.git('branch', '--show-current')
        self.git('checkout', '-qb', 'feature')

    def cleanup(self):
        os.chdir(self.previous)
        self.temp.cleanup()

    def git(self, *args):
        return subprocess.check_output(['git', *args], stderr=subprocess.PIPE).decode().strip()

    def write(self, name, text):
        path = Path(name)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def commit(self):
        self.git('add', '.')
        self.git('commit', '-qm', 'fixture')
        return self.git('rev-parse', 'HEAD')

    def merge(self):
        self.commit()
        self.git('checkout', '-q', self.branch)
        self.git('merge', '--no-ff', '-qm', 'tested merge', 'feature')
        return scope.select()

    def matches(self, result, target, suite='SomeTests'):
        return bool(re.search(result['filter'], f'{target}.{suite}/example()'))

    def test_package_contract_matches_repository(self):
        self.assertEqual(self.git('hash-object', 'Package.swift'), scope.PACKAGE_BLOB)

    def test_reviewed_paths_and_suites_exist_in_repository_not_only_fixtures(self):
        for source in scope.APP_GROUPS:
            self.assertTrue((HERE.parent / 'Sources/Porpoise' / source).is_file(), source)
        for source in scope.LIBRARY_GROUPS:
            self.assertTrue((HERE.parent / 'Sources' / source).is_file(), source)
        for target, name in scope.REVIEWED:
            text = (HERE.parent / scope.suite_file(target, name)).read_text()
            self.assertRegex(text, rf'\b(?:struct|class)\s+{name}\b')
            self.assertNotIn(name, {'BusyPoolTests', 'MemoryBudgetTests', 'ScannerStarvationTests',
                                   'StartupDeferralTests', 'DesktopEnvironmentTests', 'DropboxParityTests',
                                   'DriveSmallCopyTests', 'LocalIndexPolicyTests', 'StreamedTextTests'})

    def test_documentation_only_and_no_package_inputs(self):
        for path in ['README.md', 'CHANGELOG.md', 'CONTRIBUTING.md', 'docs/themes/README.md',
                     'docs/site/index.html', 'docs/site/install/index.html', 'docs/site/assets/site.css',
                     'docs/site/assets/shot.webp', 'docs/site/robots.txt', 'docs/site/sitemap.xml']:
            self.write(path, 'text')
        result = self.merge()
        self.assertEqual(result['mode'], 'docs')
        self.assertEqual(result['filter'], '')

    def test_android_patch_with_changelog_selects_integrations_and_new_batch_tests(self):
        self.write('CHANGELOG.md', 'Android')
        self.write('Sources/PorpoiseServices/FileOperations/RemoteTransferJob+Android.swift', 'Android')
        self.write('Sources/PorpoiseServices/FileOperations/RemoteTransferJob.swift', 'transfer')
        self.write('Sources/PorpoiseServices/Remote/ADBProvider.swift', 'adb')
        path = 'Tests/PorpoiseServicesTests/AndroidBatchTests.swift'
        self.write(path, 'import Testing\nstruct AndroidBatchTests {\n    @Test func copy() {}\n}\n')
        result = self.merge()
        self.assertEqual(result['mode'], 'filtered')
        for name in ['AndroidBatchTests', 'ADBProviderTests', 'AndroidToolsCoverageTests', 'ADBDownloadCoverageTests',
                     'RemoteTransferProgressCountsTests', 'CloudTransferIntegrationTests', 'TransferRuleSafetyTests',
                     'SSHMoveGenerationSafetyTests']:
            self.assertTrue(self.matches(result, 'PorpoiseServicesTests', name), name)
        self.assertTrue(self.matches(result, 'PorpoiseCoreTests', 'RemoteParsingEdgeCaseTests'))
        self.assertFalse(self.matches(result, 'PorpoiseServicesTests', 'BusyPoolTests'))
        self.assertFalse(self.matches(result, 'PorpoiseAppTests', 'AndroidBatchTests'))
        self.assertFalse(self.matches(result, 'PorpoiseServicesTests', 'AndroidBatchTestsSuffix'))

    def test_mixed_theme_and_reviewed_ui_changes_union_groups(self):
        self.write('Sources/PorpoiseCore/GlassDesign.swift', 'style')
        self.write('Sources/Porpoise/Window/ToolbarView.swift', 'layout')
        self.write('docs/site/index.html', 'screenshot')
        result = self.merge()
        self.assertEqual(result['mode'], 'filtered')
        self.assertTrue(self.matches(result, 'PorpoiseCoreTests', 'ThemeAuthoringTests'))
        self.assertTrue(self.matches(result, 'PorpoiseAppTests', 'ToolbarArrangementTests'))
        self.assertTrue(self.matches(result, 'PorpoiseAppTests', 'DesignStyleTests'))
        self.assertFalse(self.matches(result, 'PorpoiseAppTests', 'DesktopEnvironmentTests'))

    def test_reviewed_test_edits_are_limited_to_a_single_suite(self):
        suite = 'AndroidBatchTests'
        simple = 'struct AndroidBatchTests {\n @Test func check() { print("}") }\n}\n'
        self.assertTrue(scope.simple_suite(simple, suite))
        for extra in ['@Test func outside() {}', 'struct AnotherTests {}', 'func shared() {}',
                      'extension DifferentTests {}', '#if DEBUG\n@testable import Other\n#endif',
                      'struct Helper {}', '/* other */', 'extension AndroidBatchTests {']:
            with self.subTest(extra=extra):
                self.assertFalse(scope.simple_suite(simple + extra, suite))
        self.write(f'Tests/PorpoiseServicesTests/{suite}.swift', simple + '  @Test func outside() {}')
        self.assertEqual(self.merge()['mode'], 'full')

    def test_reviewed_test_only_runs_its_exact_suite(self):
        self.write('Tests/PorpoiseAppTests/ToolbarArrangementTests.swift',
                   '@MainActor @Suite struct ToolbarArrangementTests {\n @Test func a() {}\n}')
        result = self.merge()
        self.assertEqual(result['mode'], 'filtered')
        self.assertTrue(self.matches(result, 'PorpoiseAppTests', 'ToolbarArrangementTests'))
        self.assertFalse(self.matches(result, 'PorpoiseAppTests', 'DifferentTests'))

    def test_changed_test_selects_whole_target_including_helpers_and_top_level_tests(self):
        self.write('Tests/PorpoiseAppTests/UnrelatedFilename.swift',
                   '@Suite struct RealTests {}\n@Test func topLevel() {}\nfunc sharedHelper() {}')
        result = self.merge()
        self.assertEqual(result['mode'], 'filtered')
        for name in ['RealTests', 'OtherConsumerTests', 'topLevel']:
            self.assertTrue(self.matches(result, 'PorpoiseAppTests', name))
        self.assertFalse(self.matches(result, 'PorpoiseServicesTests'))

    def test_real_cloud_offline_top_level_test_and_helpers_require_full_target(self):
        text = (HERE.parent / 'Tests/PorpoiseServicesTests/CloudOfflineTests.swift').read_text()
        self.assertIn('func folderTotalsMatchAWalkPerFolder()', text)
        self.write('Tests/PorpoiseServicesTests/CloudOfflineTests.swift', text + '\n// changed top-level test')
        self.assertEqual(self.merge()['mode'], 'full')

    def test_test_helper_without_suite_still_selects_all_consumers_in_owning_target(self):
        self.write('Tests/PorpoiseAppTests/Helpers.swift', 'func sharedHelper() {}')
        result = self.merge()
        self.assertEqual(result['mode'], 'filtered')
        self.assertTrue(self.matches(result, 'PorpoiseAppTests', 'AnotherConsumerTests'))

    def test_source_targets_include_every_reviewed_downstream(self):
        for target, expected in scope.DOWNSTREAM.items():
            with self.subTest(target=target):
                self.git('reset', '--hard', self.base)
                self.write(f'Sources/{target}/Changed.swift', 'source')
                self.commit()
                self.git('checkout', '-q', self.branch)
                self.git('reset', '--hard', self.base)
                self.git('merge', '--no-ff', '-qm', 'tested merge', 'feature')
                result = scope.select()
                self.assertIn('PorpoiseServicesTests', expected)
                self.assertEqual(result['mode'], 'full')
                self.assertIn('isolated resource', result['reason'])
                self.git('checkout', '-q', 'feature')

    def test_reviewed_ui_change_includes_integration_suites(self):
        self.write('Sources/Porpoise/Panels/InformationPanel.swift', 'new UI')
        result = self.merge()
        self.assertEqual(result['mode'], 'filtered')
        for name in scope.APP_GROUPS['Panels/InformationPanel.swift']:
            self.assertTrue(self.matches(result, 'PorpoiseAppTests', name))
        self.assertFalse(self.matches(result, 'PorpoiseServicesTests'))

    def test_other_app_source_selects_entire_app_target_and_unions_changed_tests(self):
        self.write('Sources/Porpoise/Views/UnknownView.swift', 'new UI')
        self.write('Tests/PorpoiseFileSystemTests/Extra.swift', 'struct ExplicitTests {}')
        result = self.merge()
        self.assertTrue(self.matches(result, 'PorpoiseAppTests', 'AnyAppTest'))
        self.assertTrue(self.matches(result, 'PorpoiseFileSystemTests', 'ExplicitTests'))
        self.assertTrue(self.matches(result, 'PorpoiseFileSystemTests', 'OtherTests'))

    def test_unknown_build_support_and_controls_require_full_checks(self):
        for path in ['.github/workflows/ci.yml', 'scripts/pr-test-scope.py', 'Resources/icon.svg',
                     'Vendor/Library.swift', 'Tests/PorpoiseTestSupport/Waiting.swift',
                     'Tests/PorpoiseServicesTests/Fixtures/input.swift', 'Sources/PorpoiseCLI/main.swift',
                     'Sources/PorpoiseHelper/main.swift', 'docs/site/CNAME', 'docs/site/robots.js',
                     'docs/.github/hidden.md', 'docs/themes/theme-schema.json', 'Package.resolved']:
            with self.subTest(path=path):
                self.git('reset', '--hard', self.base)
                self.write('CHANGELOG.md', 'also documentation')
                self.write(path, 'changed')
                self.commit()
                self.git('checkout', '-q', self.branch)
                self.git('reset', '--hard', self.base)
                self.git('merge', '--no-ff', '-qm', 'tested merge', 'feature')
                self.assertEqual(scope.select()['mode'], 'full')
                self.git('checkout', '-q', 'feature')

    def test_resource_suites_always_require_isolated_full_pass(self):
        for name in ['BusyPoolTests', 'MemoryBudgetTests', 'ScannerStarvationTests']:
            with self.subTest(name=name):
                self.git('reset', '--hard', self.base)
                self.write(f'Tests/PorpoiseServicesTests/{name}.swift', f'struct {name} {{}}')
                self.commit()
                self.git('checkout', '-q', self.branch)
                self.git('reset', '--hard', self.base)
                self.git('merge', '--no-ff', '-qm', 'tested merge', 'feature')
                self.assertEqual(scope.select()['mode'], 'full')
                self.git('checkout', '-q', 'feature')

    def test_graph_change_requires_full_checks(self):
        Path('Package.swift').write_text('// changed graph')
        self.assertEqual(self.merge()['mode'], 'full')

    def test_delete_rename_symlink_and_mode_change_require_full_checks(self):
        path = Path('Sources/Porpoise/Panels/InformationPanel.swift')
        for operation in ['delete', 'rename', 'symlink', 'executable']:
            with self.subTest(operation=operation):
                self.git('reset', '--hard', self.base)
                if operation == 'delete': path.unlink()
                elif operation == 'rename': path.rename(path.with_name('Renamed.swift'))
                elif operation == 'symlink':
                    path.unlink()
                    path.symlink_to('../../../Package.swift')
                else: path.chmod(0o755)
                self.commit()
                self.git('checkout', '-q', self.branch)
                self.git('reset', '--hard', self.base)
                self.git('merge', '--no-ff', '-qm', 'tested merge', 'feature')
                self.assertEqual(scope.select()['mode'], 'full')
                self.git('checkout', '-q', 'feature')

    def test_core_test_changes_require_full_checks(self):
        self.write('Tests/PorpoiseCoreTests/NewTests.swift', 'struct NewTests {}')
        self.assertEqual(self.merge()['mode'], 'full')

    def test_missing_mapping_and_wrong_base_require_full_checks(self):
        self.write('Sources/Porpoise/Panels/InformationPanel.swift', 'new UI')
        self.write('Tests/PorpoiseAppTests/InformationThumbnailTests.swift', 'struct RenamedTests {}')
        result = self.merge()
        self.assertEqual(result['mode'], 'full')
        self.assertEqual(scope.select('HEAD^2')['mode'], 'full')
        self.assertEqual(scope.select('missing-ref')['mode'], 'full')
        self.assertEqual(scope.select(self.base, self.base)['mode'], 'full')

    def test_cli_outputs_reviewable_json_and_safe_github_values(self):
        self.write('Sources/Porpoise/Views/New.swift', 'UI')
        self.merge()
        output = Path('outputs').resolve()
        env = dict(os.environ, GITHUB_OUTPUT=str(output))
        value = subprocess.check_output([sys.executable, str(HERE / 'pr-test-scope.py')], env=env, text=True)
        result = json.loads(value)
        self.assertEqual(result['mode'], 'filtered')
        self.assertEqual(output.read_text().splitlines(), [f'{key}={result[key]}' for key in ['mode', 'filter', 'reason']])


if __name__ == '__main__':
    unittest.main()
