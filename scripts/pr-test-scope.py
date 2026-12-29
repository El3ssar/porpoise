#!/usr/bin/env python3
"""Conservative PR feedback selection. This is never evidence of a full coverage/release pass."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess

# Reviewed target graph in Package.swift. Any graph change requires full CI until reviewed here.
PACKAGE_BLOB = 'd9c652e29b011d30d7f9ca3efbac1a96137ea047'
TARGETS = {'PorpoiseCoreTests', 'PorpoiseFileSystemTests', 'PorpoiseHelperKitTests',
           'PorpoiseServicesTests', 'PorpoiseAppTests'}
DOWNSTREAM = {
    'PorpoiseCore': TARGETS,
    'PorpoiseHelperKit': TARGETS - {'PorpoiseCoreTests'},
    'PorpoiseFileSystem': {'PorpoiseFileSystemTests', 'PorpoiseServicesTests', 'PorpoiseAppTests'},
    'PorpoiseServices': {'PorpoiseServicesTests', 'PorpoiseAppTests'},
}
# Reviewed UI consumers: include integration/layout/accessibility checks, not filename similarity.
APP_GROUPS = {
    'Panels/InformationPanel.swift': ['InformationThumbnailTests', 'InformationPanelLayoutTests',
        'CodePreviewTests', 'PreviewPaneTests', 'SpacePreviewRemoteTests', 'MainThreadSweepTests',
        'KeyLoopTests', 'ViewMinorsTests', 'AppearanceLayoutTests'],
    # FoldersPanelTests.swift extends AppearanceLayoutTests.
    'Panels/FoldersPanel.swift': ['MainThreadSweepTests', 'AppearanceLayoutTests',
        'KeyLoopTests', 'SidebarTabsTests'],
    'FileOperations/TransferProgressView.swift': ['ActivityRowsTests', 'ActivityAppearanceTests',
        'AppearanceLayoutTests', 'ViewMinorsTests'],
    'FileOperations/SpeedHistoryView.swift': ['ActivityRowsTests', 'ActivityAppearanceTests',
        'AppearanceLayoutTests'],
    'FileOperations/ActivityRows.swift': ['ActivityRowsTests', 'ActivityAppearanceTests',
        'AppearanceLayoutTests', 'ViewMinorsTests'],
    'FileOperations/ActivityWindowController.swift': ['ActivityRowsTests', 'ActivityAppearanceTests',
        'AppearanceLayoutTests', 'ViewMinorsTests', 'SecondaryClickTests'],
}


# Keep the mapping explicit: a new file does not inherit approval just by
# appearing in one of these directories. Lists include interaction regressions.
for sources, suites in [
    ('Panels/PlacesPanel+Drawing Panels/PlacesPanel+Accessibility Panels/SidebarNavigator',
     'SidebarTabsTests ViewMinorsTests AppearanceLayoutTests KeyLoopTests AccessibilityTests'),
    ('Window/ToolbarView Window/ToolbarPresentation Dialogs/ToolbarCustomizationWindow',
     'ToolbarArrangementTests ToolbarCustomizationSheetTests ViewMenuToolbarTests QuietChromeTests KeyLoopTests'),
    ('Bars/StatusBarView Bars/MessageBar Bars/FlatButton Bars/ZoomGlyph Theme/CapacityBarView Theme/ThinProgressView',
     'ChromeKitTests UIFinishTests UIStateFixTests ViewMenuToolbarTests ProgressMotionTests'),
    ('Bars/FilterBar Bars/SearchBar Bars/SearchResultsHeader',
     'UIFinishTests SearchCompletionTests PaneSearchStateTests PaneSearchObserverTests KeyLoopTests'),
    ('Navigator/BreadcrumbView', 'BreadcrumbTargetsTests QuietChromeTests KeyLoopTests AccessibilityTests'),
    ('Theme/DesignStyle Theme/Materials Theme/Tokens Theme/Theme Theme/ThemedControls Theme/ThemedWindows',
     'DesignScaleTests DesignStyleTests DesignTokensTests NativeThemeTests ThemedWindowsTests AppearanceLayoutTests'),
    ('Theme/Motion', 'MotionTests ItemTransitionsTests ProgressMotionTests'),
    ('Theme/Icons Theme/BrandMarks', 'IconsSelectionTests NativeColourIconTests RemoteIconTests AirDropGlyphTests'),
    ('Dialogs/AppearancePage Dialogs/DesignThemeControls Dialogs/DesignThemeLibrary Dialogs/DesignThemePreview Dialogs/ThemePreviewButton',
     'DesignThemeLibraryTests SettingsWindowTests NativeThemeTests DesignStyleTests DesignTokensTests'),
    ('Dialogs/SettingsNavigation Dialogs/SettingsFormDocument Dialogs/SettingsWindow',
     'SettingsNavigationTests SettingsFormPatternTests SettingsWindowTests SettingsConsumerTests KeyLoopTests'),
    ('Dialogs/OnboardingControls Dialogs/OnboardingWindow', 'OnboardingTests DialogMetricsTests KeyLoopTests'),
    ('Dialogs/FormBuilder Dialogs/ClosureControls Dialogs/UtilityToolbar', 'DialogMetricsTests DialogMinorsTests KeyLoopTests'),
    ('Menus/MenuItems Menus/ZoomSliderMenuView', 'FileEditMenuTests ViewMenuToolbarTests HelpMenuTests PresetMenuTests UXQuickFixTests'),
    ('Views/AppsBackdrop Views/AppsGridView', 'UIFinishTests ViewMinorsTests ItemPresentationTests AccessibilityTests'),
    ('Views/ListStateView Views/DetailsHeaderView', 'ListStateLayoutTests ListStateTests AppearanceLayoutTests UXQuickFixTests'),
    ('Views/CodePreviewView Views/ColumnPreviewView Views/PreviewImageView',
     'PreviewPaneTests CodePreviewTests FolderPreviewCancellationTests SpacePreviewRemoteTests ColumnViewTests'),
]:
    for source in sources.split():
        APP_GROUPS[source + '.swift'] = suites.split()


def suites_for(target, names):
    return {(target, name) for name in names.split()}


ANDROID = suites_for('PorpoiseServicesTests',
    'ADBProviderTests AndroidBatchTests AndroidToolsCoverageTests ADBDownloadCoverageTests RemoteFSTests')
REMOTE = suites_for('PorpoiseServicesTests',
    'RemoteTransferTests RemoteTransferCoverageTests RemoteTransferProgressCountsTests RemoteTransferPerformanceTests '
    'TransferConflictParityTests TransferControlTests TransferStageJournalTests TransferRuleSafetyTests '
    'MoveGenerationSafetyTests ConditionalMoveGenerationSafetyTests SSHMoveGenerationSafetyTests')
PARSING = suites_for('PorpoiseCoreTests', 'RemoteParsingTests RemoteParsingEdgeCaseTests')
SPEED = (suites_for('PorpoiseCoreTests', 'TransferRateSmoothingTests TransferSpeedHistoryTests TransferStatusTests')
         | suites_for('PorpoiseAppTests', 'ActivityAppearanceTests ActivityRowsTests ProgressMotionTests'))
THEME = (suites_for('PorpoiseCoreTests', 'DesignThemeTests ThemeAuthoringTests AppearanceCoverageTests')
         | suites_for('PorpoiseAppTests', 'NativeThemeTests DesignThemeLibraryTests DesignStyleTests DesignTokensTests'))
LIBRARY_GROUPS = {
    'PorpoiseServices/Remote/ADBProvider.swift': ANDROID | REMOTE | PARSING,
    'PorpoiseServices/FileOperations/RemoteTransferJob+Android.swift': ANDROID | REMOTE | PARSING,
    'PorpoiseServices/FileOperations/RemoteTransferJob.swift': ANDROID | REMOTE | PARSING | suites_for(
        'PorpoiseServicesTests', 'CloudTransferIntegrationTests OneDriveTransferIntegrationTests RecoveryInterruptionTests'),
    'PorpoiseCore/TransferRate.swift': SPEED,
    'PorpoiseCore/TransferSpeedHistory.swift': SPEED,
    'PorpoiseCore/GlassDesign.swift': THEME,
    'PorpoiseCore/AppearanceTheme.swift': THEME,
}
# Several Swift test files contain more than one suite.
SUITE_FILES = {
    'AndroidToolsCoverageTests': 'RemoteToolsCoverageTests',
    'ADBDownloadCoverageTests': 'RemoteToolsCoverageTests',
    'RemoteParsingEdgeCaseTests': 'RemoteParsingTests',
    'ConditionalMoveGenerationSafetyTests': 'MoveGenerationSafetyTests',
    'SSHMoveGenerationSafetyTests': 'MoveGenerationSafetyTests',
    'PaneSearchObserverTests': 'PaneSearchStateTests',
}
REVIEWED = {('PorpoiseAppTests', suite) for group in APP_GROUPS.values() for suite in group}
REVIEWED.update(set().union(*LIBRARY_GROUPS.values()))


def documentation(path):
    if path in {'README.md', 'CONTRIBUTING.md', 'CHANGELOG.md'}:
        return True
    # Keep configuration, scripts, schemas and unexpected paths on the full path.
    return bool(re.fullmatch(r'docs/(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-]+\.md', path)
                or re.fullmatch(r'docs/site/(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-]+\.(?:html|css|xml|png|webp|ico)', path)
                or path == 'docs/site/robots.txt')


def git(*args):
    return subprocess.check_output(['git', *args], stderr=subprocess.PIPE, timeout=20)


def regular(revision, path):
    rows = git('--literal-pathspecs', 'ls-tree', '-z', revision, '--', path).split(b'\0')
    return len(rows) == 2 and rows[0].split(b' ', 1)[0] == b'100644'


def suite_file(target, suite):
    return f'Tests/{target}/{SUITE_FILES.get(suite, suite)}.swift'


def simple_suite(text, name):
    """Only permit a reviewed test file containing a single conventional suite.

    No guessing based on the filename alone. Reject other top-level declarations,
    helper types, conditionals and ambiguous delimiters rather than try to parse Swift.
    """
    header = re.compile(r'(?:(?:@MainActor|@Suite(?:\([^{}]*\))?)\s+)*(?:final )?(struct|class|extension) '
                        + re.escape(name) + r'\s*\{')
    depth = 0
    declared = False
    has_test = False
    for line in text.splitlines():
        if any(mark in line for mark in ('/*', '*/', '"""', '#"', '#if', '#else', '#endif', '#/')):
            return False
        code = re.sub(r'"(?:[^"\\]|\\.)*"|//.*', '', line).strip()
        if not code:
            continue
        if '"' in code or '/' in code:
            return False
        if depth == 0:
            if re.fullmatch(r'(?:@testable )?import \w+', code):
                continue
            match = header.fullmatch(code)
            if not match:
                return False
            declared |= match[1] != 'extension'
            depth = 1
        else:
            if depth == 1 and re.search(r'@Test\b', code):
                has_test = True
            for index, char in enumerate(code):
                if char == '{':
                    depth += 1
                elif char == '}':
                    depth -= 1
                    if depth == 0 and index != len(code) - 1:
                        return False
    return declared and depth == 0 and has_test


def select(base='HEAD^1', head='HEAD'):
    paths = []
    def full(reason):
        return dict(mode='full', filter='', reason=reason, paths=paths)
    try:
        head = git('rev-parse', '--verify', '--end-of-options', head + '^{commit}').decode().strip()
        base = git('rev-parse', '--verify', '--end-of-options', base + '^{commit}').decode().strip()
        parents = git('show', '-s', '--format=%P', head).decode().split()
        if len(parents) != 2 or parents[0] != base:
            return full('Expected the exact PR merge and its first parent')
        if any(git('rev-parse', f'{rev}:Package.swift').decode().strip() != PACKAGE_BLOB for rev in [base, head]):
            return full('Package graph differs from the reviewed target mapping')
        changes = git('diff', '--name-status', '-z', '--no-renames', base, head).decode('utf-8').split('\0')
        if changes[-1] != '' or len(changes) % 2 != 1:
            return full('Malformed changed-path evidence')
        pairs = list(zip(changes[0:-1:2], changes[1:-1:2]))
        paths.extend(path for _, path in pairs)
        if not paths:
            return full('No changed inputs to select')
        patterns = set()
        selected = set()
        for status, path in pairs:
            if status not in {'A', 'M'} or not regular(head, path):
                return full('Deletion, rename, symlink or unusual file change')
            if status == 'M' and not regular(base, path):
                return full('Changed file type')
            if documentation(path):
                continue
            parts = path.split('/')
            if len(parts) == 3 and parts[0] == 'Tests' and parts[1] in TARGETS and path.endswith('.swift'):
                target, name = parts[1], parts[2][:-6]
                # An edit removing a helper or a top-level test is ambiguous too.
                revisions = (head, base) if status == 'M' else (head,)
                if (target, name) in REVIEWED and all(
                        simple_suite(git('show', f'{rev}:{path}').decode(), name) for rev in revisions):
                    selected.add((target, name))
                elif target in {'PorpoiseCoreTests', 'PorpoiseServicesTests'}:
                    return full('Changed test target requires full discovery and resource isolation')
                else:
                    # Shared helpers or top-level tests may affect any suite in the target.
                    patterns.add(re.escape(target) + r'\.')
            elif len(parts) >= 3 and parts[0] == 'Sources' and path.endswith('.swift'):
                library = LIBRARY_GROUPS.get('/'.join(parts[1:]))
                if library:
                    selected.update(library)
                elif parts[1] in DOWNSTREAM:
                    return full('Library change needs downstream tests and isolated resource pass')
                elif parts[1] == 'Porpoise':
                    group = APP_GROUPS.get('/'.join(parts[2:]))
                    if group is None:
                        patterns.add(r'PorpoiseAppTests\.')
                    else:
                        selected.update(('PorpoiseAppTests', name) for name in group)
                else:
                    return full('Unmapped source target')
            else:
                return full('Build, resource, support, control or unknown input changed')
        if not patterns and not selected:
            return dict(mode='docs', filter='', reason='Documentation and website validation only', paths=paths)
        for target, name in sorted(selected):
            test = suite_file(target, name)
            if not regular(head, test) or not re.search(
                    rf'\b(?:struct|class)\s+{name}\b', git('show', f'{head}:{test}').decode()):
                return full('Reviewed test mapping changed')
            patterns.add(re.escape(target + '.' + name) + r'[./]')
        return dict(mode='filtered', filter='^(' + '|'.join(sorted(patterns)) + ')',
                    reason='Relevant suites for reviewed changed inputs; full checks run on main', paths=paths)
    except (OSError, ValueError, UnicodeError, subprocess.SubprocessError):
        return full('Unavailable or malformed Git evidence')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--base', default='HEAD^1')
    parser.add_argument('--head', default='HEAD')
    args = parser.parse_args()
    result = select(args.base, args.head)
    print(json.dumps(result, sort_keys=True))
    if os.environ.get('GITHUB_OUTPUT'):
        with Path(os.environ['GITHUB_OUTPUT']).open('a') as output:
            for name in ['mode', 'filter', 'reason']:
                output.write(f'{name}={result[name]}\n')


if __name__ == '__main__':
    main()
