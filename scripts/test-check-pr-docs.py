#!/usr/bin/env python3
"""Exercise the documentation gate against small, isolated source trees."""
import contextlib
import io
from pathlib import Path
import runpy
import tempfile
import unittest

check = runpy.run_path(str(Path(__file__).with_name('check-pr-docs.py')))['check']
PAGE = '<html><head><title>Site</title></head><body><main id="go"><h1>Hi</h1>{}</main></body></html>'


class DocsTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.site = self.root / 'docs/site'
        (self.site / 'guide').mkdir(parents=True)
        self.put('docs/site/CNAME', 'porpoise.dev')
        self.put('docs/site/sitemap.xml', '<urlset><url><loc>https://porpoise.dev/guide/</loc></url></urlset>')
        self.put('docs/site/index.html', PAGE.format('<a href="/guide/#go">Guide</a>'))
        self.put('docs/site/guide/index.html', PAGE.format('<img src="../shot.png?v=2" alt="">'))
        self.put('docs/site/shot.png', 'fixture')
        self.put('CHANGELOG.md', '# Changelog\n\n## 0.10.0\n\n## 0.9.9 — history\n')
        self.put('CONTRIBUTING.md', '```md\n[example](missing.md)\n```\n')
        self.put('README.md', '[site](https://porpoise.dev/guide/#go) [external](https://absent.invalid/)')

    def put(self, path, text):
        (self.root / path).write_text(text, encoding='utf-8')

    def test_links_resolve_without_network(self):
        with contextlib.redirect_stdout(io.StringIO()):
            check(self.root)

    def test_broken_site(self):
        for markup in [
            '<a href="/guide/#missing">Link</a>', '<div id="go"></div>',
            '<img src="shot.png">', '<source srcset="/shot.png 1x, /absent.png 2x">',
            '<meta property="og:image" content="https://porpoise.dev/missing.png">',
            '<script type="application/ld+json">{bad}</script>',
        ]:
            with self.subTest(markup=markup), self.assertRaises(ValueError):
                self.put('docs/site/index.html', PAGE.format(markup))
                check(self.root)

    def test_missing_local_file(self):
        for link in ['[missing](other.md)', '<img src="gone.png" alt="">',
                     '[source](https://github.com/El3ssar/porpoise/blob/main/missing)']:
            with self.subTest(link=link), self.assertRaisesRegex(ValueError, 'missing'):
                self.put('README.md', link)
                check(self.root)

    def test_nested_markdown_uses_its_own_directory(self):
        (self.root / 'docs/sub').mkdir()
        path = 'docs/sub/guide.md'
        self.put(path, '[root](../../README.md) <img src="../site/shot.png" alt=""> '
                       '<the production client ID> `[example](missing.md)`')
        with contextlib.redirect_stdout(io.StringIO()):
            check(self.root)
        for link in ['[missing](README.md)', '<img src="docs/site/shot.png" alt="">']:
            with self.subTest(link=link), self.assertRaisesRegex(ValueError, 'docs/sub/guide.md'):
                self.put(path, link)
                check(self.root)

    def test_missing_stylesheet_asset(self):
        self.put('docs/site/style.css', 'p { background: url(ghost.png); }')
        with self.assertRaisesRegex(ValueError, 'ghost.png'):
            check(self.root)

    def test_invalid_versions(self):
        for headings in ['## v1.2.3', '## 1.0.0\n## 1.0.0', '## 1.0.0\n## 1.0.1', '# Changelog']:
            with self.subTest(headings=headings), self.assertRaisesRegex(ValueError, 'changelog'):
                self.put('CHANGELOG.md', headings)
                check(self.root)


if __name__ == '__main__':
    unittest.main()
