<p align="center">
  <img src="website/favicon.svg" width="128" height="128" alt="Stow app icon: a squirrel in silhouette">
</p>

<h1 align="center">Stow</h1>

<p align="center">
  <b>Archives, opened with care.</b><br>
  A native macOS archive tool. See what’s inside, take the next step,<br>
  and pack files that open on anyone’s computer.
</p>

<p align="center">
  <a href="https://github.com/Beastry/stow/releases/latest"><b>Download</b></a> ·
  <a href="https://beastry.github.io/stow/">Website</a> ·
  <a href="ROADMAP.md">Roadmap</a> ·
  <a href="PARITY.md">Feature comparison</a> ·
  <a href="DEVELOPING.md">Build from source</a>
</p>

<p align="center">
  <sub>Free and open source · macOS 26 or later · Signed and notarized</sub>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="website/assets/grid-dark.webp">
    <img src="website/assets/grid-light.webp" width="820" alt="Stow browsing the Photos folder of a ZIP: five thumbnails, two selected, Selection Info on the right, and Extract beside Extract All at the bottom.">
  </picture>
</p>

## Install

Download the signed, notarized DMG from the
[latest release](https://github.com/Beastry/stow/releases/latest) and drag Stow to Applications, or
use Homebrew:

```bash
brew install --cask beastry/tap/stow
```

Stow needs **macOS 26 or later** and runs on Apple silicon and Intel Macs. It updates itself
(Stow › Check for Updates…).

These are early releases. Staged editing and Extract and Repack are still marked 🧪 while they wait
for a full pass on real hardware; [ROADMAP.md](ROADMAP.md) lists what is left and which tests have
not been run yet.

## What Stow does

Most archive tools answer one question: where should this be extracted? Stow answers four.

| | |
| --- | --- |
| **What’s in it?** | Browse, search and preview everything, including archives inside archives, before anything touches your disk. Grid, list and column views; hover a file to peek. |
| **Anything to watch for?** | Checkup reads names, paths and apps as an archive opens and speaks up only when something needs a look. Entries that try to write outside the destination are kept inside it. |
| **What’s next?** | Actions offers the step that fits the selection: install a font or an app, open an installer, open a nested archive, or extract. |
| **Will it open for them?** | Say who the archive is for. Stow replaces names Windows rejects, leaves out Mac-only clutter, and shows every change before it packs. |

<table>
  <tr>
    <td width="50%" align="center" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="website/assets/steps-dark.webp">
        <img src="website/assets/steps-light.webp" width="400" alt="The Fonts folder in Stow: three font files selected, each shown as a type specimen, with Install 3 Fonts at the bottom.">
      </picture>
      <br>
      <b>Actions</b><br>
      Select three fonts and the step on offer is Install 3 Fonts.
    </td>
    <td width="50%" align="center" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="website/assets/editing-dark.webp">
        <img src="website/assets/editing-light.webp" width="400" alt="Stow editing the Photos folder of an archive: two files marked New, one marked Renamed, Save in the title bar, and a bar reading “3 unsaved changes” with Revert.">
      </picture>
      <br>
      <b>Editing 🧪</b><br>
      Add, rename and delete in place. Nothing is written until you save.
    </td>
  </tr>
  <tr>
    <td width="50%" align="center" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="website/assets/tour/pack-1-dark.webp">
        <img src="website/assets/tour/pack-1-light.webp" width="400" alt="The pack sheet: Pack “Harbor Handoff” as a ZIP for Windows PCs, without a password, as one file, reporting 3 names adjusted and 2 Mac-only files left out.">
      </picture>
      <br>
      <b>The pack sentence</b><br>
      Say who it’s for. The report underneath shows every change first.
    </td>
    <td width="50%" align="center" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="website/assets/recents-dark.webp">
        <img src="website/assets/recents-light.webp" width="400" alt="The welcome window: a drop area with Open Archive and Create Archive above a list of recent archives.">
      </picture>
      <br>
      <b>Welcome</b><br>
      Drop archives to open or extract them, or other files to pack them.
    </td>
  </tr>
</table>

## Around the Mac

<table>
  <tr>
    <td width="33%" align="center" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="website/assets/glance-dark.webp">
        <img src="website/assets/glance-light.webp" width="253" alt="Glance: a compact window listing the Photos folder, two photos selected, with Extract and Extract All at the bottom.">
      </picture>
      <br>
      <b>Glance</b><br>
      A small window by the pointer for a quick look and a quick extract.
    </td>
    <td width="27%" align="center" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="website/assets/tray-dark.webp">
        <img src="website/assets/tray-light.webp" width="200" alt="The Tray panel holding six items, two of them selected, with Pack Selected.">
      </picture>
      <br>
      <b>Tray</b><br>
      A shelf in the menu bar. Gather files from anywhere, then pack them or drag them out together.
    </td>
    <td width="40%" align="center" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="website/assets/quicklook-dark.webp">
        <img src="website/assets/quicklook-light.webp" width="337" alt="A Quick Look preview of Harbor Rebrand Handoff.zip: its size, how much smaller it is packed, and the folder tree with file sizes.">
      </picture>
      <br>
      <b>Quick Look</b><br>
      Press Space on an archive in Finder to see its contents without opening Stow.
    </td>
  </tr>
</table>

- **Finder menu and Services**: Extract Here, Extract To…, Compress with Stow…. Choose and order the menu’s actions in Settings.
- **Editing** 🧪: add, rename, replace and delete inside ZIP, 7Z and TAR archives.
- **Encrypted and split archives**: open them, RAR and `.z01` sets included, and create ZIP and 7Z with a password or in volumes, and disk images with a password.

## Formats

| Format | Extensions | Stow can |
| --- | --- | --- |
| ZIP | `.zip` `.zipx` `.jar` `.war` `.apk` `.itz` | Open, edit, create (encryption, split volumes) |
| 7Z | `.7z` | Open, edit, create (encrypted file names) |
| TAR family | `.tar` `.tgz` `.tbz2` `.txz` `.tar.zst` | Open, edit, create (keeps permissions) |
| RAR 4 and 5 | `.rar` `.cbr` `.partN.rar` `.r00` | Open and extract, also in parts |
| Compressed files | `.gz` `.bz2` `.xz` `.lzma` `.lz` `.zst` `.lz4` `.tar.lz4` | Open and extract |
| Disk images | `.dmg` `.iso` | Open and extract without mounting; create DMG (AES-256 password) |
| Packages | `.pkg` `.xar` `.cab` `.msi` `.rpm` `.deb` `.cpio` `.arj` `.lzh` | Open and extract |

Stow does not create RAR files; RAR creation is licensed by its authors.

## Your files stay yours

- **Archive work happens on your Mac.** No accounts, archive uploads or analytics on what you open.
  The updater fetches releases. System document previews use WebKit in the UI host and may load
  linked resources over the network; archive parsing remains in a helper without network access.
- **Parsing runs in isolation.** Archives are read by a separate sandboxed helper that receives an
  open file handle and nothing else, so a malformed file cannot reach the rest of the app.
- **Nothing changes until you save.** Extraction and edits are staged, checked and published in one
  step. Cancel, or hit an error, and the original is as it was.

Stow does not scan for malware. It checks code signatures and notarization before installing an
app, and macOS still checks that app the first time it opens. The details are in
[ARCHITECTURE.md](ARCHITECTURE.md).

## Build from source

You need macOS 26, Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
scripts/fetch-7zip.sh
xcodegen generate
xcodebuild -project Stow.xcodeproj -scheme Stow -derivedDataPath build build
open build/Build/Products/Debug/Stow.app
```

[DEVELOPING.md](DEVELOPING.md) covers tests, design-review screenshots, fixtures and the source
layout.

## Documentation

| Document | What it covers |
| --- | --- |
| [DEVELOPING.md](DEVELOPING.md) | Building, testing, screenshots, settings keys, source layout |
| [ARCHITECTURE.md](ARCHITECTURE.md) | The archive engine, Finder integration, the sandbox decisions, installing, updates |
| [DESIGN.md](DESIGN.md) | Design language: principles, vocabulary, colour, type, motion |
| [PARITY.md](PARITY.md) | Feature-by-feature comparison with ArcZip |
| [ROADMAP.md](ROADMAP.md) | Remaining work and tests not yet run |
| [ERROR-CODES.md](ERROR-CODES.md) | The error codes Stow shows |
| [RELEASING.md](RELEASING.md) | Signed and notarized builds, the Sparkle appcast, the release workflow |
| [AGENTS.md](AGENTS.md) | How the collaborators on this repository divide the work |

## Contributing

Bug reports, format requests, translations and pull requests are welcome in
[issues](https://github.com/Beastry/stow/issues). Archives that Stow struggles with are especially
useful; attach one if you can share it. Every user-facing string needs a Simplified Chinese
translation (`scripts/check-localizations.sh zh-Hans`).

## License

Stow is free software under the [GNU General Public License v3.0](LICENSE). Bundled third-party
components keep their own licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). 7-Zip is
LGPL and ships as a separate executable with its complete modified source.

<p align="center">
  <sub>Stow is part of <a href="https://beastry.app">Beastry</a>, a family of friendly open-source tools.</sub>
</p>
