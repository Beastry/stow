# Sandboxed archive performance baseline (#329)

The opt-in test measures the app's sandboxed XPC engine. Packing includes gathering, creation
and publication. Listing measures the first and the immediate repeat after packing. The OS file
cache can already contain the archive on its first listing. Extraction includes sandbox
extraction, auditing, transfer, staging and publication. ZIP uses the balanced compression
level and one requested worker thread. The test verifies the selected payload and the published
file count and sizes before reporting measurements.

```sh
scripts/fetch-7zip.sh
scripts/make-benchmark-corpus.sh
xcodegen generate
xcodebuild -project Stow.xcodeproj -scheme Stow \
  -derivedDataPath /tmp/stow-archive-benchmark -parallel-testing-enabled NO \
  -only-testing:StowTests/ArchivePerformanceTests \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG STOW_ARCHIVE_BENCHMARK' test
```

Search for `STOW_BENCHMARK` in the output. The test creates and removes its fixture and
output directories inside the test host's temporary storage. Each run uses deterministic
fixtures. The mixed corpus includes four 2 MiB high-entropy blobs and 16 small repetitive
vector-like text files. The same mixed corpus is packed as plain ZIP, password-protected ZIP
and three-part ZIP. The other corpus has 1,000 small text files.

One run on 2026-11-21 used a 10-core Apple M4 Mac mini with 16 GB memory, macOS 27.3,
and APFS SSD storage for the build and temporary data. The Stow debug app and bundled engine
were built from parent commit `27e8b0f` plus this benchmark. The engine used bundled 7-Zip
26.04 with Stow's decoder patch.

| Fixture | Files | Input bytes | Archive bytes | Pack ms | First list ms | Repeat list ms | Selected ms | All ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Mixed ZIP | 20 | 9,895,936 | 8,396,358 | 356 | 15 | 10 | 16 | 27 |
| Small files ZIP | 1,000 | 22,890 | 170,816 | 182 | 40 | 41 | 10 | 349 |
| Mixed encrypted ZIP | 20 | 9,895,936 | 8,397,358 | 221 | 13 | 11 | 17 | 33 |
| Mixed three-part ZIP | 20 | 9,895,936 | 8,396,358 | 251 | 19 | 18 | 29 | 36 |

The first packing run includes XPC service startup and verification. These are single-run
observations. Repeat the run before comparing timings across configurations.

## Media, design, fonts, app bundle and cross-volume results

The benchmark now also uses the Harbor sample's published design assets and fonts, a generated
20-second 1080p H.264/AAC MP4, and a small generated Mach-O app bundle. The fixture script copies
project-owned assets and the existing sample fonts locally. It generates the video and app from
test inputs. The generated fixture directory is ignored. The harness compares every extracted
file's bytes with its source.

Run the corpus generator before generating the Xcode project. The generator requires FFmpeg
with libx264 and the macOS Swift toolchain.

```sh
scripts/fetch-7zip.sh
scripts/make-benchmark-corpus.sh
xcodegen generate
build=/private/tmp/Stow-329-build
xcodebuild -project Stow.xcodeproj -scheme Stow -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$build" \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG STOW_ARCHIVE_BENCHMARK' build-for-testing
scripts/sample-archive-benchmark.py --build "$build" \
  --staging "$HOME/Library/Containers/app.stow.Stow.Engine/Data/tmp/StowEngineStaging" \
  -- xcodebuild -project Stow.xcodeproj -scheme Stow -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$build" -parallel-testing-enabled NO \
  -only-testing:StowTests/ArchivePerformanceTests test-without-building
```

For cross-volume measurement, attach an APFS disk image at the test app's temporary directory
under StowBenchmarkVolume and create the marker .stow-benchmark-volume at its root. The test
checks that source and destination have distinct device IDs before running. This uses the real
Tray Collection and archive paths. The image is backed by the same physical SSD.

```sh
mountpoint="$HOME/Library/Containers/app.stow.Stow/Data/tmp/StowBenchmarkVolume"
mkdir -p "$mountpoint"
hdiutil create -size 128m -fs APFS -volname StowBenchmark /private/tmp/stow-329-benchmark.dmg
hdiutil attach -nobrowse -noautoopen -mountpoint "$mountpoint" /private/tmp/stow-329-benchmark.dmg
touch "$mountpoint/.stow-benchmark-volume"
# Run the same benchmark, then detach the image.
hdiutil detach "$mountpoint"
```

A run on 2026-11-21 used the Apple M4 Mac mini (Mac16,10, 16 GiB, macOS 27.3 build 26C5047e)
with an internal APFS SSD, the arm64 debug app from main ac9bdf3 plus the expanded benchmark,
bundled 7-Zip 26.04 with Stow's patch, and FFmpeg 9.0.2. Times are elapsed milliseconds.

| Fixture | Files | Input bytes | Archive bytes | Pack | First list | Repeat list | Selected | All |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Small files ZIP | 1,000 | 22,890 | 170,816 | 181 | 46 | 54 | 11 | 408 |
| H.264/AAC ZIP | 1 | 41,514,888 | 41,515,174 | 720 | 32 | 21 | 63 | 64 |
| Design and fonts ZIP | 17 | 2,275,218 | 2,129,113 | 69 | 11 | 9 | 15 | 27 |
| App bundle ZIP | 2 | 51,076 | 2,832 | 12 | 8 | 7 | 12 | 14 |
| Media, design, fonts and app, encrypted three-part ZIP | 20 | 43,841,182 | 43,649,211 | 867 | 49 | 39 | 42 | 115 |
| Small files ZIP on APFS image | 1,000 | 22,890 | 170,816 | 199 | 56 | 41 | 11 | 1,624 |

Across three successful runs, Tray Collect for 1,000 files took 111–116 ms on the source
volume and 1,427–1,528 ms on the image. Both paths copied the same files. The image also produced a macOS temporary-directory
permission diagnostic while the byte-verified archive workflows completed.

The sampler queries RSS in KiB for the app, XPC process and their descendants, including 7zz.
It samples allocated KiB for the engine staging root with du. Polling sleeps 25 ms between
measurements, plus the time to query processes and allocations. Combined RSS can count shared
pages more than once and short peaks may fall between samples. Engine staging measurements
cover the entire run and are sensitive to other engines using the same staging root.
Application-side temporary allocation and the incremental cost of count-based splitting
remain unmeasured. Cancellation measures from cancelling the active Pack task after its first
reported progress until it returns. The test also checks that no archive was published. Across
the three runs, sampled peak combined RSS was 346,512–440,880 KiB, sampled peak allocated
engine staging was 78,660–126,160 KiB from a zero-block baseline, and cancellation took 3–9 ms.

Launch through the first rendered listing and the candidate decoder comparison are in
[Decoders and launch to first listing](#decoders-and-launch-to-first-listing). The
compatibility corpus is covered by `ExtractionCompatibilityTests`, `LegacyNameTests` and
`TarPaxCompatibilityTests`.

## Physical cross-device result

After building the opt-in harness, run
`scripts/check-archive-benchmark-volume.swift /Volumes/DataHouse /private/tmp/Stow-329-build`
from the checkout. The launcher creates a unique fixture directory on the specified volume
and passes its implicit bookmark to the sandboxed test host. The test validates its marker
and checks that its device ID differs from the source. After checking every copied and extracted
file against the original, the test removes its outputs. The launcher verifies that only the
marker remains, then removes the fixture directory.

One run on 2026-11-21 targeted the external DataHouse USB SSD formatted as APFS. The source
and benchmark build were on the Mac's internal PCIe APFS SSD. Tray Collect copied the 1,000
files in 221 ms. Packing the same 22,890-byte corpus took 185 ms and produced a 170,816-byte
ZIP. First and repeated listings took 43 ms each. Selected extraction took 12 ms and full
extraction took 290 ms. All payload and cleanup checks passed.

The source and newly written archive may be in macOS's file cache. The test performs regular
transactional publication and does not measure flushed-to-device durability or sustained
physical throughput. Whole-benchmark sampled peaks were 404,192 KiB combined RSS and
81,088 KiB allocated in engine staging. The sampler covers all phases, including preceding
local runs. It does not measure an isolated physical-device phase, app-side temporary
allocation, or filesystem-cache memory. Repeat this measurement before comparing devices.

## Decoders and launch to first listing

`scripts/compare-zip-decoders.py WORK` times raw extraction by the bundled `7zz` and the
decoders macOS ships. It measures decoders only: no sandbox, staging, audit or publication. It
builds three deterministic corpora, zips each with `ditto`, and reports the median of seven
extractions after one warm-up. One run on 2026-12-08 used an M1 MacBook (16 GB, macOS 27.2.1,
internal APFS SSD) with bundled 7-Zip 26.04. Milliseconds:

| Archive | Bytes | 7zz (Stow engine) | ditto (Archive Utility) | bsdtar (libarchive) | unzip (Info-ZIP) |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1,000 small files | 167,370 | 90 | 199 | 107 | 100 |
| mixed 10 MB | 8,397,064 | 11 | 11 | 19 | 60 |
| 40 MB incompressible | 41,955,995 | 43 | 27 | 57 | 252 |

**Decision: no native ZIP fast path for now.**
- No candidate decoder is faster across the board. `7zz` is fastest or level for many small
  files and mixed content. `ditto` is 16 ms faster on 40 MB of incompressible data.
- Stow's full extraction of the same 1,000-file shape takes about 350 ms (table above), of which
  the decoder is about 90 ms. The rest is the sandbox hand-off, audit, transfer and
  transactional publication. A native decoder in the app would still need all of those to keep
  containment and the same guarantees.
- Revisit this if a profile of that pipeline shows the decoder dominating, or if a format-specific
  decoder brings a repeatable gain larger than the run-to-run spread.

`LaunchTiming` logs once per process: the time from the kernel's start time for the process to
the first committed frame of a Browser with rows. It logs counts only.

```sh
log stream --predicate 'subsystem == "app.stow.Stow" && category == "launch"'
```

On the same Mac, a Release build was copied out of `~/Downloads`, given its own bundle
identifier and stripped of its Finder and Quick Look extensions. Each archive was opened with
`open -n -F -a <copy> <archive>` five times after one warm-up, quitting between runs. Milliseconds
from process start:

| Archive | Entries | Median | Range |
| --- | ---: | ---: | ---: |
| 1,000 small files | 1,010 | 740 | 735–747 |
| mixed 10 MB | 21 | 721 | 709–726 |
| 40 MB incompressible | 1 | 730 | 723–770 |

Archive size changes this by under 30 ms, so the app's own startup sets it, not the listing. The
file cache was warm (the app was copied just before, and no `purge` was run) and the screen was
locked. The work before `main` that LaunchServices does is not included. A Debug build can't be
measured this way: its rpath points into the build folder, and macOS asks for Downloads access
before `main`. Large archives are covered by the streaming-listing benchmark
(`StreamingListingBenchmark`).

## From the click to the files

The measurements above are the engine's. `scripts/measure-extraction.py` (#571) takes the time that people see: from
Finder's Extract Here, or Extract All in a window, until every extracted file is in its place and carries the
archive's download mark. It watches from outside, so released versions can be measured like new ones.

```sh
scripts/measure-extraction.py <Stow.app> <earlier Stow.app>
```

One run on 2026-12-30: M1 MacBook (16 GB, macOS 27.3, internal APFS SSD, 19 GB free, plugged in), 8 runs of each,
versions taking turns. *New* is a local Release build of main at 7dc8c9a with the marks for this measurement; 0.1.28
is the published app. Both are copies signed ad hoc, without extensions. Of 314 measurements none got stuck. After
each Extract Here, every file was compared byte for byte; in a window the new version reports how many files and
bytes came out, which 0.1.28 can't. Milliseconds, median (fastest–slowest):

| Archive | Way | New | 0.1.28 (959) |
| --- | --- | ---: | ---: |
| 120 documents and photos, 27 MB, ZIP | Stow closed | 669 (464–700) | 536 (501–748) |
| | Stow open | 172 (162–294) | 185 (166–294) |
| | in a window | 196 (179–211) | 196 (182–211) |
| 10,000 small files, 21 MB, ZIP | Stow closed | 3316 (3182–3435) | 3346 (3253–3482) |
| | Stow open | 2903 (2872–3046) | 2906 (2881–3019) |
| | in a window | 2883 (2853–2911) | 2901 (2889–3010) |
| One film, 524 MB, ZIP | Stow closed | 1152 (864–1361) | 1251 (905–1486) |
| | Stow open | 641 (538–665) | 618 (547–731) |
| | in a window | 632 (589–736) | 654 (601–788) |
| The documents, 7Z in three parts | Stow closed | 594 (474–711) | 646 (546–760) |
| | Stow open | 178 (167–297) | 185 (174–297) |
| | in a window | 211 (194–216) | 210 (208–215) |
| The documents, 7Z with a password | closed, until Stow asks | 864 (728–973) | 885 (775–1030) |
| | open, until Stow asks | 273 (217–335) | 291 (232–358) |
| | in a window, once it's answered | 253 (246–263) | not measurable |

- A new copy's very first start takes about 0.7 s more (1277 and 1370 ms for the documents), because macOS checks it.
- Nobody waits long without a sign: the progress shows 0.62 s after the click, or 1.0–1.1 s when Stow has to start.
  What's done sooner shows none, and Finder selects the result.
- Stop: the window is free at once. After stopping the 10,000 files, the last of them was gone after 0.5–0.9 s, and
  the film after less than 0.1 s.
- The window never kept a click waiting for more than about 0.1 s.
- Stow, its engine and 7-Zip together had at most 88 MB, whatever the archive's size.

Where the time goes in the new version, Stow open, median ms:

| Archive | until Stow has the request | list | 7-Zip | check | place | download mark | the rest |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Documents, ZIP | 66 | 24 | 55 | 3 | 1 | 13 | 8 |
| 10,000 small files | 68 | 129 | 1252 | 252 | 74 | 1099 | 24 |
| Film | 66 | 23 | 500 | 1 | 0 | 0 | 13 |
| 7Z in parts | 67 | 25 | 60 | 3 | 1 | 13 | 9 |

When Stow is closed, starting it adds about 0.4 s, and starting the engine about 0.1 s.

**The download mark is the one step that stands out:** 0.11 ms for each file, more than a third of the time for many
small ones. Gatekeeper needs it, so it stays. It's macOS's own cost: with 2, 4 or 8 threads marking took longer, and
`fcopyfile` took as long and lost the name of the app that downloaded the archive. In these runs the files
were in their place while they were being marked, so for that second an app among them had no mark yet. Since then
they're marked first, which takes as long.

### What counts as slower

The runs above, dealt out to the two versions at random 2,000 times, show how much the same code differs from itself. A median
that's 15 % and 50 ms higher (25 % and 150 ms with Stow closed), with every run slower than the earlier median, came up
by chance in one comparison out of five. So whatever looks slower is measured a second time by itself, and only counts when
that says so too. A build slowed down by 0.3 s on purpose was caught with the documents. With the 10,000 files, 0.3 s
is within the limits; there it takes half a second.

`scripts/long-release-test.py` runs this before each release (`--only speed`) and compares with the installed Stow.

Not measured: external and network disks (#38), Intel Macs, the hand-over by Finder's own menu (the request is the
same, but the click isn't), signed builds that macOS has checked before, and other apps.
