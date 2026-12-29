#!/usr/bin/env python3
"""Offline checks for the public website, release headings and repository entry points."""
from html.parser import HTMLParser
import json
from pathlib import Path
import re
import sys
from urllib.parse import unquote, urljoin, urlsplit
from xml.etree import ElementTree

ROOT = Path(__file__).resolve().parents[1]
SITE = Path('docs/site')
ORIGIN = 'https://porpoise.dev/'
MARKDOWN = ('README.md', 'CONTRIBUTING.md', 'CHANGELOG.md')


class Page(HTMLParser):
    def __init__(self, *, markdown=False):
        super().__init__()
        self.markdown = markdown
        self.tags = set()
        self.closed = set()
        self.ids = set()
        self.links = []
        self.structured = False
        self.title = ''

    def handle_starttag(self, tag, attrs):
        # Ignore Markdown prose placeholders such as <the production client ID>.
        if self.markdown and tag not in {'a', 'img', 'source', 'video', 'audio'}:
            return
        self.tags.add(tag)
        attrs = dict(attrs)
        if 'id' in attrs:
            if not attrs['id'] or attrs['id'] in self.ids:
                raise ValueError(f'empty or repeated id {attrs["id"]!r}')
            self.ids.add(attrs['id'])
        if tag == 'img' and 'alt' not in attrs:
            raise ValueError('image missing alt attribute')
        self.links.extend(attrs[key] or '' for key in ('href', 'src', 'poster') if key in attrs)
        candidates = attrs.get('srcset') or ''
        if candidates and 'data:' not in candidates:
            self.links.extend(part.split()[0] for part in candidates.split(',') if part.strip())
        if tag == 'meta' and (attrs.get('property') or attrs.get('name')) in {'og:image', 'twitter:image', 'og:url'}:
            self.links.append(attrs.get('content') or '')
        if tag == 'script':
            self.structured = attrs.get('type') == 'application/ld+json'

    def handle_data(self, data):
        if self.structured:
            record = json.loads(data)
            if isinstance(record, dict):
                self.links.extend(record[k] for k in ('url', 'image', 'screenshot') if isinstance(record.get(k), str))
        if self.lasttag == 'title' and 'title' not in self.closed:
            self.title += data

    def handle_endtag(self, tag):
        self.closed.add(tag)
        if tag == 'script':
            self.structured = False


def check(root):
    root = root.resolve()
    site = root / SITE
    pages, links = {}, []

    def read(path):
        if not path.resolve().is_relative_to(root):
            raise ValueError(f'{path.name} points outside the repository')
        return path.read_text(encoding='utf-8')

    if read(site / 'CNAME').strip() != urlsplit(ORIGIN).hostname:
        raise ValueError('CNAME disagrees with public site URL')
    if site.is_symlink() or any(path.is_symlink() for path in site.rglob('*')):
        raise ValueError('site must not contain symbolic links')
    for path in sorted(site.rglob('*.html')):
        page = Page()
        try:
            page.feed(read(path))
            page.close()
            missing = {'html', 'head', 'title', 'body', 'main', 'h1'} - (page.tags & page.closed)
            if missing or not page.title.strip():
                raise ValueError(f'missing page title or incomplete elements {sorted(missing)}')
        except ValueError as error:
            raise ValueError(f'{path.relative_to(root)}: {error}') from error
        pages[path] = page.ids
        links.extend((path, url) for url in page.links)
    if site / 'index.html' not in pages:
        raise ValueError('missing homepage')
    for path in sorted(site.rglob('*.css')):
        css = re.sub(r'/\*.*?\*/', '', read(path), flags=re.S)
        links.extend((path, url) for url in re.findall(r"""url\(\s*['"]?([^'")]+)""", css))
    sitemap = site / 'sitemap.xml'
    locations = ElementTree.fromstring(read(sitemap)).findall('.//{*}loc')
    if not locations:
        raise ValueError('empty sitemap')
    links.extend((sitemap, loc.text or '') for loc in locations)

    markdown = [root / name for name in MARKDOWN] + sorted((root / 'docs').rglob('*.md'))
    for path in markdown:
        text = read(path)
        # Ignore fenced code. Check ordinary inline Markdown links and embedded HTML.
        text = re.sub(r'^```[^\n]*\n.*?^```[ \t]*$', '', text, flags=re.M | re.S)
        if path == root / 'CHANGELOG.md':
            headings = re.findall(r'^## (.*)$', text, re.M)
            versions = []
            for heading in headings:
                # release.yml uses the first heading field after ##, allowing a subtitle.
                heading = heading.split(' ', 1)[0]
                if not re.fullmatch(r'\d+\.\d+\.\d+', heading):
                    raise ValueError(f'invalid changelog version {heading!r}')
                versions.append(tuple(map(int, heading.split('.'))))
            if not versions or versions != sorted(set(versions), reverse=True):
                raise ValueError('expected distinct changelog versions, newest first')
        # Inline code often contains URL template placeholders such as <item ID>.
        text = re.sub(r'`[^`\n]*`', '', text)
        page = Page(markdown=True)
        try:
            page.feed(text)
            page.close()
        except ValueError as error:
            raise ValueError(f'{path.relative_to(root)}: {error}') from error
        links.extend((path, url) for url in page.links + re.findall(r'\]\(([^\s)]+)', text))

    for source, url in links:
        if not url.strip():
            raise ValueError(f'{source.relative_to(root)}: empty link')
        if source.is_relative_to(site) and source.suffix != '.md':
            base = ORIGIN + source.relative_to(site).as_posix()
        else:
            base = 'https://repo.invalid/' + source.relative_to(root).as_posix()
        dest = urlsplit(urljoin(base, url.strip()))
        location = unquote(dest.path).lstrip('/')
        if dest.hostname == 'porpoise.dev':
            target = site / location
            if target.is_dir():
                target /= 'index.html'
        elif dest.hostname == 'repo.invalid':
            target = root / location
        elif dest.hostname == 'github.com' and re.match(r'El3ssar/porpoise/(blob|tree)/main/', location):
            target = root / location.split('/', 4)[4]
        else:
            continue  # External links are never fetched in CI.
        if not target.resolve().is_relative_to(site if dest.hostname == 'porpoise.dev' else root) or not target.exists():
            raise ValueError(f'{source.relative_to(root)}: missing or out-of-tree target {url!r}')
        if dest.fragment and target in pages and unquote(dest.fragment) not in pages[target]:
            raise ValueError(f'{source.relative_to(root)}: missing anchor {url!r}')
    print(f'Checked {len(pages)} site pages, {len(markdown)} Markdown files and changelog order.')


if __name__ == '__main__':
    try:
        check(ROOT)
    except (OSError, ValueError, ElementTree.ParseError) as error:
        sys.exit(f'Documentation check failed: {error}')
