<p align="center">
  <img src="website/favicon.svg" width="88" height="88" alt="Stow’s icon: a squirrel in silhouette">
</p>

<h1 align="center">Stow</h1>

<p align="center">
  Archives, opened with care.<br>
  A native Mac app that opens, edits and creates them.
</p>

<p align="center">
  <a href="https://github.com/Beastry/stow/releases/latest"><b>Download</b></a> &nbsp;·&nbsp;
  <a href="https://beastry.github.io/stow/">Website</a>
</p>

<p align="center">
  <sub>Free and open source, for macOS 26 or later</sub>
</p>

<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="website/assets/readme/browser-dark.webp">
  <img src="website/assets/readme/browser-light.webp" width="100%" alt="Stow’s window with the Photos folder of a ZIP archive: five pictures as thumbnails, two of them selected, details on the right, and Extract and Extract All at the bottom.">
</picture>
</p>

## Install

Download the signed, notarized app from the
[latest release](https://github.com/Beastry/stow/releases/latest) and drag it to Applications, or use
Homebrew:

```bash
brew install --cask beastry/tap/stow
```

Stow needs macOS 26 or later, on Apple silicon or Intel. It checks for updates by itself.

These are early releases, and not everything has been checked on real hardware yet. Intel Macs, network
drives, iCloud, editing 7Z and TAR archives, and Extract and Repack are among what’s left; the
[roadmap](ROADMAP.md) tracks the rest.

## What Stow does

Most archive tools answer one question: where should this go? Stow answers four.

### What’s in it?

Browse, search and preview the files without extracting the archive first. Archives inside archives open
like folders. Rest the pointer on a file to peek at it.

### Anything to watch for?

Checkup reads names, paths and apps as an archive opens, and speaks up only when something needs a look.
Files that try to land outside the folder you chose are kept inside it. Checkup is not a malware scanner.

### What’s next?

Actions offers the step that fits what you selected: install fonts or an app, open an installer, or simply
extract. You can also add, rename, replace and delete files right in the archive. Nothing is written until
you save.

### Will it open for them?

Packing is one sentence, and you change its words:

> Pack “Harbor Handoff” as a **ZIP** for **Windows PCs**, **without a password**, **as one file**.

For Windows, Stow replaces names that Windows rejects and leaves out files only a Mac needs. You see every
change before it packs.

## Around the Mac

<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="website/assets/readme/around-dark.webp">
  <img src="website/assets/readme/around-light.webp" width="100%" alt="Three small windows side by side. Quick Look shows an archive’s size and folders, Glance lists five photos above Extract and Extract All, and the Tray holds six items above Pack Selected.">
</picture>
</p>

- **Quick Look.** Press Space on an archive in Finder to see what’s in it without opening Stow.
- **Glance.** A small window for a quick look and a quick extract. It opens where you last left it.
- **Tray.** A shelf in the menu bar. Gather files from anywhere, then pack them or drag them out together.
- **Finder’s menu.** Extract or compress right where the files are. You choose what it offers and in what order.

## Formats

- **Open, edit and create:** ZIP, 7Z and TAR.
- **Open and create:** disk images (.dmg) and compressed TARs (.tar.gz, .tar.bz2, .tar.xz, .tar.zst, also under
  short names such as .tgz).
- **Open and edit:** archives that are a ZIP or 7Z by another name (.zipx, .jar, .war, .apk, .itz, .cbz, .cb7).
- **Open:**
  - RAR 4 and 5 (.rar, .cbr)
  - Compressed files, alone or around a TAR (.gz, .bz2, .xz, .lzma, .lz, .zst, .lz4, .z)
  - Other disk images (.iso, .wim, .vhd)
  - Packages and older archives (.pkg, .xar, .msi, .rpm, .deb, .cab, .cpio, .arj, .lha, .lzh)

New ZIPs, 7Zs and disk images can have a password, and everything but a disk image can be split into parts.
Encrypted and split archives open too, RAR, .z01 and .001 sets included. Disk images open without being mounted;
one with a password opens in Finder instead.

To change an archive that Stow only opens, Extract and Repack makes a ZIP or 7Z from it. Stow does not create
RAR files, because RAR creation is licensed by its authors.

## Your files stay yours

- **Archives stay on your Mac.** No accounts, no uploads, no analytics on what you open. Stow goes online
  for its updates, and when macOS previews a document, the preview may load content the document links to.
- **Archives are read in isolation.** A separate, sandboxed helper reads them. It has no network access and
  gets the archive and a folder to extract into, not your other files.
- **Originals stay as they were.** Edits are written to a new copy, which takes the archive’s place only when
  it’s complete. Cancel, or hit an error, and nothing has changed.

Before installing an app, Stow checks its signature and notarization, and macOS still checks it the first time
it opens. [ARCHITECTURE.md](ARCHITECTURE.md) has the details.

## Build and contribute

To build Stow from source you need macOS 26, Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).
[DEVELOPING.md](DEVELOPING.md#build--run) has the four commands, the tests and the source layout.

Bug reports, format requests, translations and pull requests are welcome in
[issues](https://github.com/Beastry/stow/issues). Archives that Stow struggles with are especially useful;
attach one if you can share it. Every text people see also needs a Simplified Chinese translation, which
`scripts/check-localizations.sh zh-Hans` checks.

There is more to read about the [architecture](ARCHITECTURE.md), the [design language](DESIGN.md), the
[comparison with ArcZip](PARITY.md), the [error codes](ERROR-CODES.md), [releases](RELEASING.md) and
[how the work is divided](AGENTS.md).

## License

Stow is free software under the [GNU General Public License v3.0](LICENSE). Bundled components keep their own
licenses, listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). 7-Zip is LGPL and ships as a separate
executable with its complete modified source.

<p align="center">
  <sub>Stow is part of <a href="https://beastry.app">Beastry</a>, a family of friendly open-source tools.</sub>
</p>
