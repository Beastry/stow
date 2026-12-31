# Roadmap

Where Stow is, what's left to reach — and pass — ArcZip Pro's feature set, and what hasn't been
tested yet. Feature-by-feature status lives in [PARITY.md](PARITY.md); the design rules every item
must follow are in [DESIGN.md](DESIGN.md).

*Last updated 2026-12-30, for the 0.1.29 release. Tracking: [#39](https://github.com/Beastry/stow/issues/39); native acceptance: [#38](https://github.com/Beastry/stow/issues/38); next features: [#444](https://github.com/Beastry/stow/issues/444).*

---

## Next: ArcZip follow-up

[#444](https://github.com/Beastry/stow/issues/444) compares Stow with ArcZip 1.2.6–1.3.0 and orders
the work. Everything it selected is built: 7-Zip 26.06 (#445), leave-out rules for new archives (#446),
Verify Archive (#447), packing presets (#448), edits from other apps (#449), folders that open in the
lists (#450), dragging the saved archive itself (#452), read-only opening of ZIPs with a damaged
directory (#453, [assessment](Handoff/zip-recovery-2026-12-22.md)), WAR, ITZ and LZ4 files (#454), and
the Finder menu people arrange themselves ([#451](https://github.com/Beastry/stow/issues/451)), checked
in the installed 0.1.23.

The earlier wave, approved on 2026-11-06 from the
[update assessment](Handoff/arczip-update-gap-assessment-2026-11-06.md), has shipped: batch passwords
(#312), split-set cleanup (#313), per-purpose defaults (#314), Tray export (#315), Zstd-coded 7Z
(#316), exFAT extraction (#317), splitting by count (#322), hover media (#323), a common batch folder
(#326), archive comments (#327), quick extraction from Finder (#328) and release notes in Help (#330).
Of its backlog, saved passwords have one list for every window, names, search, new passwords and
removing several at once (#324); Traditional Chinese (#331) waits for demand.

## Where we are

**Implemented today:** real archives open, browse, preview and extract through a sandboxed 7-Zip
engine; real thumbnails, Space-bar Quick Look, hover previews, column view, back/forward, path bar,
path search with a background index, nested archives, legacy filename encodings; packing to ZIP, 7Z
and TAR variants with levels, encryption, split volumes and Windows-safe names; Finder Quick Look
for 37 archive types, Finder menu, Services, default-app settings, launch at login; disk images
without mounting; app/font/PKG installs with signature checks; Extract All options, conflict
handling and batch extraction; password prompt with retry and an optional Keychain vault. Editing,
Glance, Tray, Settings, onboarding and Simplified Chinese are also built; [PARITY.md](PARITY.md)
distinguishes working features from those still awaiting macOS verification. Open Recent uses real
bookmark history, and Glance now has optional colourful window controls (off by default).

**Released:** notarized **v0.1.28 (959)** is the latest published release; see
[GitHub Releases](https://github.com/Beastry/stow/releases) and [RELEASING.md](RELEASING.md). Sparkle
updates between published releases have been exercised on one Mac since 0.1.17, installed silently and
with a language restart. That is current-machine evidence, not a clean-Mac acceptance pass.

**In 0.1.25:** sorting the list and windows that follow their archive's file (#520, #521), RAR, `.z01`
and TAR sets (#504, #518), LZIP and unusual TARs (#527), saved passwords people can name, search and
use in presets (#324), reading archives without copying them (#508), speed with 100,000 files and more (#530),
extracting without writing twice (#534), a smaller app and download (#515), the design review (#497), and the faults found by going through every
part of the app. **v0.1.24 (927)** had all of this and was withdrawn on the day it came out, 2026-12-25: its
engine hung on archives in Downloads, on the Desktop and in Documents until a macOS question was answered.

**In 0.1.26:** one engine shared by the app and Quick Look, 8 MB less (#515), two faults found while
checking Actions in the installed 0.1.25 (#535), and a cancelled step shown as a stopped engine (#538).
Actions acceptance (#161) and the Finder menu's icons (#489) are done: both were checked in signed builds.

**In 0.1.27:** the same window and a session of its own for every archive (#556), questions and failures of
steps whose window had closed (#544, #550, #552, #555), files left out without a word (#542, #546, #551),
extracting to and packing on FAT32 and exFAT disks (#559), and one message for each request to the engine
(#545). Random window sequences (#547) and a check of finished builds (#543) now guard this.

**In 0.1.28:** *Open in Stow* in Quick Look, which had never worked, and the archive coming to the front when
Stow is opened again (#561). *Check for Updates…* while Stow checks by itself (#560). A wrong password for a 7z
archive is no longer taken for damage (#563), nor damage for a wrong password, and whole files come out of a damaged
7z (#573).

**In 0.1.29:** grouping and moving items in new and open archives (#564), presets that pack at once from Finder's
menu (#567), a shorter standard menu for archives and Cancel that goes back to Finder (#572), a question before a file
is packed that changed after it was added (#565), a name several files share (#566) and *Extract Next* (#568). An app
that isn't whole no longer replaces one that works (#579), extracted files have the download's mark before anyone sees
them (#581), and damaged LZMA and PPMd files in ZIPs are called damaged (#584). A long test on a Mac now comes before
every release (#575), with extraction times (#571) and everyday tasks (#570) in it.

**Current remaining work:** the environment and hand-test matrix (#38) and media/video delivery (#69).
Dedicated VoiceOver acceptance (#93) remains explicitly deferred. The Homebrew tap
(`brew install --cask Beastry/tap/stow`) follows each published release. Actions extensions or a
plugin ecosystem are a demand-driven long-term candidate (#268), not a 1.0 gate.

## Goal

Every ArcZip Pro capability, free and open source, with a design that is calmer and clearer:
contextual archive findings with details available on demand, clear packing outcomes and options,
and relevant Actions without overwhelming the file workspace. The full Browser keeps Details
visible; navigation and Actions float over the files. DESIGN.md is the current visual/motion
direction; historical mockups and permanent Checkup-promotion proposals are superseded.

---

## Wave 2 — implemented features and remaining verification

These features are built. The lists describe their scope; pending desktop, layout and integration
checks remain recorded in [PARITY.md](PARITY.md) and *Tests not yet conducted* below.

### E. Editing archives
- Add, delete, replace and rename items in ZIP / 7Z / TAR; Save; undo/redo for every edit.
- Edits are staged; the original is replaced only by an atomic swap after a successful write, with
  rollback on failure.
- Detect the archive changing on disk while edits are pending → Reload or Save a Copy.
- Rename the archive itself (including SMB/NAS shares); keep the browsing position after saving.
- Read-only formats (RAR, DMG, ISO, packages) say so and offer "Extract and repack as ZIP/7Z".
- *Verification:* round-trip, cancel and fault-injection tests cover preserving the original;
  native ZIP editing/Save/Undo and external-change recovery passed; wider format and SMB/NAS checks remain pending.

### F. Glance — the compact window (ArcZip "Mini")
- Opens near the pointer (clamped to the screen), browse and extract in a small window.
- Pin on top; switch Glance ↔ full window keeping folder, selection and history.
- Opening preference: Last Used Window, Full Browser or Glance (#266).
  Explicit legacy fixed-mode choices are preserved; new/default users remember their last switch.
- Liquid Glass material with a solid fallback for Reduce Transparency.
- Optional red / yellow / green Close, Pin and Open in Full Window controls (#86), in Settings ›
  Glance, off by default. Borderless Glance has its own functional Close/Pin/Expand controls.
- *Verification:* shared state, Columns selection and native Browser/Glance round trips have evidence.
  #266 adds restart/mode-memory checks; the real display settings were checked on 2026-12-23 (#104).
  English/Chinese light/dark snapshots are not that acceptance.

### G. Tray in the menu bar (ArcZip "File Box")
- Menu-bar icon; files dropped on it go into the Tray, and held over it bring the Tray out (#180). The local 2026-11-04
  implementation replaces idle hiding with outside-click/application-switch dismissal
  when unpinned; Keep Tray Open prevents it. Related surfaces and active drags are protected.
  See the [behavior, validation and ownership brief](Handoff/tray-keep-open-2026-11-04.md);
  Claude Code visual/motion review remains pending.
- Folder browsing, previews, multi-select, drag out.
- Actions: Pack, Extract, Collect into a Folder (then rename), Share, Reveal, Send to the main window.
- Border-colour setting.
- *Verification:* real-file actions are built; drag-in/out still needs a hand-test (see below).

### H. Settings, onboarding, updates, translation
- A Settings window hosts Extraction, Installing, File Types and Integration plus General
  (appearance, default view, CPU cores),
  Packing defaults (audience, level, volume size), Hover previews on/off, Glance, Tray, Passwords
  (show by default, for Chinese/Japanese input methods), Advanced (temporary-file usage and
  clean-up, reset all preferences), open-source licence viewer.
- First-run onboarding: what Stow does, file associations, Finder extension, Tray — skippable,
  re-openable from Help.
- Updates with Sparkle (appcast on GitHub Releases); installs wait until running tasks finish.
  Done in #35: Sparkle 2.10 (sandboxed installer + downloader XPC services; the UI host
  also has network-client access for system WebKit previews), Stow › Check for Updates…, General › Updates, relaunch held while busy, appcast
  signed by `scripts/generate-appcast.sh` in the Release workflow. Updates
  between published releases work; one held back by a running task is still to test (Tests #21).
- Simplified Chinese localization via String Catalogs; remaining layout checks are tracked below.
- *Verification:* #162 is closed after Settings presentation, persistence/reset contracts and
  native sidebar/reopening/deep-link checks. The user exercised File Types and observed macOS
  confirmation per type. Exact per-format outcomes/restore and full keyboard navigation remain
  in #38; screenshots cover both languages and themes.

## Wave 3 — smaller gaps and going further

| Item | Notes |
| --- | --- |
| Actions (formerly Next Steps): list of alternative actions, customise which show, restore suggestions | done (#20, renamed in #161): a More menu (⋯) beside the stack lists every other action that applies; Settings › Actions shows or hides each one (or Actions itself) and restores the defaults |
| Checkup: warn when the extension doesn't match the real format (ZIP with prepended data, SFX) | done (#16): Checkup names the real format, self-extracting stubs, and data before or after the archive |
| iCloud placeholders: wait for download, cancel | built (#18), pending a real iCloud check: opening a placeholder asks for the download, shows its progress and opens when it's here; Cancel or Escape stops waiting |
| Open Recent menu with clear history | done (#83): Welcome and File › Open Recent share real security-scoped bookmark history and Clear; missing/trashed files are hidden, not forgotten. Sample names only in `-StowScene recents` via `recents.preview(...)` for screenshots |
| Search across nested archives | done (#21): search reads the archives inside the open one (one level, up to 40 archives / 512 MB each / 2 GB total), lists matches under the archive’s name, and Show opens it with the match selected; deeper levels: open the inner archive and search again |
| ✅ Streaming listings beyond ~100k entries (#78) | First rows from streamed XPC chunks; final listing remains authoritative; cancellation stops 7zz. See StreamingListingBenchmark. |
| Reading files dropped from other apps (e.g. WeChat) with scoped recovery | #214/#223 implement file/folder authorization and retry; #264 makes bookmark-save failure non-modal. On installed 0.1.3 the user manually dragged and double-clicked a real WeChat RAR; source/drag-copy hashes matched, and four extracted files matched archive CRCs. Signed folder grant/restart/sibling isolation/removal also passed with task fixtures. Remaining signed repaired-build, split and alternate-entry matrix: #210/#212 |
| Error details with codes for bug reports | done (#14): every failure has a stable code (`EXT-120`, see [ERROR-CODES.md](ERROR-CODES.md)) and Copy Details |
| Create disk images (DMG) | done (#23, #77): Pack › DMG for Macs; default HFS+ `makehybrid` then `convert` by level; optional APFS via `create -srcfolder` with HFS+ hybrid fallback; Applications → /Applications shortcut for drag-to-install. Optional Finder window chrome done (#85): `.DS_Store` icon positions, solid-color background, and best-effort app-derived volume icon, written before image creation without mounting. Picture backgrounds excluded: Carbon Alias requires the mounted volume. AES-256 password done (#84): `hdiutil convert -encryption AES-256 -stdinpass`, which doesn’t mount anything; what isn’t encrypted yet stays in Stow’s container. Opening an encrypted image in Stow isn’t supported; Finder does |
| TAR from the macOS `tar` | The three macOS-`tar` read fixes are done (Refs #329): pax headers with binary `SCHILY.xattr` values (macOS adds `com.apple.provenance` to files) kept 7-Zip from reading the same header's path, so names over 100 bytes were cut short; GNU sparse files (pax 0.0/0.1/1.0, the macOS default) extracted in their stored form under `GNUSparseFile.N`; sparse members in compressed tarballs crashed the engine. Fixed in `scripts/patches/7zip/tar-pax-headers.patch`, covered by `Tests/TarPaxCompatibilityTests.swift`. Holes extract as zeros (the extracted file is not sparse) |
| Extraction compatibility corpus (#329) | Done: files stored with mode 000 or set-ID bits extract readable and without set-ID; a write-only destination (a drop box) receives extractions; a line break in a name extracts as the `_` the browser shows; an entry this Mac can't create (a path over 1,024 bytes, a file named like the folder of another entry) is left out and reported, and the rest extracts; legacy ZIP names read in their own script far more often (Western DOS/Windows names no longer read as Cyrillic or Hangul). Covered by `ExtractionCompatibilityTests` and `LegacyNameTests`. Greek and Hebrew lowercase-only names still read as Cyrillic on their own; Read Names As… covers them |
| TAR.ZST creation | done: 7-Zip writes the TAR, Stow's linked zstd 1.5.7 compresses it (Linux audience, splits into volumes, verified by 7-Zip) |
| Restore Mac metadata on Stow's own extraction | done (#17): Finder comments and tags come back from ZIP, 7Z, TAR, TAR.GZ/BZ2/XZ/ZST, for Extract All, one file or one folder (`__MACOSX` and inline `._` companions). Not carried: disk images (7-Zip leaves out their attributes) and Linux `tar --xattrs` headers |

## Design polish (applies across waves)

| Area | Plan |
| --- | --- |
| App icon | Implemented: a squirrel in silhouette on the amber tile, in `Design/AppIcon.svg` and the Icon Composer document, with light/dark/tinted/clear appearances; further tuning is optional. The README and website use the same mark. |
| Welcome window | Real Open Recent is done (#83), with a responsive layout and a smaller empty-state drop target; further spacing and title-bar polish is optional. Screenshot sample recents remain in DemoScene only. |
| Motion audit | #104 held the native acceptance and is closed. #255/#260 implement display-preference and accent-contrast fixes; #261/#262 refine encrypted states and Actions motion. The real System Settings switches were checked on 2026-12-23. Claude Code owns visual/motion treatment. |
| Consistency | One progress capsule style for packing, extracting, installing and batch; one prompt style for conflicts, signatures and passwords. |
| Accessibility | Baseline semantics and keyboard paths are implemented (#29), with display-preference support. Complete VoiceOver support is not claimed: #93 and dedicated VoiceOver acceptance are deferred at low priority. Preserve existing names, keyboard/focus and system preferences; ordinary-use crashes remain functional stability defects. |
| Empty and error states | Every failure says what happened and what to do, in plain words, with one action. |
| Website | `scripts/website-shots.sh` retakes every screenshot in light and dark. Browsing shots open Try the Sample's own ZIP through the engine; the install shots show a separate app build ("Harbor Prototype 1.3.zip") because the sample holds no app. The historical #31 issue is closed; actual video delivery and remaining Pack/release-shot refresh remain tracked by #69. |

## Release engineering

| Item | Why |
| --- | --- |
| Developer ID signing and notarization | Shipped with every release (#32): `scripts/package.sh`, `scripts/verify-app-bundle.sh` and the **Release** workflow sign inside-out, notarize, staple and verify; see [RELEASING.md](RELEASING.md). Team-signed Finder hand-off uses the App Group (`YNQ2233752.app.stow.Stow`); ad-hoc builds keep the private pasteboard fallback. Clean-Mac Gatekeeper remains manual (#38, Tests #17). |
| Universal 2 build (arm64 + x86_64) | done (#33): Release builds `$(ARCHS_STANDARD)` for every target; CI's `universal` job builds Release and `scripts/check-universal.sh` fails unless the app, StowEngine.xpc, its 7zz and both extensions carry arm64 and x86_64. Rosetta probes of the x86_64 7zz are informational; a full x86_64 test run is a manual `workflow_dispatch` option. Real Intel hardware remains untested. |
| Signed DMG + GitHub Releases + Sparkle appcast | Every release since v0.1.0. The **Release** workflow (#34/#35) builds the notarized DMG, signs it with Stow's EdDSA key and writes `appcast.xml`, then attaches both to a draft release. Publication makes the appcast available at `releases/latest/download/appcast.xml`; updates between published releases work (Tests #21). |
| Homebrew cask | Shipped to own tap (#36): `packaging/homebrew/stow.rb`, `scripts/render-cask.sh` and the `Homebrew cask` workflow fill in version + DMG checksum per published release, audit, push `Casks/stow.rb` to [Beastry/homebrew-tap](https://github.com/Beastry/homebrew-tap) (`brew install --cask Beastry/tap/stow`), and install/uninstall it once on a Mac. Official `homebrew/homebrew-cask` remains optional (`stow` collides with the homebrew/core formula). |
| CI | `.github/workflows/ci.yml` tests pushes to main and PRs on GitHub's `xcode-27` runner (preview image: macOS 27, Xcode 27). Fails if 7zz is missing or any test is skipped; also builds Universal 2 Release, packages an ad-hoc DMG and checks a throwaway-key appcast. Developer ID signing/notarization run in the Release workflow; clean-Mac checks are manual. Moving off the preview image once GA remains open. |
| Fuzzing | done (#37): `Tests/FuzzTests.swift` mutates ZIP, 7Z, TAR (.gz/.bz2/.xz), RAR 4/5 and DMG seeds (truncation, bit flips, header/trailer corruption, huge length fields, splices, zero runs) and checks that 7zz never crashes or hangs, the engine only fails cleanly and survives, and extraction stays inside its folder; plus libarchive's malformed-RAR regressions. ~15 mutants per seed on every CI run; `.github/workflows/fuzz.yml` runs hundreds weekly and on demand, keeping any failing input |

---

## Unimplemented features (summary)

Remaining feature and delivery gaps:

- Looking inside an encrypted disk image: 7-Zip can’t read one, and mounting isn’t allowed in the
  sandbox. Stow says so and offers to open it in Finder.
- Automated Finder-menu repair: sandbox restrictions leave System Settings and relaunch guidance.
- Official homebrew/homebrew-cask submission (optional; token collision with GNU Stow).

Editing, Glance (including colourful controls), Tray, Settings, onboarding, Simplified Chinese,
Actions customisation, iCloud download handling, Open Recent, nested search, promised-file drops,
DMG creation and the app icon are implemented. Items marked 🧪 in [PARITY.md](PARITY.md) still need
verification; they are not unimplemented features. Clean-Mac Gatekeeper, live Sparkle updates and
other manual checks remain below. Harbor sample files and Try the Sample wiring are on main (#70). Website shots and hover-demo thumbs use those assets. Website shots have been refreshed in stages with `scripts/website-shots.sh` (#69); the browsing shots come from the bundled sample ZIP, so they match Try the Sample. The latest #69 evidence records Browser/Details/Tray retakes in #247; Pack shot refresh after #245 and the full video remain open. Signed builds now exist, so lack of any signed build is no longer the blocker.

## Tests not yet conducted

Automated tests cover the engine, packing, extraction, editing, placement/conflicts, signatures,
hand-off tokens, associations logic, browsing, streaming listings, search, encodings, passwords,
recents and settings. CI fails below a floor of reported tests. The following tracks remaining
verification toward 1.0 (including automated coverage whose manual or longer-running counterpart
is still open). Explicitly deferred work is not a merge or release blocker for the current milestone:

| # | What | Why it hasn't been done / how to run it |
| --- | --- | --- |
| 1 | Signed Finder menu and external drives | The installed, signed release's Finder commands hand work to Stow and show its progress (#393, #419). The menu people arrange themselves, with presets and favorite folders, passed in 0.1.23 (#451). Extracting, packing, editing, saving and ejecting passed on a real exFAT drive and on FAT32 images, in the app's windows. Finder's menu on external drives and the rest of the hand-off matrix remain. |
| 2 | Source/destination folder grants and Finder entry points | Signed-app folder Allow, automatic retry, second file after restart, sibling isolation, wrong-file refusal, Escape and Forget/restart passed. The owner checked opening from WeChat by hand, and #212 is closed (2026-12-25). |
| 3 | Default app changes and restore | User exercised File Types and confirmed per-type macOS dialogs. Record exact selected types, resulting associations and Switch Back; the full matrix is not yet verified. |
| 4 | Repair Finder Menu via Settings | Correct installed extension registration verified; the complete System Settings/relaunch recovery workflow remains unverified. |
| 5 | Real font-library installation/activation | Scratch font installation, unsupported formats and Skip/Replace passed; real user font activation remains untested. |
| 6 | Downloaded/quarantined vendor archives | Generated quarantined ZIP extraction preserved bytes and quarantine. Wider real-vendor/Gatekeeper matrix remains. |
| 7 | Finder drag-out and Tray workflows | #171/#172/#176 are closed; the main fix is `8293e06`. Real WeChat drag-in passed with a human gesture and hash checks. This does not complete Grid/List drag-out, repeated/cancelled drags or Tray acceptance. |
| 8 | Passwords and CJK IMEs | Native real encrypted ZIP entry, wrong-password retry, Return, Escape and close cancellation passed. Chinese/Japanese IME composition remains separate. |
| 9 | Pack destination/conflict dialogs | Passed: Cancel preserves original; Keep Both and Replace produce exact expected bytes and recoverable prior files. See #38. |
| 10 | Encrypted/split/verified packing stress | Passed: thousands of rounds against the sandboxed engine, some cancelled partway, every file compared by SHA-256; no SIGTERM and nothing left running. `ArchiveStressTests` repeats a few in CI; DEVELOPING.md has the longer runs. Results in #38. |
| 11 | Quick Look after clean installation/update | Registration follows `/Applications/Stow.app` through updates on one Mac; a clean account remains unverified. |
| 12 | Large archives and disk pressure | Files past 4 GiB pass through the sandboxed engine, and 70,000 files through the engine's code. `scripts/stress-full-disk.sh` packs, extracts, checks and edits with every amount of free space on APFS and HFS+, private working copies included. Archives are read in place (#508): a 1.2 GB one opens and checks without temporary space. None of it was watched in the signed app's window. Results in #38. |
| 13 | SMB/NAS and real iCloud | No suitable environment/evidence for the full open/extract/pack/rename matrix. |
| 14 | Wider archive corpus | Real WeChat single RAR passed. RAR sets (RAR5 and RAR4, `.partN.rar` and `.r00`) and `.z01` ZIP sets open, check and extract (#502), tested with generated stored RAR sets and Info-ZIP's; compressed sets made by WinRAR itself and the signed UI remain. Older name encodings, Windows separators, self-extracting files and archives from zip, ditto, bsdtar and Python pass (#329, #499). Archives written by real Windows apps remain. |
| 15 | Keyboard and display preferences | Basic keyboard/undo and bounded native walkthroughs passed; full keyboard-navigation-on focus, Pack keyboard and real Reduce Motion/Transparency/Increase Contrast checks remain. VoiceOver/#93 are deferred, not passed. |
| 16 | Physical Intel and macOS 26 | Universal 2 CI passes; the packaged x86_64 7zz lists, tests and packs under Rosetta in CI (#144). Physical Intel/macOS 26 remain unverified. |
| 17 | Signed release / Gatekeeper / App Group | Published releases pass notarized-bundle verification and run on one Mac. The App Group is used by the signed build since #432. Clean-Mac/account behavior remains #38. |
| 18 | Fuzzing | Bounded deterministic malformed-archive CI is implemented and passing. Extended multi-hour / coverage-guided campaigns are separate unfinished scope. |
| 19 | Website browser/device matrix | Safari/Firefox and real-phone acceptance remain beyond prior desktop-engine/mobile-emulation evidence. |
| 20 | CI | Every PR runs the full suite (no failures or skips allowed), translation coverage, generated-plist consistency, Universal 2 and snapshots. macOS runners are sometimes never assigned; run that job again. |
| 21 | Sparkle update between published releases | Silent updates and language restarts between published releases passed on one Mac, with the Tray kept (#438, #442). An update held back by a running task remains unverified. |
| 22 | Resident memory over days (#441) | `scripts/measure-memory.sh` measures a local Release copy over one fixed session. The installed, notarized app resident for days (Tray rows, Finder hand-offs, Sparkle checks, memory pressure) hasn't been observed; Activity Monitor's Memory column is the same footprint. |

## Long-term candidates — revisit on demand

[**Extensible Actions / Shortcuts / optional plugin ecosystem — #268**](https://github.com/Beastry/stow/issues/268).
The user confirmed this as long-term planning, not immediate implementation or a 1.0 gate.
Possible stages are useful built-in actions, user-configured actions / Shortcuts integration,
a bounded extension interface, and only then a shareable action library or marketplace if
usage warrants it. No runtime, SDK, distribution scheme, schedule or marketplace commitment
has been chosen. Revisit after concrete repeated workflows or developer demand establish a need.
Keep Actions contextual and compact; preserve Stow's archive-write, cancellation and cleanup
contracts. Codex owns functional/security contracts; Claude Code owns visual/motion treatment.
