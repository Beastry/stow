# Damaged ZIP recovery: assessment and decision (#453)

**Decision: yes, narrowly.** 7-Zip already rebuilds a ZIP's list of files from the header in front of each
file. Stow refused these archives only because 7-Zip exits with an error. Stow now accepts that error for
ZIPs opened in the Browser or Glance, shows the files whose contents match their own checksums, names the
ones it left out, and keeps the archive read-only. It has no ZIP parser of its own for this.

Owner: Claude Code, functional and visual, at the user's request. Assessed with the bundled 7-Zip 26.06.

## The corpus

Five intact ZIPs in `Tests/Fixtures/DamagedZIP` (Info-ZIP plain, with data descriptors and with ZIP64;
`ditto`, which Finder uses; Python writing to a stream) hold the same five files. `Tests/DamagedZIP.swift`
damages each in 20 ways, one record at a time. `ZipRecoveryTests` pins all 100 results, byte for byte.

"D" marks the three writers with data descriptors: Info-ZIP `-fd`, `ditto` and Python.

| Damage | Bytes left to recover | 7-Zip: list, test | Stow before | Stow now |
| --- | --- | --- | --- | --- |
| End record missing, or cut in half | All 5 files | Fails, all files pass | Refused | All 5 |
| Wrong count in the end record | All 5 | Fails, all pass | Refused | All 5, with links and permissions |
| Directory cut in half | All 5 | Fails, all pass | Refused | All 5 |
| One directory record: signature or name length | All 5 | Fails, all pass | Refused | All 5 |
| One directory record: checksum or size | All 5 | Fails, all pass. Info-ZIP `-fd` and Python: lists, that file fails | Refused, or opens and that file fails | All 5, or as before |
| Directory missing, or zeroed with or without its end | All 5 | Fails, all pass. D: the last file can't be confirmed | Refused | All 5. D: 4, the last named as unchecked |
| Same, and one file's contents damaged | 4 | Fails, that file fails | Refused | 4, D: 3; the damaged file is named |
| Cut inside the last file | 4 | Fails, the last file fails | Refused | 4; the last is named as damaged |
| Cut inside the last file's header | 4 | Fails, 4 listed and passing | Refused | 4; the fifth **left no trace** |
| A file's name changed, directory missing | All 5 contents, 4 names | Fails, all pass under the wrong name | Refused | All 5 contents, one under the **wrong name** |
| Second file's header damaged, directory missing | 4, for a reader that searches on | Fails, stops at the damage | Refused | Info-ZIP plain and ZIP64: 1, and how much wasn't read. D: refused |
| Wrong directory offset in the end record | All 5 | `ditto`, ZIP64: fails, all pass. Others: lists every file twice, most failing | Refused | `ditto`, ZIP64: all 5. Others: refused |
| Contents, header or directory offset of one file, directory intact | 4 | Lists, that file fails | Opens; that file fails | The same |

## What is recovered

Every one of these must hold, in `SevenZip.recover`. Otherwise the original failure stands, word for word:

- 7-Zip opened it as a ZIP that starts at the first byte, and complains only of a cut-off archive or damaged
  headers. An archive found further in can be one of the damaged archive's own files.
- Nothing in it is encrypted, and it isn't one volume of several.
- Every entry has its own place in the file. The directory with a wrong offset fails this.
- `7zz t` then unpacks every file in memory. Every complaint is one Stow knows and names a listed file.
- At least one file matches its checksum.
- Leaving out the unproven files leaves out exactly those: a listing with the same exclusions proves it.

Each file ends up in one of three groups, kept apart in `ArchiveRecovery` and in the notice:

| Group | Meaning | What happens |
| --- | --- | --- |
| Verified | Contents match the stored checksum | Listed; compared again when extracted |
| Damaged | They don't match, or can't be unpacked | Left out, named |
| Undecided | No checksum was found, the method is unknown to Stow, or the name is shared with a file left out | Left out, named |

Found in the structure alone is never enough to be listed. Folders have no contents and are listed.

## What isn't, and why

- **Files with no header left.** Nothing says they existed, so the notice says files may be missing and never
  gives a total or calls the archive complete.
- **Names.** ZIP has no checksum for them. The notice says so. Reading them from the directory instead would
  need a parser, and the directory is what is damaged.
- **Files after a damaged header.** 7-Zip stops there. Searching on for signatures could present the contents
  of a stored inner ZIP as the archive's own files. The notice gives the number of bytes not read.
- **The last file of an archive with descriptors and no directory.** Its checksum is probably right behind it,
  but nothing that must follow it confirms so. It is named as unchecked.
- **Links and permissions**, when only the directory had them. A link then comes back as a text file with its
  target; the notice says so, and Stow won't install an app from any recovered archive.
- **Files that were deleted or replaced** in a ZIP updated in place by some tools can reappear when the
  directory is gone. They are real files from the archive, but older ones. Two with one name are both listed
  if both match, and both left out if either doesn't.
- **Encrypted and split archives, other formats, compressed TARs**: out of scope in #453, and unchanged. Since
  then, unencrypted RARs in one file are recovered the same way (`DamagedRARTests`).

## Where it applies

Only opening an archive to browse asks for recovery (`AppState.listForBrowser`, and reloading such an
archive). Extract Here, batch extraction, double-click extraction, Verify Archive, the Finder preview,
archives inside archives and Services report damage exactly as before: they act on a whole archive, and
nobody would see the notice.

- **The original is only read.** The engine gets a read-only handle, as ever; `EditableFormat` is nil, and
  comments can't be saved. Extract and Repack is the explicit way to a new archive. A Reload after a new
  download makes it editable again.
- **It never counts as complete.** `ExtractReport.isRecovered` makes `Extraction.Result.isComplete` false, so
  "move the archive to the Trash" can't follow, whichever way the files left.
- **Safety rules are the same code.** Names, links, collisions, disk space, containment and both audits work
  on the recovered listing like on any other. Left-out names reach 7-Zip in a file, taken literally.
- **Cost.** Reading everything takes as long as Verify Archive does; only damaged archives pay for it. It
  writes no contents to the disk, and Cancel on the opening card stops it.

## Checked

`ZipRecoveryTests` (22 tests): the 100 results above with exact bytes, an unchanged source and unchanged
strict failures; 12 awkward names left out literally; shared names; links; an unknown method; everything
outside the boundary failing as before; cancelling while 12 GB are being read, directly and through the
engine; damage that appears after opening; read-only, comments, reload and installing; and 210 mutants, none
of which yields bytes that didn't go in. `FuzzTests` now lists the way the Browser does, so the scheduled
long runs cover recovery too.

Not checked: the installed, signed app (the notice in the Browser and Glance, dragging files out, Cancel
during a long check). ArcZip 1.3.0's recovery was not run; its release notes only set the scope of #453.
