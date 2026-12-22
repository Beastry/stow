# Damaged ZIP fixtures (Tests/ZipRecoveryTests.swift)

Five intact ZIPs of the same five files, one for each way of writing the format that people meet. The tests
damage them in memory (`Tests/DamagedZIP.swift`), one record at a time, so each case says which bytes it
changed. What each kind of damage leaves, and what Stow does with it, is in
[the assessment](../../../Handoff/zip-recovery-2026-12-22.md).

`scripts/make-damaged-zips.py` rebuilds them with what macOS ships (Info-ZIP's `zip` 3.0, `ditto`, Python 3).

| File | Command | What it covers |
| --- | --- | --- |
| `infozip.zip` | `zip -X -D` | Sizes and checksums in each file's own header |
| `infozip-descriptors.zip` | `zip -X -D -fd` | Sizes and checksums after each file, in a data descriptor |
| `infozip-zip64.zip` | `zip -X -D -fz` | ZIP64 fields, and a ZIP64 end record with its locator |
| `ditto.zip` | `ditto -c -k --norsrc` | What Finder's Compress writes: descriptors, and an entry for the folder |
| `python-stream.zip` | `zipfile` to a stream that can't seek | Descriptors, one of them after a stored file |

Contents, which `DamagedZIP.contents` writes again to compare every byte:

| File | Bytes |
| --- | --- |
| `Docs/plan.txt` | 1,080 of text, deflated |
| `Docs/raw.bin` | 900 that don't compress |
| `Docs/empty.txt` | 0 |
| `Café.txt` | 260 of text, a name outside ASCII |
| `last.txt` | 1,500 of text: the last entry, which nothing but the directory follows |
