# Developing Stow

Building, testing and reviewing Stow from source. How the app works inside is in
[ARCHITECTURE.md](ARCHITECTURE.md); what is left to build is in [ROADMAP.md](ROADMAP.md).

## Requirements

- macOS 26 or later (uses Liquid Glass APIs directly — no fallbacks)
- Xcode 27, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

## Build & run

```bash
scripts/fetch-7zip.sh   # pinned 7-Zip 26.06, checksum-verified, into Vendor/ (gitignored)
xcodegen generate
xcodebuild -project Stow.xcodeproj -scheme Stow -derivedDataPath build build
open build/Build/Products/Debug/Stow.app
```

Tests (Swift Testing): `xcodebuild -project Stow.xcodeproj -scheme Stow -derivedDataPath build test`

The tests run inside a Debug app with the same identifier as an installed Stow, so `UserDefaults.standard` is
that app's real settings. Give a test its settings with `TestSettings`, which never writes them to disk. Setting
them and putting them back afterwards isn't enough: a run that's stopped halfway leaves them in the installed app.
CI fails when a test can write them (`scripts/check-test-settings.sh`). What the app notes by itself while a test
uses it goes through `UserDefaults.noted`, which is a store of its own in tests.

Encrypted/split/verified packing stress (#38): after the setup above, run
`scripts/stress-encrypted-split.sh [rounds]` (default 20, maximum 100). Each round creates through
the sandboxed engine, verifies, reopens and extracts the numbered 7Z parts, checks wrong-password
refusal and payload/source integrity, and rejects failed, skipped or missing tests. Logs and
result bundles are retained in the printed `build/packing-stress.*` directory.

Full-disk stress (#38): `scripts/stress-full-disk.sh` packs, extracts, checks and edits with every
amount of free space on small disk images it makes and detaches (APFS, HFS+, exFAT, FAT32), in a few minutes;
`STOW_CHECK_DISKS=ExFAT-destination` runs one of them. It first cancels at every
point until a request is with the engine, and looks for what's left in both processes' folders. Pass it the zstd
package's checkout (`build/SourcePackages/checkouts/zstd` after a build) to cover TAR.ZST too.

`ArchiveStressTests` runs a little of everything in CI, against the sandboxed engine. For longer runs, set
`TEST_RUNNER_STOW_STRESS_ROUNDS` (1,500 rounds of the locked, split archives take about five minutes) and
`TEST_RUNNER_STOW_STRESS_SEED`; for files past 4 GiB, `TEST_RUNNER_STOW_STRESS_BYTES=4594967296`, with
10 GB free.

`ArchiveTruthTests` makes archives of its own, locked in every way, damaged and cut off, and compares what Stow says
of each with what was done to it: a wrong password isn't damage, damage isn't a wrong password, and only the files
that are damaged are named. CI does the same 60 each time; `TEST_RUNNER_STOW_TRUTH_ARCHIVES=3000` does others, at
random (two to three minutes), and `TEST_RUNNER_STOW_TRUTH_SEED` starts at one that was printed. An archive that Stow
is wrong about is printed as well, in pieces of Base64: the test's sandbox lets it write nowhere you can read. Add a
test of its own to `UntrueAnswerTests` for what it finds, so that CI needs no luck to see it again.

Memory (#441): `scripts/measure-memory.sh [Stow.app]` measures a Release build (default
`build/Build/Products/Release/Stow.app`, from `xcodebuild … -configuration Release`) over one fixed
session: launch, the Tray with files in it, the Browser in every view and folder, Glance, Extract
All, a new archive, packing, every Settings page and Welcome to Stow. Stow drives the session
itself (`MemoryRun`, started by `-StowMemoryRun`). The script records `footprint` and
`vmmap --summary` with each window open and six seconds after it closes, writes `summary.txt` and
fails when a closed step is over its budget: 45 MB while only Welcome and the Tray have been shown, 95 MB
once an archive window has been open and 140 MB once Settings has (`--budget 45,95,140`). The first of
them was 40 MB until 0.1.23 fixed the launch that left Welcome out of the session: the first window of
all costs about 12 MB for good, in 0.1.22 as well. Runs of one build
differ by up to about 9 MB after Settings, so compare several. What a closed window leaves is mostly
malloc fragmentation, Swift and SwiftUI metadata, and graphics memory still charged to Stow; Settings
leaves the most. It runs a copy
with its own bundle identifier and no extensions, document types or Services, so the installed
Stow, its settings and its Finder and Quick Look registrations stay as they are; still run
`scripts/register-extensions.sh /Applications/Stow.app` after building Release locally. Windows
come and go for about three minutes, so leave the Mac alone and unlocked; the run stops if the
display is asleep, because nothing is drawn then. `--steps
tray,new-archive` runs part of the session, `--memgraph` adds a memory graph after each close for
`heap`/`leaks`, and `--stacks` records allocation stacks for `malloc_history`.

Very large archives: `scripts/make-big-archives.py <folder>` writes ZIP, 7Z and TAR.GZ archives with
100,000 files (`--files 500000` for more, `--big 300` for three files of 300 MB, `--loose 100000` for a
folder to pack), and `scripts/measure-speed.sh [Stow.app] <archive> --steps open,browse,search,edit`
opens one in a copy of a Release build, made as for the memory run. Stow goes through the steps itself
(`SpeedRun`). Every line says how long a step took, the longest the window didn't answer meanwhile
and the memory; the script's first lines list the steps. Runs differ with what else the Mac does, so
take each number more than once and keep the best. `HugeArchiveTests` guards the same work by its results
and by counting, since no time limit fits every Mac.

How long people wait for their files (#571): `scripts/measure-extraction.py <Stow.app> [<earlier Stow.app>]` takes
the time from the click until every extracted file is there, for five kinds of archives: Finder's Extract Here with
Stow closed and open, and Extract All in a window. It works with released versions too, says what got slower than in
the earlier one, and checks every file afterwards. `--only small --ways open --runs 3` is a quick look; all of it
takes a quarter of an hour. Newer versions mark the steps (`ExtractionSteps`), which Instruments shows as well. The
numbers so far, and what counts as slower, are in
[Handoff/archive-performance-baseline.md](Handoff/archive-performance-baseline.md#from-the-click-to-the-files).

Finished builds: `scripts/check-release-build.py <Stow.app>` looks for the faults that tests can't show,
because they need a finished, sandboxed app: a macOS question about an archive in Downloads, archives copied or
extracted files written twice where Stow has a silent fallback, whole everyday tasks (#570), USB sticks with exFAT and FAT32, drags into folders Stow has no access to, crashes when windows close, a hang in Glance or on
quitting. It's the step before publishing ([RELEASING.md](RELEASING.md)), and good after changes to the engine's
access to files or to windows, on a Release build. It starts a copy that keeps the sandbox (`copy-for-checking.sh`)
and opens archives with it through Launch Services; `App/Integration/ReleaseRun.swift` does the rest inside
(`-StowReleaseRun`). `--only closing` runs one part, `--ways small,glance` some of the ways to close,
`--rounds 30` more closes of each. `--only update --previous <Stow.app>` lets it take an earlier version's place. Windows come and go in front, so leave the Mac alone and unlocked; the run
stops if the display is asleep. When you add a fast path with a fallback, add a check that it's taken: a
fallback that works hides that it always runs.

Before a release: `scripts/long-release-test.py <Stow.app>` runs all of the above with other seeds each time, and
every test three times, in a little over two hours, and ends with one table ([RELEASING.md](RELEASING.md)). `--quick`
does a little of everything but the last, in a quarter of an hour, `--only archives,windows` some of it.

CI counts the tests in `Tests/` and fails when one of them didn't run (`scripts/check-tests-ran.py`), so there's
no number to raise after adding some. It names tests that a change removes, and fails when more than one in
twenty is gone, unless `MAY_REMOVE_TESTS` in `ci.yml` allows it.

For explicit Finder or Quick Look installation tests, run `scripts/register-extensions.sh` with
the exact intended app path, normally `/Applications/Stow.app`. Routine builds/tests must not
register temporary checkout copies: macOS retains those identities and can select stale extensions.

`Stow.xcodeproj` is generated — edit `project.yml`, not the project.

## Design review screenshots

```bash
scripts/snapshot.sh <scene> [light|dark]   # → snapshots/
```

Scenes: `editing`, `readonly`, `welcome`, `grid`, `list`, `fonts`, `search`, `search-open`, `activity`, `pack`, `draft-empty`, `draft`, `draft-save` (the new-archive draft and its Save sheet), `tray`, `tray-saving`, `tray-unavailable`, `tray-unavailable-pack`, `tray-unavailable-one`, `tray-unavailable-live`, `quicklook`
(`-StowPreview encrypted|slow`), `associations`, `integration` (`-StowRepair YES`; `-StowFinderSelection files|archive|archives` picks the Finder Menu list, `-StowWindowSize 560x1100` shows the whole page), `batch`,
`verify`, `verify-one`, `verify-tar` (no checksums), `verify-edits`, `verify-results`, `verify-with-batch`, `verify-with-pack` (checking archives; the last over separate packing's results, on the welcome or with `-StowArchive YES` in the Browser; `-StowEdited YES` adds unsaved changes, `-StowGlance YES` shows them in Glance),
`conflict`, `conflict-folder`, `signature-warning`, `replace-app`, `replace-incomplete-app`, `extract-options`, `install-options`,
`packing`, `packed`, `packrun`, `pack-queue`, `pack-queue-mixed`, `pack-queue-done` (separate packing's results; `pack` takes `-StowPackSeparate YES`, and `-StowPackComment <text>` fills the ZIP comment, `\n` for a new line, and `-StowPackIgnoreRules YES` turns the exclusion rules off for that archive, `-StowPackPassword YES -StowPackPasswordReview removed` shows a picked saved password that is gone; with presets, `-StowPackPreset <n>` picks one, `-StowPackFinderPreset <id>` starts as if it was picked in Finder's menu, `-StowPackSavePreset YES` opens New Preset and `-StowPackFolderReady YES` shows its folder as available), `import-conflict`, `import-conflict-folder`, `import-conflict-many`, `input-changed`, `input-changed-many`, `jar-signed`, `checkup`, `install-preparing`, `install-done`, `open-unreadable`, Details and archive notices (`details-clean`, `details-planned`,
`details-more`, `details-notices-open`, `details-folder`, `details-multi`, `details-edited`, `details-app`,
`details-app-signed`, `details-long`; `-StowNoticesOpen YES` opens the notice card in any scene, `-StowArchiveInfoOpen YES` the title menu's Archive Info popover; `details-*` scenes take `-StowComment <text>` for an archive comment, `\n` for a new line), `source-access`, `source-access-file` (both take `-StowSourcePath <file>` or
`-StowSourceName <name>`), `source-access-unsaved`, `browser-opening` and `glance-opening` (an archive still opening), `archive-gone` and `glance-gone` (its file was moved or deleted), `archive-unreadable` (another app changed it into something Stow can’t read), `external-edit`, `external-edit-beside`, `external-edit-failed`, `external-edit-conflict`, `external-edit-close` and `recovered-edits` (files saved in another app that wait for someone), `problem-report` and `problem-report-empty` (Report a Problem, with and without recorded failures), `finder-progress`, `finder-progress-start` (nothing measured yet), `finder-progress-several` and `finder-progress-compress` (the panel for what runs behind Finder; the `-desk` capture has a stand-in desktop under its glass). Browsing scenes take `-StowOpen <path>`
(`-StowOpenPreferred YES` routes it as Finder does, into the window Settings › Glance picks) plus the flags listed in
`App/Browser/BrowseDemo.swift`. `-StowOpenFolders "Photos|Screens/Dark"` opens folders in the list under their
rows, in those and in the `list` and `glance` scenes.
`open -StowOpen <path> -StowRun extractAll|install|fonts|installer` runs a real step
(`-StowInstallFolder`/`-StowExtractFolder` point it at scratch folders; with several archives `-StowCollectInFolder YES` also collects them in a new folder; `-StowScene batch-run -StowBatch "<path>|<path>"` runs File › Extract Archives… on those files, and `batch-collect` shows the panel's checkbox for review); with a locked screen,
`-StowSnapshotMode view` draws the view tree instead of the composited window.
Display preferences can't be turned on by a launch argument, so any scene takes debug-only overrides:
`-StowReduceTransparency YES` (Stow's solid fallbacks for glass), `-StowIncreaseContrast YES` (Stow's
own borders and colours) and `-StowReduceMotion YES` (Stow's fades in place of movement). None reaches
system controls, the accent's high-contrast variant or AppKit's own window animations: an app can't take
the system's settings itself, so the real switches still need a pass by hand.

Motion is reviewed in frame bursts: `-StowBurst <transition>` plays one transition, by click and as after a
key press, and writes a contact sheet of frames at fixed offsets (`App/DemoBurst.swift` lists the
transitions; `-StowBurstCrop x,y,w,h` crops, in points). `scripts/motion-bursts.sh <dir> [transition…]`
captures each one light and dark, plain and with each override.

Test fixtures are rebuilt with `scripts/make-fixtures.sh` (disk images) and
`scripts/make-browse-fixtures.sh [--big]` (browsing, 100k entries), and `scripts/make-damaged-zips.py`
(the intact ZIPs that `ZipRecoveryTests` damages). `scripts/make-split-fixtures.py` writes the RAR and
`.z01` sets of `LinkedSetTests`; with `--big <MB> <MB per part> <folder>`, a large RAR set for measuring.
Use `scripts/make-fixtures.sh --compatibility-only` for the self-generated realistic installer:
8 KiB Finder store leaves, a multi-resolution root TIFF, a regular Applications bookmark and a
named ICNS companion. The private real-image corpus runner and coverage are described in
[the DMG compatibility report](Handoff/dmg-corpus-compatibility-2026-11-08.md).

## Settings keys

Settings keys (UserDefaults; the resettable list and defaults are in `SettingsKeys`):

| Key | Default | Values |
| --- | --- | --- |
| `extract.allFolder` | `automatic` | `automatic`, `always` |
| `extract.afterExtractAll` / `install.afterInstall` | `keep` | `keep`, `trash`, `ask` |
| `extract.closeWindowAfter` | `false` | |
| `extract.folderConflict` | `ask` | `ask`, `merge`, `keepBoth` |
| `extract.fileConflict` | `ask` | `ask`, `replace`, `keepBoth`, `skip` |
| `extract.skipSystemFiles` | `true` | |
| `extract.quickExtractOnOpen` | `false` | Archives opened from Finder are extracted next to themselves (#328, `QuickExtraction`); Debug builds take `-StowOpenSender com.apple.finder` to treat any open as Finder's |
| `install.removeQuarantine` | `false` | |
| `general.appearance` | `system` | `system`, `light`, `dark` |
| `AppleLanguages` | absent (follow the system) | `["en"]` or `["zh-Hans"]` from General › App Language (#331, `AppLanguage`); System Settings › Language & Region › Applications writes the same key. Read at launch, so a change offers a restart; not reset with the other settings |
| `general.languageRestart` | absent | Time stamp a language restart leaves for the next launch, which reopens General once (`AppRestart`) |
| `browse.defaultView` | `grid` | `grid`, `list`, `columns` |
| `browse.hoverPreviews` | `true` | |
| `password.showByDefault` | `false` | |
| `glance.colourfulControls` | `false` | Red Close, yellow Pin and green Open in Full Window controls |
| `PackAudience` | `lastUsed` | `lastUsed`, `general`, `windows`, `mac`, `linux`, `web`. Quick Compress takes `lastUsed` as `mac`. A `windows` saved before 0.1.22 is dropped once (`migratePackAudience`, marker `PackAudienceMigrated`) |
| `PackLastAudience` | `mac` | Who the Pack window last packed for |
| `PackLevel.<audience>` | `5` (Balanced) | One compression level per audience |
| `PackVolumeSize` | `0` | `0`, `100000000`, `700000000`, `4000000000` bytes |
| `PackVerify` / `PackCPUCores` | `false` / `0` | 0 cores means all |
| `PackExclusions` | absent (no rules) | JSON string, `{"rules":[{"id":…,"isEnabled":true,"kind":"name\|suffix\|wildcard","pattern":…,"scope":"anything\|folders\|files"}],"version":1}` (#446; ARCHITECTURE.md › Packing exclusions). As a launch argument it needs a quoted string inside the shell's quotes: `-PackExclusions '"{\"rules\":…}"'` |
| `PackPresets` | absent (no presets) | JSON string, `{"presets":[{"id":…,"name":…,"settings":{…},"nameTemplate":…,"destination":{"path":…,"bookmark":…},"passwordReference":…,"isDirect":true}],"version":1}`, the last only for a preset that packs at once (#448, #567; ARCHITECTURE.md › Packing presets). Not reset with the other settings. Quoted like `PackExclusions` as a launch argument |
| `FinderMenuOnExternalDrives` | `false` | |
| `FinderMenuLayout` | absent (the standard menu) | JSON string, `{"version":1,"submenu":false,"files":[{"action":…,"isOn":true}],"archive":[…],"archives":[…]}`, with a `ref` for `compressWithPreset` and `extractToFolder` (#451; ARCHITECTURE.md › The Finder menu's layout) |
| `FavoriteFolders` | absent (no folders) | JSON string, `{"folders":[{"id":…,"place":{"path":…,"bookmark":…}}],"version":1}` (#451). Not reset with the other settings |
| `tray.enabled` | `false` for fresh installs | Existing effective Tray availability is migrated once; reset does not remigrate |
| `tray.menuBarIcon` / `tray.showWhileDragging` | `true` / `true` | Subordinate to the master switch; no idle timer |
| `SUEnableAutomaticChecks` / `SUAutomaticallyUpdate` | `true` / `false` | Sparkle's own keys (General › Updates); reset falls back to Info.plist |

## Layout

| Path | What |
| --- | --- |
| `README.md` | What Stow is, how to install it, where everything else lives |
| `DEVELOPING.md` | This file: building, testing, design-review screenshots, fixtures, settings keys |
| `ARCHITECTURE.md` | The archive engine, Finder integration, sandbox decisions, installing, updates |
| `DESIGN.md` | Design language: principles, vocabulary, color, type, motion values |
| `PARITY.md` | Feature-by-feature comparison with ArcZip 1.1.1 and what is left to build |
| `App/Model` | Value types: archive listing, Checkup findings, Actions (`NextStep`), packing rules |
| `App/Engine` | Engine client (XPC), staged extraction, conflict-aware placement, destination picker |
| `App/Install` | App/font/package installers, folder grants, prompts, archive aftercare |
| `App/Batch` | Batch extraction queue and its progress stack |
| `App/ExternalEdit` | Editing in another app: working copies on disk, noticing saves, staging and conflicts, Recovered Edits |
| `App/Report` | Report a Problem: what a failure may tell, the log of the last ones, the report window |
| `App/Verify` | Verify Archive: the queue of checks, its results and what they add to Archive Info |
| `App/Options` | Extraction and install settings views |
| `App/Updates` | Sparkle updater, when it may run (`UpdatePolicy`), installs that wait for running tasks |
| `Engine` | `StowEngine.xpc`: sandboxed service that drives `7zz` |
| `EngineHost` | The framework that holds `StowEngine.xpc`, for the app and Quick Look |
| `Shared` | Compiled into both: XPC contract, 7-Zip driver and parser, path containment |
| `App/Design` | Tokens (space, radius, motion), flow layout, thumbnails |
| `App/Browser` | Main window: title menu and Checkup, floating navigation and search, grid/list/columns, folders open in the list (`RowDisclosure`), Details and Archive Info, floating archive controls and the Actions stack, hover preview |
| `App/Pack` | The Pack sentence and its compatibility report |
| `App/Tray` | Floating drop shelf |
| `App/Integration` | Finder/Services actions, folder grants, File Types, login item, Dock, repair |
| `Preview`, `QuickLook` | Quick Look extension and its view (also compiled into the app for review) |
| `FinderSync`, `Handoff` | Finder context-menu extension and the one-time token hand-off |
| `App/Welcome` | Empty state / drop target |
| `website/` | Stow’s page and its pictures. <https://beastry.app/stow/> shows it: [Beastry/beastry.app](https://github.com/Beastry/beastry.app) brings changes over with `scripts/import-stow.mjs`. GitHub Pages has the rendered docs, and its front page leads to beastry.app (`scripts/build-site.py`, `.github/workflows/pages.yml`) |
| `ROADMAP.md` | Follow-up plan: remaining features, design polish, release work, and tests not yet run |
| `RELEASING.md` | Signed, notarized release builds and the Sparkle appcast: secrets, `scripts/package.sh`, `scripts/generate-appcast.sh`, the Release workflow |
| `.claude/skills` | Project-level agent skills (design engineering, Apple design, Swift) — MIT, © Emil Kowalski |
