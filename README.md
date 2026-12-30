<p align="center"><img src="docs/site/assets/icon.png" width="104" height="104" alt=""></p>
<h1 align="center">Porpoise</h1>
<p align="center">A native macOS file manager with split panes and a terminal that follows your folders.</p>
<p align="center"><a href="https://github.com/El3ssar/porpoise/releases/latest/download/Porpoise.pkg"><strong>Download for Mac</strong></a> · <a href="https://porpoise.dev/install/">Installation guide</a> · <a href="https://porpoise.dev/">Website</a> · <a href="CHANGELOG.md">What’s new</a></p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/site/assets/shot-panes-dark.webp">
  <img src="docs/site/assets/shot-panes.webp" width="100%" alt="Porpoise showing the Japan and Prints folders side by side, with a terminal open in Japan">
</picture>

## Get started

**Apple silicon · macOS 15.4 or later · Free and open source**

Eject and disconnect external drives before installing or updating. Open **Porpoise.pkg** and approve the administrator prompt. Already installed? Choose **Porpoise → Check for Updates…**. See the [installation guide](https://porpoise.dev/install/) for Gatekeeper, permissions and removal.

The installer includes background services for NTFS and ext4. To use them, enable the file system extensions in **Porpoise Drive Setup** and grant removable volume access to **drive-service**. Supported drives can then mount read/write for other apps even when Porpoise is closed. **Keep backups and eject before unplugging.** A driver sync error can cause recent saves to be lost.

## Try it with your files

- **Compare two folders.** Press **F3** to split the window. Press **F4** to open a terminal in the active folder.
- **Collect files across tabs.** Open the Shelf with **F8**, gather items from different folders, then copy, move or share them together.
- **Find a file by name or text.** Search authorized locations, filter by type and size, or enable text indexing in **Settings → Advanced → Instant search**.
- **Preview before changing anything.** Press **Space** to inspect a file, compare two images or review a batch rename before applying it.
- **Connect to a server.** Browse SFTP, WebDAV and S3-compatible storage alongside local folders. Google Drive is in preview and may show an unverified-app warning. Dropbox has a connected-account limit.
- **Bring your own cloud registration.** The current development branch also supports [OneDrive](docs/onedrive/SETUP.md) and [Box](docs/box/SETUP.md) through **Settings → Accounts & Servers → Show Sign-in Configuration**.

[Explore the user guide](docs/USER-GUIDE.md) · [Keyboard shortcuts](docs/USER-GUIDE.md#keyboard-shortcuts)

## Classic and Glass

New installations start with Glass. Upgrading preserves your previous look. Switch designs in **Settings → Appearance → Design**, or import a community theme. You can edit and share a copy without rebuilding Porpoise.

![Glass in dark mode with photo thumbnails and the Information panel](docs/site/assets/shot-gallery.webp)

[Create a theme](docs/themes/README.md) · [JSON schema](docs/themes/porpoise-theme.schema.json) · [Examples](docs/themes/examples/)

## Contribute

[Build from source](docs/BUILD.md) · [Report a bug](https://github.com/El3ssar/porpoise/issues) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Privacy](https://porpoise.dev/privacy/)

Porpoise is an independent project inspired by [KDE Dolphin](https://apps.kde.org/dolphin/). It is licensed under [GPL-3.0-or-later](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md) for bundled components.
