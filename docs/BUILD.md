# Building Porpoise

You need macOS 15+ on Apple Silicon and Xcode 26 or newer. Command Line Tools alone can build and test package targets; release packaging and Shortcuts actions require full Xcode. Local app packaging with Command Line Tools skips Shortcuts metadata with a warning.

```bash
./scripts/make-app.sh             # builds build/Porpoise.app (the first run also builds the bundled FFmpeg)
./scripts/make-app.sh --install   # …and copies it to ~/Applications
./scripts/make-dmg.sh             # release disk image in build/
./scripts/test-with-watchdog.sh    # full test suite with bounded runtime and hang diagnostics
```

See [CONTRIBUTING.md](../CONTRIBUTING.md) for the project layout, the test bridge used to check the running app,
and how releases are made.


To reproduce archive listing's fixed 100,000-entry, 4 GB ZIP budget without allocating a 4 GB payload on disk:

```sh
python3 scripts/archive-benchmark-fixture.py /tmp/porpoise-100k-4gb.zip
swift run -c release -j 2 ArchiveBenchmark /tmp/porpoise-100k-4gb.zip
```

The fixture contains a valid stored zero-filled payload in a sparse file. The probe includes the first listing
and entry URL construction, checks that no files appeared in its isolated cache, and fails at two seconds.
