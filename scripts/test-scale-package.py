#!/usr/bin/env python3
"""Exercise both optimized harnesses in disposable checkouts without invoking a compiler."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent


class ScaleCacheTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        scripts = self.root / 'scripts'
        scripts.mkdir()
        for name in ['scale-package.sh', 'cache-source-times.py', 'test-filename-scale.sh', 'test-stream-scale.sh']:
            shutil.copy2(HERE / name, scripts)
        for directory in ['Sources/PorpoiseCore', 'Sources/PorpoiseFileSystem', 'Sources/PorpoiseHelperKit',
                          'Sources/PorpoiseServices', 'Sources/CLibArchive', 'Tests/PorpoiseTestSupport']:
            (self.root / directory).mkdir(parents=True)
        for name in ['PorpoiseCoreTests/FilenameScaleTests', 'PorpoiseServicesTests/StreamedTextTests']:
            test = self.root / 'Tests' / (name + '.swift')
            test.parent.mkdir()
            test.touch()
        self.input = self.root / 'Sources/PorpoiseCore/example.swift'
        self.input.write_text('source')
        tool = scripts / 'swift'
        tool.write_text('''#!/bin/bash
set -eu
[[ "$1" == test && "$2" == --scratch-path && "$3" == "$GITHUB_WORKSPACE/.build-$KIND-scale" ]]
[[ "$4" == -c && "$5" == release && "$6" == --no-parallel && "$7" == --filter ]]
[[ ! -s results.log ]]
mkdir -p "$3"
cp -p Sources/PorpoiseCore/example.swift "$3/observed"
[[ "${NO_RESULTS:-}" != 1 ]] || exit 0
if [[ "$KIND" == filename ]]; then
    echo 'Test compareFlatScan() passed'
else
    echo 'Test generatedLogPastSigned32BitOffset(regex:) with 2 test cases passed'
    for b in true false; do echo "regex → $b to generatedLogPastSigned32BitOffset"; done
    echo 'Test unanchoredPatternsOnLongLines(length:) with 2 test cases passed'
    for n in 32768 1048576; do echo "length → $n to unanchoredPatternsOnLongLines"; done
fi
''')
        tool.chmod(0o755)
        subprocess.run(['git', 'init', '-q'], cwd=self.root, check=True)
        subprocess.run(['git', 'add', '.'], cwd=self.root, check=True)

    def invoke(self, kind, expected=True, **kwargs):
        env = dict(os.environ, PORPOISE_SCALE_CACHE='1', KIND=kind, GITHUB_ACTIONS='true',
                   GITHUB_WORKSPACE=str(self.root), PATH=str(self.root / 'scripts') + os.pathsep + os.environ['PATH'])
        env.update(kwargs)
        result = subprocess.run([f'scripts/test-{kind}-scale.sh'], cwd=self.root, env=env, capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode == 0, expected, result.stdout + result.stderr)

    def test_warm_build_still_requires_fresh_results_and_checks_content(self):
        for kind in ['filename', 'stream']:
            with self.subTest(kind=kind):
                build = self.root / f'.build-{kind}-scale'
                self.invoke(kind)
                self.assertFalse((self.root / f'.scale-package-{kind}').exists())
                stamp = (build / 'observed').stat().st_mtime_ns
                os.utime(self.input, ns=(1_600_000_000_000_000_000,) * 2)
                self.invoke(kind, False, NO_RESULTS='1')
                self.assertEqual((build / 'observed').stat().st_mtime_ns, stamp)
                self.input.write_text('changed ' + kind)
                os.utime(self.input, ns=(stamp, stamp))
                self.invoke(kind)
                self.assertNotEqual((build / 'observed').stat().st_mtime_ns, stamp)
                self.assertEqual((build / 'observed').read_bytes(), self.input.read_bytes())

    def test_refuses_unowned_workspace(self):
        self.invoke('filename', False, GITHUB_ACTIONS='false')
        existing = self.root / '.scale-package-filename'
        existing.mkdir()
        self.invoke('filename', False)
        self.assertTrue(existing.is_dir())


if __name__ == '__main__':
    unittest.main()
