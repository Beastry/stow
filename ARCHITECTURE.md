# Stow architecture

How Stow reads archives, talks to Finder and installs things while staying sandboxed, and why it is
built that way. Build and test instructions are in [DEVELOPING.md](DEVELOPING.md).

## Archive engine

All archive parsing happens in `StowEngine.xpc`, a sandboxed XPC service that runs an official-source
`7zz` build with small Stow patches (LGPL — see `THIRD_PARTY_NOTICES.md`) as a child process inheriting its sandbox:
a Zstd-in-7Z decoder registration, and TAR pax reading fixes for archives made by the macOS `tar`
(binary attribute values, GNU sparse files, sparse members read from standard input).

- **Contract** (`Shared/EngineContract.swift`): versioned; requests and replies are JSON. No paths
  cross the boundary — Stow sends the archive as an open, read-only `FileHandle`, so the engine needs
  no access to people's files at all.
- **One message for each operation:** `listArchive` and `extract` carry everything they're about: the open files
  (one, or all parts of a split archive), their names, the bookmark of their clones and, for an extraction, the
  bookmark of the destination. Up to contract 11 the parts and bookmarks went ahead in messages of their own and
  waited in the engine for the request. A cancellation in between threw them away, and the request then failed or
  took the slow way without a word.
  - *Many files in one message work* as long as both processes may have them open: 10,000 arrive complete and in
    order, about 0.035 ms each. Past the receiver's limit the message still arrives without an error, but the last
    files in it are dead. So the engine raises its limit before it listens, and checks every file it's sent.
  - *The request always goes first, `cancel` second*, even when the task was cancelled before it started. What the
    engine is asked to stop it knows, so a cancelled operation always answers `cancelled`.
  - *The engine says which way it went* (`EngineRoute`, in both replies): whether it read the clones or a copy, and
    whether it extracted into the destination or has to stream. Stow goes by that, not by what it asked for. A
    bookmark that can't be used is no failure, only the slower way.
  - *A detour is one line in macOS's log*, with the reasons and without names or paths. Archives on another disk
    always leave one, so it's no sign of a fault by itself:
    `/usr/bin/log show --last 1h --predicate 'subsystem == "app.stow.Stow" AND category == "engine"'` (in zsh,
    `log` alone is something else).
- **Listings** (`Shared/PackedEntries.swift`): entries are packed as bytes, in the final reply too, since JSON
  took several times as long and twice the memory for 500,000 of them. Stow checks every length and mark, as
  the engine reads hostile archives. Entries go ahead 2,048 at a time while 7zz still lists; when those turn
  out to be the whole listing, the reply says only how many there were (`sentAhead`) and Stow uses the ones it
  has. When they don't (names repaired, another reading of the archive), the reply has all of them.
- **Reading without copying** (#508, `App/Engine/ArchiveClones.swift`, `Shared/ArchiveInput.swift`): Stow clones
  the opened file into a private folder of its own (`fclonefileat`), named like the archive, and sends the
  engine a bookmark of that folder with the open file. The bookmark lets the engine, and the 7zz it starts, into this
  folder and nothing beside it. On APFS a clone takes no time and no space, so opening and checking need no
  free space, and extracting only what the files take. Four things follow from it:
  - *A copy when it has to be.* Only a file on the same disk as Stow's container can be cloned. One on an
    external or network disk is copied, as every archive was before 0.1.24. A numbered set whose names Stow
    writes for 7-Zip (`ZipNames`) is joined into one copy first. Nothing ever writes to the file that was opened.
  - *The engine only reads from the descriptors it's sent.* The files are open to Stow, not to the engine. 0.1.24
    gave 7zz a link to `/dev/fd/N`, and opening that is a new access to the file, as `fclonefileat` from the
    engine is. The sandbox refuses both. For a file in Downloads, on the Desktop, in Documents or on an external
    disk, macOS first asks the person whether Stow may read the folder, and the engine hangs until they answer.
  - *It only shows in a sandboxed app that macOS hasn't asked about before.* Tests have their files elsewhere, and a
    copy signed again without its entitlements is allowed more. `scripts/check-protected-folder.sh` keeps them,
    uses a new name, and reads in macOS's log what was refused and asked. `theSandboxedEngineReadsStowsClone`
    has the engine list an archive that's only left in the clone.
  - *A file that changes.* `SevenZip.reading` compares each file's size and modification time before and
    after. Written to meanwhile, the operation fails with `changedOnDisk`, whatever 7-Zip made of it: TAR has no
    checksum that would tell. A file that was replaced, renamed or deleted is read to its end as it was. A
    write that puts the old size and time back isn't noticed; formats with checksums still fail on it.
- **Split archives:** Stow sends all parts in the one message, and 7-Zip finds them by name beside the
  first. Numbered parts (`.001`) are one file cut up: 7-Zip lists that file as an archive around the real one,
  a level both listing parsers skip. They can be cut from a ZIP, a 7Z or any TAR, and
  open from any part. 7-Zip doesn't read `.tar.lz4` and `.tar.lz`, and Stow's own readers take one file, so the
  engine joins their parts first, which takes the archive's size on disk. Nothing says how many there are, so the last one missing shows only as data that ends early: a TAR
  in parts that could be cut off is listed only when its whole stream reads. Only the end of an archive
  is shorter than its other parts, so a set with a short last part is damaged when it can't be read, and shows
  what a whole one would; with parts of one size, or one part, 7-Zip's words decide whether one is missing
  (`SplitArchive.hasEveryPart`, `canBeCutOff`). The parts of a RAR or `.z01` set each have headers of their own (#502).
  `LinkedSet` works out which files belong together from what they say, not only from their names. A RAR's
  last part says it's the last and a ZIP's says how many there are, so a missing part has a name.
- **Listing:** `7zz l -slt`, parsed into `ArchiveListing`, mapped into `Archive` with names shown
  where they would actually be written, plus listing-time Checkup findings. A size the archive doesn't
  store (BZIP2, Z, streamed RAR or LZ4) is `isSizeUnknown`, with `size` 0: totals say "At least", and nothing
  is worked out from it.
- **While open:** `ArchiveWatcher` hears of the file through a descriptor, which also says where it was
  moved, but the sandbox refuses to read it there. `EditSession` keeps a security-scoped bookmark from when the
  archive was opened and follows with that. Nothing is sent when a folder above the file moves, so it
  looks again when Stow comes to the front, and when a disk is connected, ejected or renamed. Half a second's
  wait tells a deleted or moved archive from one that another app is writing again: with a new file in the
  old one's place, that one is watched and counts as changed. The saved password goes along after the
  same wait. An app that takes longer to write the new file is followed to its old one. A disk connected again gives its files other
  identifiers, so size, date and contents decide whether it's the same archive.
- **Changed while open:** once a changed file has been left alone for half a second, `EditSession.onSettledChange`
  tells the window. With nothing unsaved, `BrowserModel.readAgainOnceIdle` waits until nobody is in the middle of
  something, lists the archive, compares the file's identity before and after, prepares everything off the main
  thread and swaps it in at once (`replaceArchive`). A file that changed meanwhile is read again later; one that
  can't be read is noted in `EditSession.unreadable`.
- **Before opening:** `ArchiveFile.check` tells a file that's gone (105) or empty (106) from a damaged one,
  before any folder is asked for.
- **Embedded ZIP compatibility:** after an unrecognized-input failure, listing, extraction and
  verification retry with explicit ZIP scanning bounded by the archive's size (`-tzip:s<size>b`).
  Recognized damaged archives and password errors are not retried. Checkup retains prefix/tail
  warnings; ZIPs with surrounding data are read-only so Save cannot discard unrelated bytes (#207).
- **Damaged ZIPs** (#453): opening a ZIP to browse accepts 7-Zip's own rebuilt list when the central
  directory or end record is damaged (`SevenZip.recover`). `7zz t` then reads everything; only files that
  match their checksums are listed, the rest are named in Checkup, and `ArchiveListing.recovery` makes the
  archive read-only and every extraction from it incomplete. Everything else that reads archives still
  reports the damage. The boundary and its reasons are in
  [the assessment](Handoff/zip-recovery-2026-12-22.md).
- **Damaged RARs** open the same way: one that was cut off, or has a damaged header, shows the files up to there that
  match their checksums. A RAR has no list of files, and its names and links have a checksum in each header. Hard links
  to and copies of a file that's left out are left out with it. Locked archives, sets and lone parts still fail. A RAR4
  that ends right after a file can't be told from a whole one: the mark at its end is optional.
  Upstream also stops without a word at a RAR4 header that makes no sense; `rar-damaged-header.patch` makes that an error.
- **LZ4** (#454): 7-Zip doesn't know the format, so the engine reads it itself (`Shared/LZ4.swift`):
  Stow parses the frame and checks its xxHash checksums, and macOS's decoder (`COMPRESSION_LZ4_RAW`)
  unpacks the blocks. A file counts as LZ4 by its first bytes, whatever its name, before 7-Zip is asked.
  It reads LZ4 frames (independent and linked blocks, one after another, skippable ones too) and the
  legacy frame; it refuses frames that need a dictionary. It holds one block (4 MB at most, 8 MB in
  legacy frames) and 64 KB of history. The system decoder accepts some blocks that are cut short, so each
  block's structure is checked first and must unpack to exactly the size that gives. A `.tar.lz4` runs
  the same pipeline as other compressed TARs, with this reader in place of the first `7zz`. Legacy
  frames and frames without checksums can hide damage, which Verify Archive says.
- **LZIP:** 7-Zip has no reader for it either, but knows the LZMA inside. `Shared/Lzip.swift` finds the members
  from the end of the file, where each says how long it is, passes their data to `7zz` as LZMA files through pipes,
  and compares size and CRC-32. It stands in `LZ4.read`'s place everywhere, TARs included. Members of up to 1 MB go to
  `7zz` together, up to 16 MB in one temporary ZIP: `tarlz --no-solid` writes one for every file, and 4,000 starts took
  17 seconds each time the archive was read.
- **Archives that end in another way than they should (`ArchiveEnd`):** a TAR without the empty blocks at its end, with
  a damaged header after some files, or with more files after its end mark opens with a caution, read-only, showing the
  files up to there. All of them are whole: a file cut off in its contents is damage as before. Extracting never
  counts as complete, so the original is kept, and Verify Archive says it. Inside gzip, XZ and the like the TAR reaches
  `7zz` through a pipe, where upstream says nothing of all this; `tar-stream-end.patch` makes it say the same as of a
  file. A gzip, bzip2 or XZ file with something other than zeros behind it (a signature, or a further stream that's
  damaged) is treated the same way. A compressed file with a TAR's name but no TAR in it opens as that one file.
  CPIO, LZH, ARJ and AR archives have no list of files either. 7-Zip stops at the first thing that isn't a file, and only
  notes "data after the end", also when that's a damaged header or a second archive (`filesInARow`). Anything but padding
  there counts as an end like those above. In other formats it's "Extra data after the archive", which is left out.
- **TARs that aren't as 7-Zip expects them:** of several files with one name (`tar -r`) the last one is
  shown and extracted (`replacesRepeats`), unless replacing could lose another file. Names that aren't UTF-8
  come as U+EF80–U+EFFF, one for each byte (`addStoredNames`), and are read like those in a ZIP without the flag.
  `tar -C Docs .` on a Mac keeps the top folder's details as `._.`; they go to the folder Stow makes for the contents.
- **Extraction:** the engine extracts with `-bsp1` progress, and removes links that point outside and
  device files. Then Stow has the files in private staging on the destination volume, audits them again, and publishes with an exclusive rename.
  Rollback removes unchanged owned output and reports locations it cannot safely clean up.
  - *exFAT, FAT and servers have no exclusive rename.* There Stow takes the name first, with an empty folder or
    file of its own, and renames onto that (`ExclusivePublication.move`): macOS never replaces a folder that has
    something in it, and an empty file is looked at again right before. Up to 0.1.26 everything was copied a second time
    instead. That lost against links, refused FAT altogether, and took ten times as long with many small
    files. The copy is still there for an item from another disk, and where a folder can't be replaced at all;
    its partial output is visible while it's written. Up to 0.1.28 it failed on exFAT and FAT disks of 1 GB and
    less (seen on disk images in macOS 27.3; from 2 GB on, and on a real 512 GB one, it worked). A file gets another
    number (inode) there with its first bytes. On small disks that shows at once, and Stow took the file for somebody
    else's. What's under the name is now compared with the file Stow has open.
  - *Accented names on exFAT* (`ExFATNames`). macOS lists them in one spelling and deletes them only under the one
    they were written with, so a folder with "Über uns.md" from an archive in it could be renamed but not deleted,
    and Stow's staging stayed behind. Everything gets the name it's listed under before it's put in place.
  - `scripts/stress-full-disk.sh` has both kinds of stick, and `check-release-build.py` drives the finished app on them.
    Servers have only been reasoned about.
  They get to that staging in one of two ways (`Extraction.stage`):
  - *Right into it.* Extract All, Extract Here and extracting a selection to a folder write each file once. Stow makes an empty
    folder in its staging and lets the engine into it with a bookmark in the request, as for
    the archive. When the engine is done, Stow renames the folder, and the engine can't get at it any
    more: its access is to the place, also through a folder it has open. (A file it had open for writing it could
    still change, but what's in the files is up to the archive anyway.) The engine has the entitlement
    `files.user-selected.executable`, which gives access to nothing, but without it macOS marks what it writes
    as "created by a sandboxed app" (see *Why staging lives in the destination*).
  - *Through its own container.* The engine extracts there and streams the folder to Stow over a pipe as an Apple
    Archive. That writes everything twice, and until the engine's copy is gone it needs the room twice. It's
    for another disk than the container's, where names, links and details can have other rules and each
    disk is written to once anyway, for paths over 250 bytes, for what's opened from Stow's container, which needs the
    mark, and for what's installed: between the check of an app's signature and its installation, nobody but
    Stow has had the files.

  Files that share their contents in a TAR (hard links) have contents of their own either way, so changing one
  doesn't change the other. `WriteOnceTests` compares the two ways. Cloning files out of the engine's container isn't possible: the sandbox
  keeps Stow out of it (`fclonefileat` fails with EPERM).
  7-Zip refuses links that go through another link, as in frameworks and Linux libraries, and links with
  "..". Stow makes those afterwards (`ContainedLinkRestoration`): only what the archive's own listing confirms,
  through directory handles that follow no link, and only when the target is there and inside. The rest,
  and hard links to symbolic links, stay out and are reported. 7-Zip's `-snld10` would make them itself,
  but also links *through* links, which lets a TAR write outside the folder. The audit comes too late for that.
- **A name that says TAR.GZ and a file that isn't one:** browsers unpack a download on the way and keep its
  name. The first bytes decide (`Prepared.start`), for listing, extracting and verifying alike.
- **Checking** (#447): Verify Archive and the background disk image check are one engine request
  (`testOnly`, `SevenZip.test`); editing uses the same test for passwords, and packing runs its
  own `7zz t` on what it just made. `7zz t` reads everything and nothing is kept. Compressed TARs
  go through the extraction pipeline, so the stream's checksum and the TAR's end are both read.
  7-Zip only reports what went wrong, so a listing afterwards tells what there was to compare
  (`IntegrityReport`: per file, per stream or per disk image block; all, some or none). For an encrypted
  RAR5 it lists no checksums, only that there are some, and compares them all the same. It says
  “Wrong password?” for any encrypted file that doesn't decode; the engine calls it damage when
  another file opened with the password, the names did, or the format would have refused a wrong
  one. `ArchiveCheck` identifies the file (every part of a split archive) before and after and
  drops the result when it changed.
- **Containment** (`Shared/PathContainment.swift`): `../`, absolute paths and outside-pointing
  links are kept inside the destination; tests pin the rules to the bundled 7-Zip build.

## Finder, Quick Look and Services

- **Quick Look** (`QuickLook/`, view in `Preview/`): Space on any type Stow registers shows the file
  tree, sizes, format, encryption and a one-line Checkup, with *Open in Stow*. List only, 3 s
  timeout, fallbacks for encrypted names and slow listings. Quick Look extensions may not launch
  processes and don't find the services in the app's `Contents/XPCServices`, so `StowEngine.xpc` sits in
  a framework that the app and the extension both load, and the extension sends it the file as a handle,
  exactly like the app does. See [One engine for the app and Quick Look](#one-engine-for-the-app-and-quick-look).
  - *Open in Stow goes through the engine as well* (`EngineXPCProtocol.openInStow`). A preview may open nothing:
    its sandbox has no `lsopen`, so `NSWorkspace` and the extension context refuse a file, a link and an app alike,
    with "a miscellaneous error" and nothing on screen. The button did nothing up to and including 0.1.27. The engine is an
    ordinary sandboxed service, which may. It opens the Stow.app it's in, and only that. The preview sends it
    a bookmark of the file, and says so when Stow couldn't be opened.
  - *Only where the panel's own button doesn't open Stow.* The extension asks Launch Services for the file's app,
    which its sandbox allows (`PreviewViewController.isOpenedByStow`). When it can't tell, the button is there.
  - *Such an archive is Stow's to read, not to replace,* because a preview has no more than that to pass on. Finder's
    own open gives both. So saving asks for the folder first (`ArchiveSaver.needsFolder`), and Open Recent
    keeps a read-only bookmark, the only one macOS makes then (`RecentArchives.bookmark`).
- **Finder menu** (`FinderSync/`): Extract Here, Extract To… and Open in Stow for archives, Compress with Stow…
  for everything else; Quick Compress, Verify Archive, Add to Tray, and Compress for archives can be turned on. Settings › Finder & Permissions
  decides which actions show, and in what order, for files, one archive and several archives (see
  [The Finder menu's layout](#the-finder-menus-layout)). External drives are opt-in.
- **Services**: Stow: Extract Here, Extract To…, Quick Compress, Compress…, and Send to Stow.
- **Activation on a Finder open**: Launch Services makes Stow active, and its key window is raised,
  about 50 ms before the `odoc` event arrives. `OpenActivation` notes the window order as Stow is
  about to become active. When the open only extracts, it puts Stow's windows back and yields
  activation to Finder (#413). An open that starts Stow arrives while it launches, about 130 ms
  before AppKit first posts `willBecomeActive`, although Stow is already active; there is nothing to
  put back then, and Finder becomes active straight away (#421). `NSApp.activate()` is refused after
  that, so a question comes forward through Launch Services instead
  (`ApplicationLifecycle.comeForward`). The Finder menu can say it up front: Extract Here opens its
  hand-off without activating Stow, as do Quick Compress and Add to Tray, and Extract To…, Open in
  Stow, Compress… and Verify open theirs with activation (`HandoffAction.bringsStowForward`, #417).
- **Coming forward**: when Stow is opened again while it runs, the Dock brings all of its windows forward.
  From anywhere else (Spotlight, Finder, `open`) macOS only brings the key window, and while the Tray is open
  that's the Tray: Stow was active, and the archive stayed behind the other app. So
  `applicationShouldHandleReopen` brings Stow's front window forward itself, looking past the panels that
  float over other apps. Every window, Glance too, comes up through `ApplicationLifecycle.presentWindow` or
  `bringForward`, which reopen Stow through Launch Services when macOS turns `NSApp.activate()` down.
- **File types**: Settings › File Types sets Stow as the default per type, remembers the previous
  app and switches back. macOS confirms each change in its own dialog.
- **Archive windows**: every archive has a session (`AppState`) and an AppKit window
  (`ArchiveWindowController`) of its own, whichever was opened first. The session that owns the others
  belongs to the welcome and holds no archive, apart from the design scenes' and some tests'. What runs beside an
  archive (packing, extracting several, checking) is a `SessionWork`: it goes along from the welcome to
  the archive opened there, and back once that window has closed. Until 0.1.26 the first archive shared
  the welcome's session and had a SwiftUI window, so every rule about closing existed twice, and most
  faults were in only one of them. `WindowSequenceTests` checks that an archive ends the same either way.
- **Login item & residency**: `SMAppService` remains opt-in. Enable Tray to keep a menu-bar resident
  after normal windows close; with Tray disabled and no pending work, Stow exits. A resident Stow
  gives back what it holds for windows shortly after the last one closes (hidden panels, cached
  previews and images, the engine's connection, then free pages; `ApplicationLifecycle`), and
  its caches under memory pressure. SwiftUI keeps a closed window for its next opening: Welcome,
  Welcome to Stow and Settings swap their content for an empty placeholder a second after they
  close (`ClosedWindows`); the new-archive window lets go of its draft instead, as SwiftUI goes on
  laying out its toolbar items while it's hidden. An archive's window isn't SwiftUI's
  (`ArchiveWindowController`) and goes with its session. StowEngine exits a
  few seconds after its last connection goes (`IdleExit`); launchd starts it again for the next
  operation. From 0.1.16 to 0.1.19 Stow quit instead and kept the Tray in a small menu-bar helper
  (#393). It saved about 17 MB but made two processes share one icon and one drag, so it was
  removed (#440); memory is kept low within the app (#441) and measured with
  `scripts/measure-memory.sh` (DEVELOPING.md).

### The Finder → Stow hand-off

The Finder extension never opens files. It posts the selection (action + paths) under a random
128-bit token and opens `stow://handoff/<token>`; Stow takes the request once and refuses unknown,
reused or older-than-60-s tokens and any other URL shape. No path ever travels in a URL, so a web
page that opens `stow://…` can't make Stow do anything. In builds signed with Stow's Team ID the
mailbox is a file in the App Group container (`Handoff/AppGroup.swift`), which the Tray helper of
0.1.17–0.1.19 also used (#393). macOS refuses group containers to builds without a Team ID (ad-hoc
builds get `EPERM`), so those use a private named pasteboard, which works between any sandboxed
processes and which `releaseGlobally()` makes single-use. A post that fails on the container falls
back to the pasteboard, and Stow takes a token from both, so the token rules (`HandoffMailbox`) are
the same either way. The signature decides, not a probe of the folder: in a signed, sandboxed Stow
`access(W_OK)` on the container fails with `EPERM` even though writing there works, and that check
kept every release up to 0.1.16 on the pasteboard (#431).

A request is untrusted input until it's checked: at most 16 MB and 8 levels of JSON, a known action,
an action that fits what was selected (`HandoffAction.applies(to:)`), and a `ref` of at most 128 bytes
exactly when the action needs one. Anything else is dropped like an unknown token. A `ref` is only ever
looked up in Stow's own list; it's never a path or a bookmark.

### The Finder menu's layout

`FinderMenuLayout` (`Handoff/`, #451) holds what people chose in Settings: the actions for each of
three selections, in order, each on or off, and whether they sit in one Stow submenu. Packing presets
(#448) and favorite folders are items like the others: the action `compressWithPreset` or
`extractToFolder`, with the preset's or folder's `id` as `ref`.

| Selection | What counts |
| --- | --- |
| `files` | Anything else: files, folders, or archives together with files |
| `archive` | One archive by name, or selected parts of one split archive, its first part included (`.001`, `.part1.rar`, `.rar`, `.r00`, `.zip` or `.z01`) |
| `archives` | Several archives |

Only names are looked at. The extension never opens an archive, reads a password or asks for folder
access, since that would hold up Finder's menu.

```json
{"version":1,"submenu":false,
 "files":[{"action":"compress","isOn":true}, …],"archive":[…],"archives":[…]}
```

- **Storage.** The app keeps the layout under `FinderMenuLayout` in its defaults; the key is absent
  until someone changes the menu, so everyone else keeps the standard one. It publishes the layout
  with the external-drives switch (`FinderMenuSettings`), through the same App Group file and
  pasteboard as before, and leaves out what it can't do now: Add to Tray while the Tray is off.
- **Presets and folders.** The layout stores identifiers, never names, so a rename needs no edit. What's
  published adds `presets` and `folders`, lists of `{"id":…,"name":…}` for the ones in the menu and no
  others, and it's published again when one of them changes. `"isDirect":true` on a preset says that
  picking it asks nothing (#567), so its name has no ellipsis and Stow isn't brought forward; an older
  extension ignores it. A new preset is listed in Settings, off, and
  changes nobody's menu; a new folder is turned on, since people add it for this menu. A deleted one is
  left out at once and dropped from the stored layout at the next edit; while its list can't be read, its
  place is kept. The extension refuses names Stow wouldn't write.
- **From the menu item to the request.** Finder sends an item back as its title, state and selector
  name, without the objects it carried. So the identifier is in the selector (`FinderMenuCommand.selectorName`,
  in hex), and the extension adds that method when it's asked for (`resolveInstanceMethod`). Nothing is
  remembered from when the menu was made.
- **Icons.** An item's icon reaches Finder as TIFF data, which can't say that it's a template image, so
  Finder shows its pixels as they are. The extension draws each symbol in the menu text's color, black
  or white, and asks macOS for light or dark again for every menu (#489).
- **What a preset does.** The Pack window opens with it (`PackRequest.preset`), so the name, the folder and
  a password are seen before anything's written. If it was deleted in the meantime, the window opens
  without one and says so. One that packs at once skips the window (Packing presets › Packing at once). What
  the extension was told decides only the item's name: the preset as it's saved now decides what happens.
- **What a folder does.** `FavoriteFolders` (`App/Model/`) keeps up to 20 folders people chose in an Open
  panel, each as a path to show and a security-scoped bookmark, under a defaults key of its own. The
  extension gets the name only; two folders with the same name are published with the folder they're in.
  `PackDestinationAccess` opens the bookmark for as long as the extraction runs, Try Again included, and
  follows a folder that was moved. One that's gone, in the Trash, on a disk that isn't connected or no
  longer allowed is never replaced by another: nothing is extracted, and Stow offers the panel.
- **Limits.** 256 KB, 8 levels of JSON, 128 actions per selection, 64-byte action names. A list that's
  too long is cut; a duplicate, or an action that doesn't fit the selection, is ignored; an action
  that's missing is added at the end, off.
- **Later actions.** An action this version doesn't know keeps its place in the stored layout and
  isn't shown, so a new action needs no new `version`. A different `version` isn't guessed at: Finder
  shows the standard menu, and Settings says the menu can't be read and keeps it until Restore Defaults.
- **Two versions at once.** Finder can keep an old extension running until it's relaunched. One from
  0.1.22 or earlier reads only the external-drives switch and shows its fixed menu, whose requests
  Stow still takes. A newer extension that finds settings from an older Stow shows the standard menu.

### Sandbox and Finder actions: why Stow asks once per folder

Extract Here and Quick Compress write next to the original, which a sandboxed app can't do by
default. Options considered:

| Approach | Verdict |
| --- | --- |
| Full Disk Access as a default prerequisite | Rejected: broader privacy access than archive actions need; it does not remove sandbox restrictions |
| Remove the main app sandbox | Not chosen: retain scoped access and the separate sandboxed engine |
| Access granted through the extension | Not available: the Finder Sync extension is sandboxed too and receives paths, not file access it could hand on |
| Temporary-exception entitlements for home or `/` | Rejected: the same as no sandbox for people's files |
| **One-time folder grant** | **Chosen** |

The first time an action needs a folder Stow can't write in, Stow shows an Open panel already
pointing at that folder and says why ("Choose Allow to let Stow extract … here — and next time,
anything in this folder"). Allow grants that folder and everything inside, kept as a
security-scoped bookmark; picking a different folder uses it once and remembers nothing.
Settings › Finder & Permissions lists every grant with Forget. A grant on a disk that isn't
connected is kept until the disk is back: its bookmark fails to resolve exactly like a deleted
folder's, but still names its volume. Requests that need a folder at the same time ask one after
another, so one answer can serve both. A read-only disk isn't asked for: the action fails, and its alert
offers another folder. Services and opened documents already
normally give Stow read access to the files themselves. When an archive open is denied (including
files passed from another app), Stow offers the system picker at its source folder. Select that
folder to remember access, or select only the original archive. Folder access includes read/write
access to files and subfolders; Stow verifies the archive is readable before saving the grant and
continuing the open. If access is still denied, it explains how to open an exported copy.
Remove forgets the saved folder bookmark; existing file grants or macOS permissions may remain.
See the [source-access plan](Handoff/source-file-access-plan.md) and its separate native acceptance.

**Tray rows and renamed files (#393).** A drop's grant follows the *path*, not the file: measured in
a sandboxed probe given a real file extension (macOS 27.2), a renamed original can't be read, while
whatever is later saved under the old name can. So each Tray row records its file's volume (UUID
and mount) and file number when added, and `TrayLocator` finds it by number (`fsgetpath`) when the
Tray shows, is clicked back into, a disk comes or goes, and before every action. A security-scoped
bookmark made at drop time supplies access after a rename, but only when it resolves to that same
file: once another file takes the old name, bookmark resolution prefers the path. A file that's gone
with something new under its name is taken as saved in place (apps save by swapping in a new file),
as Finder aliases do, unless that is another row's file. Hard links share a file number, and
`fsgetpath` answers with any of their names: each gets a row, which keeps its own path. Rows that can't be used are kept, marked, and left out of actions only after
asking; see DESIGN.md › Files that can't be used.

## Installing from a sandbox

Stow stays sandboxed (user-selected files only) and asks for the narrowest access each install needs:

- **Where installs go.** The first install into /Applications, ~/Library/Fonts or a disk image's
  "drag here" folder opens an Open panel already showing that folder; choosing **Allow** grants that
  one folder, kept as an app-scoped security-scoped bookmark (`App/Install/FolderAccess.swift`,
  entitlement `files.bookmarks.app-scope`). Settings › Installing can forget a grant. No helper
  tool, no Full Disk Access. Accounts that can't write to /Applications are told so.
- **Why staging lives in the destination.** macOS marks files a sandboxed app writes into its own
  container as "created by a sandboxed app" (quarantine flag `0x0080`), and Gatekeeper then refuses
  to run them. Stow therefore stages each extraction in a hidden `.stow-staging-…` folder inside the
  folder you chose (entitlement `files.user-selected.executable`), audits it there and publishes
  without replacing existing names. Installer packages are unpacked the same way beside the archive;
  Stow doesn't quit by itself while Installer has one, and leaves it there when it's told to.
  `WorkFolders` lists these folders while they exist, with a bookmark, and the next launch removes
  what a crash or a power cut left, or what was on a disk that went away. One that was moved along
  with the folder you chose is removed where it is now. It does the same for the file a save writes
  beside an archive on a disk with no replacement folder (`.Name.zip.stow-saving-…`), unless the
  archive itself is gone: then that file can be the only copy, and stays.
- **A drop gives Stow one name, not the folder.** What's dragged out of an archive into a folder Stow has no
  access to can't be staged there, so it's staged in the system's replacement folder, where every file gets that
  mark. Up to 0.1.28, Stow then copied it over, and macOS's copying functions bring the mark along, whatever they're
  told to copy: dragged apps and scripts couldn't be opened. `DropPublication` moves each file by itself, which takes
  the mark off on APFS and HFS+ (not from what's inside a folder that's moved as a whole), and writes it anew on
  other disks; on exFAT and FAT, a move keeps it. Each
  file gets the download's mark as it arrives. Measured in macOS 27.3;
  `scripts/check-release-build.py --only dragging` shows it with a finished app.
  A large archive is on show while it's still being read, so a drop waits for the whole listing first
  (`DragOutController.waitForListing`); a folder would arrive with only part of its files otherwise.
  Every file dropped is an extraction of its own. They take turns (`DropTurns`), and both ends of a pipe wait on
  threads of their own (`OwnThread`): up to 0.1.28, a few hundred files at once took up macOS's shared thread pool,
  which the messages between Stow and its engine need, and Stow stopped for good.
- **What Extract and Repack extracted goes with its request.** `AppState.packRequest` removes the
  folder when the request ends (cancelled, replaced, its window gone) and quitting removes the rest.
  A pack that has begun owns it until it's done or can't be tried again. Not the sheet: SwiftUI
  calls a closed sheet's `onDisappear` only when the next one opens.
- **Replace is for what was there before.** Archives of one batch or Finder request, and items or
  fonts chosen together, can share a name. `Placement` and `ConflictPolicy` know what the same
  request has just put in place and number the later one instead of trashing the earlier.
- **Gatekeeper still runs.** Before installing, Stow checks the app's code signature and
  notarization (`App/Model/CodeSignature.swift`) and asks before installing anything unsigned,
  ad-hoc signed, not notarized, broken or signed with an unknown certificate. Files written into a
  folder you chose aren't quarantined by the sandbox, so — like Archive Utility — Stow carries a
  downloaded archive's quarantine over to what it installs or extracts (through Launch Services'
  quarantine properties; a raw `setxattr` is refused). In a folder you chose, macOS drops the flag of
  the file or app that is renamed, though not of what's inside a renamed folder. So the contents of
  folders are marked in staging, where nobody sees them, and a file or app that is published by itself
  right after its own rename (`ExclusivePublication.Options.mark`), before the next one follows. On exFAT
  and FAT, and in Stow's own container, a rename to another name drops nothing, so tests can't show this:
  `scripts/check-release-build.py` looks at the marks. Explicit app installs then use Apple’s `fcopyfile` with
  `COPYFILE_RUN_IN_PLACE` to keep quarantine while allowing the app to run from its installed
  folder. Otherwise even an app in /Applications can run from a temporary read-only location,
  preventing self-updates. Only the installed bundle’s quarantine is updated; ordinary extraction
  keeps its usual translocation behavior. If preparation fails, Stow reports the Finder move
  needed to finish. Gatekeeper still checks quarantined apps on first launch. Removing quarantine
  entirely remains an opt-in setting ("Remove the quarantine flag").
- **Disk images are never mounted.** The engine reads HFS+, APFS and ISO images directly, so a DMG
  is browsed read-only with nothing attached to detach.
  A patch gives hard-linked HFS+ files their contents; without it 7-Zip writes them empty and reports
  success. An image whose volumes 7-Zip can't open (ExFAT, or several of them) would list as raw partitions
  and is refused instead, with Finder as the way out.
- **Disk images with a password (#84).** `hdiutil create -encryption` and `diskutil image create
  --encrypt` mount a scratch image, which the App Sandbox refuses, so Stow makes a plain image and
  encrypts it with `hdiutil convert -encryption AES-256 -stdinpass`. The password goes through a pipe
  and never into the arguments, which every process can read. The staged files and the plain image stay
  in a private folder in Stow's container, never beside the destination, and are removed when packing
  ends, or at the next launch after a crash. A small disk needs room for them.
- **Disk images on a disk without permissions** (exFAT, most servers) are staged in that private folder
  too: copies staged beside the destination would all lose their permissions, and the image with them.

## Quitting

macOS keeps delivering files and Finder requests while Stow waits for the answer to a question on the
way out, so `AppDelegate` looks for running work again after the last one, and stays open for it.
Code in a task or a main-queue block quits with `ApplicationLifecycle.quit()`: `NSApp.terminate` waits
inside the call for those answers, and from there it would hold up the tasks that ask.

## Extract commands

In Browser and Glance, File › Extract (⌘E) extracts the selection. File › Extract All
(⇧⌘E) extracts the whole archive without clearing the selection, even when Glance's
selection Actions hide the Extract All button. Extract All waits until listing or a
running step finishes and is unavailable when another window or a sheet is active.

## First run and Settings

A skippable Welcome to Stow checklist introduces archives, file types, the Finder
extension and Tray (⌥⌘T). Skip or Get Started finishes it; Help › Welcome to Stow reopens it.
Resetting preferences keeps first-run completion remembered.

Stow has a Settings window (⌘,): a sidebar of General, Extraction, Installing, Packing, Actions,
Glance, Previews, Passwords, File Types, Finder & Permissions, Advanced and Licenses pages, beside one
scrolling page. Tray has its own settings page and master enable switch. The host lives in `App/Settings` and reuses the extraction and
installing forms in `App/Options`. Advanced can clean preview caches and reset preferences. The keys and their defaults are listed in
[DEVELOPING.md](DEVELOPING.md#settings-keys).

## Size

What fills the app, and what was tried (#515). MB are 10^6 bytes; everything is there for Apple silicon and
Intel. `scripts/verify-app-bundle.sh` fails above its limits for the app and the DMG; raise them there when
something is worth its size.

| MB | 0.1.23 | 0.1.25 | Now |
|---|---|---|---|
| Stow, the app's own code | 24.2 | 25.2 | 25.2 |
| `7zz`, twice until 0.1.25 | 12.2 | 9.9 | 4.9 |
| `StowEngine`, twice until 0.1.25 | 5.8 | 6.3 | 3.2 |
| Source of the modified `7zz` | 3.3 | 1.6 | 1.6 |
| Sparkle | 2.5 | 2.7 | 2.7 |
| App icon and pictures | 2.0 | 2.0 | 2.0 |
| String tables, five copies until 0.1.25 | 2.0 | 0.9 | 0.8 |
| Code of the Quick Look and Finder extensions | 1.7 | 1.9 | 1.9 |
| Everything else, with the engine's framework | 0.1 | 0.1 | 0.2 |
| **App** | **53.9** | **50.7** | **42.5** |
| **DMG** | **28.4** | **19.0** | **16.0** |

- **Every `7zz` loses its symbol names** as it is embedded, before it is signed. The one with names goes
  into the release's dSYMs archive, where it reads crash reports of the shipped one (same UUID).
- **The source of the modified `7zz`** is in the app once, in `Contents/Resources`.
- **String tables are binary property lists** (`STRINGS_FILE_OUTPUT_ENCODING`), half the size of the UTF-16
  text Xcode writes for the Mac. The app, the engine and both extensions each carry the whole table.
- **The DMG is compressed with LZMA** (`ULMO`), which macOS opens since 10.15. Sparkle and Homebrew leave
  opening it to `hdiutil`. `package.sh` makes it in two steps: `hdiutil create` leaves gaps in a compressed
  image, so the same app came out between 18.5 and 23.0 MB.
- **`-Osize` stays off.** It takes 14% off Stow's own code (about 4 MB), but with 150,000 files sorting took
  about 45 to 70% longer, building the search index 45% and reading the listing 35%.
- **Dead-code stripping stays off.** It found 0.1 MB: Swift keeps what might be looked up at run time.
- **The app icon's bitmaps stay** (1.9 MB). `actool` adds them beside the layered icon, and
  `--enable-icon-stack-fallback-generation=disabled` changes nothing for the Mac.

### One engine for the app and Quick Look

An extension looks for XPC services in its own bundle and in the frameworks it has loaded, not in the app's
`Contents/XPCServices`. Until 0.1.25 it therefore had a copy of the engine, 8 MB. Now the engine is in
`Contents/Frameworks/StowEngineHost.framework`, which the app and the extension both link. Each still gets
an engine process of its own, with the same sandbox as before.

- **The framework has to be loaded, not only linked.** The service's name is in it (`EngineHost.serviceName`),
  so nothing can connect to the engine without loading it. `verify-app-bundle.sh` checks both binaries, and
  that there is one engine.
- **Stow doesn't start without the framework,** as it never did without Sparkle's. Both are signed with
  Stow's own certificate, which the hardened runtime insists on.

What else was tried on macOS 27.3, with a small sandboxed app and a Quick Look extension of its own, ad-hoc
signed, outside `/Applications`:

| Way to share | Result |
|---|---|
| A small service in the extension runs the app's `7zz` by its path | The sandbox hides the file. Its rules allow it only under `/Applications`, so previews would depend on where the app is |
| A symbolic link in the extension to the app's service | The extension didn't start (two tries), although `codesign --verify --deep --strict` accepts the app |

## Updates

Stow updates itself with [Sparkle](https://sparkle-project.org) 2 (Stow › Check for
Updates…, and General › Updates in Settings). The feed is the `appcast.xml` on the latest
*published* GitHub release, and each update DMG is EdDSA-signed with Stow's own key (public half
`SUPublicEDKey` in `project.yml`) as well as Developer ID–signed and notarized. Stow stays
sandboxed: Sparkle's downloader service fetches the feed and the update,
and its installer service replaces the app; a restart into an update waits until extracting,
packing or opening finishes (`App/Updates`). Sparkle takes no check by hand while it checks or
downloads by itself, so Stow keeps the request and makes it right after (`UpdateCheckRequest`). Debug, ad-hoc, test and `-Stow…` demo runs never
start Sparkle, so they never contact the update feed or show an update prompt.

The Tray isn't saved across a quit, except one Stow makes to relaunch itself (#437, #440): Install
and Relaunch, where Sparkle calls `updaterWillRelaunchApplication` before its installer quits Stow,
and a language restart (`AppRestart`). Once the quit checks pass, Stow writes the Tray's rows, with
their bookmarks, to a file in its container that only it can read (`TrayRelaunchCheckpoint`), and
the new Stow takes them back at launch and deletes it. A file older than ten minutes is ignored,
so a relaunch that never happened doesn't bring rows back later. An ordinary Quit still empties
the Tray.

Stow 0.1.16–0.1.19 held the Tray in a menu-bar helper while quit (#393), and an update can leave
one running, holding rows, with its bundle gone. Stow can't open it to ask for them, so while one
runs it keeps its own icon out of the menu bar; the helper's next click, held drag or menu item
sends its rows to Stow as before, and Stow's icon comes back once the helper exits
(`LegacyTrayAgent`). That code, and the packet format in `TrayHandoff.swift`, can go once updates
from those releases no longer matter.

The main app has the network-client entitlement required to launch WebKit for system
Quick Look Office/HTML previews, including local documents. Without it, the renderer fails
to launch and a small DOCX can spend roughly a minute spinning before showing only file
information. This permits network access in the UI host and its system web renderer;
it is not a promise that previewed HTML or linked document resources stay offline.
The archive engine, its 7-Zip child and the Finder/Quick Look extensions keep their
existing sandbox and network restrictions. See the
[preview investigation](Handoff/preview-performance-2026-11-18.md) for the controlled
reproduction, remaining performance work and release integration.

## Editing in another app

*Edit in Another App* (#449) opens a file from the archive in an editor. What's saved there comes back as an
unsaved change in Stow, which Undo takes back and Save writes. Stow never writes the archive by itself.
Ordinary Open and previews stay read-only. The code is in `App/ExternalEdit/`.

**Which files.** Regular files, in any folder, of a standalone ZIP or 7Z that Stow can edit, encrypted
ones included. Archives inside archives, split archives, TARs, ZIPs with other data around them and names in
an unknown encoding keep the read-only Open. So do apps, installers and archives as entries.

**The working copy** (`WorkingCopyStore`). One private folder per edit, in Stow's container, outside the
preview cache, so neither its limit, Clean Up nor the idle trim touches it:

```
Application Support/Working Copies.noindex/<UUID>/
    Record.json          which archive and entry, digests, the editor. Never a password
    Document/notes.txt   the file the other app has open, and whatever editors save beside it
    Versions/<UUID>/…    each save as it was read; never written again
```

- The folders are `0700`, out of Spotlight and backups. The document keeps the entry's own permissions, since
  Save packs them. It's always quarantined: the sandbox marks what Stow writes in its container, as it does
  previews, and where it doesn't, the archive's own mark is carried over. Save never packs the mark.
- They can hold decrypted files, so a copy goes as soon as nothing needs it: when its archive's window closes
  (a closed Glance counts, though it keeps the archive) and the editor isn't running, when the editor quits
  after that, or at the next launch. One that holds something undecided, a change that isn't in the archive or
  a file saved beside the document, stays until someone decides. `WorkingCopy.removeIfDone` is the only way out
  for a folder an editor has had, and it looks at the disk first.
- All of them together may take 2 GB. Above that, a new edit is refused; a save into one that's already open
  never is. Each file keeps up to 20 saves to undo. Past that, or above the limit, a new save takes the
  place of the last one instead of adding a step.

**Noticing a save** (`WorkingCopy`, `FolderWatcher`). Stow watches the folder, because editors often write a
new file and swap it in. After half a second of quiet it copies the document, checks that the file didn't
change meanwhile, and compares SHA-256 digests. Bytes it has already dealt with are ignored, so nothing is
staged twice, and Stow never writes to the document itself. A renamed document is followed, also after a
relaunch (the record has its file number); one that's gone is waited for. Stow also looks when it becomes
active and before Save, closing and quitting, so a save made a moment earlier counts.

**Files saved beside it** (`SavedBeside`). Save As… and Duplicate often offer the document's own folder, and a
change of format can write a second file, or a package such as `.rtfd`, and leave the original or remove it.
Such a file isn't the entry any more, so Stow never puts it into the archive by itself. It's offered in the
bar and in Recovered Edits with Export… and Discard, and to add it to the archive, export it and drag it in.
A decision counts for the file as it was then: saved again, it's offered again. What editors leave for
themselves isn't offered and goes with the copy:

- never offered: `.DS_Store`, `._name`, Office's `~$name` up to 1 KB, `.~lock.name#`, `.name.swp` and its kin,
  `.name.un~`, links, and folders without files;
- not offered while the file they belong to is there, since without it they may be all that's left: `name~`,
  `name.~1~`, `#name#`, safe-save files `name.sb-xxxxxxxx-xxxxxx`, `.dat.nosync…` and `~WRL0001.tmp`.

The rules are narrow on purpose: any other file is offered rather than deleted.

**Staging** (`ExternalEdits`). A save is one `replace` in the root `EditSession`, named “Edit “notes.txt””
for Undo. Repeated saves of a file count as one change but undo one by one. The change points at the copy in
`Versions/`, never at the live document, so Undo, Redo and Save get exact bytes. Selection, folder and
window stay as they are.

**Conflicts.** A copy knows which content it came from: the entry in the archive as opened, or one of its
own saves. If the entry now holds anything else, was renamed or deleted, or the archive changed on disk, Stow
asks on that archive's window: Cancel, Replace, or Keep Both (the default). With the entry gone there's nothing
to replace, so it offers Add Back. An older editor window therefore can't overwrite a newer version unseen.
Cancel, or a window that can't show the question, leaves the edit waiting in a bar under the files. A question
that was put off isn't asked again by itself, and nothing is staged into an archive that has no window.

**Editors** (`EditorApps`). The menu lists only apps that declare the Editor role for the kind of file. A
script's usual app is Terminal, which would run it. *Other…* takes any app.

**Nothing is lost.** A save that can't be read or staged, a full disk for one, stays in that bar with Try
Again, Export… and Discard. A failed Save keeps the staged changes as before. Closing or quitting with such an
edit, or with a file saved beside the document, asks: keep it for later, discard it, or cancel. Exporting or
discarding counts only for the save that was on show; one that arrived meanwhile still waits. Install and
Relaunch and the language restart go through the same check.

| When | What happens to the copy |
| --- | --- |
| Save, Save a Copy, Don't Save, Reload | What's staged is settled; its versions are deleted, the document stays linked |
| The archive closes, editor still running | Watched without a window (`WorkingCopies`). A later save, or a new file beside the document, waits in Recovered Edits |
| The editor quits after that | Deleted, unless something in it is undecided |
| A file beside the document is exported or discarded | Remembered as decided; it goes with the copy |
| The archive opens again | Its copies are linked again, and waiting edits show in the bar |
| Stow quits or crashes | The next launch compares each document with the digest in its record. Equal: deleted. Different: offered in Recovered Edits, as are undecided files beside it |

A record says when its document needs nothing more (`settled`), and that is written only once the archive
holds the content or someone gave it up. Edits that were staged but not saved when Stow crashed therefore
come back.

**Limits.** Stow can't see changes an editor hasn't saved, nor whether it still shows the file; it only knows
whether the app is running. Editing a file in a signed JAR gives the same warning at Save as any other edit.

## What an archive keeps

- **Mac ZIPs** store tags and other attributes as AppleDouble files under `__MACOSX`
  (`MacMetadata.sequester`). `ditto` and Archive Utility read a ZIP from front to back and give an item
  its details only when they come after it, but 7-Zip sorts by name, and "__MACOSX" comes before
  "photos". So the folder goes by `MacMetadata.lastFolderName`, which sorts last, until the ZIP is
  written, and one `7zz rn` puts the name back without moving anything. Such a ZIP is cut into parts
  afterwards, by Stow. `EditPlan.steps` does the same around an edit that deletes or adds.
- **Editing a Mac ZIP** takes an item's details along (`EditPlan.companions`): renamed with it, deleted
  with it. Details beside a file as `._name`, as in a TAR, stay: they may be somebody's own file.
- **The longest names:** a file whose name leaves no room for "._" before it (255 UTF-16 units on APFS) is
  packed without its details.
- **Capitals:** the engine and the disk image staging work on a disk that takes "a.txt" and "A.txt" for
  one file, and "ß" for "ss" (`PathParts.diskKey`, the one rule for names that clash), so names that differ only in that are numbered. For
  Linux they stay, except in a disk image: one of the files goes by another name until 7-Zip has written
  the archive, and `7zz rn` gives it its own (`StagedNames`). Parts are cut after that, by Stow.
- **Paths:** to Swift, a slash and an accent that begins the next name are one character, so
  `path.hasPrefix(folder + "/")` and `split(separator: "/")` go wrong. `PathParts` has the one answer to whether
  something is in a folder, on disk and in an archive, and goes by the bytes. `scripts/check-path-rules.sh` finds
  code that asks in another way.
- **Line breaks in names:** Finder's `Icon\r` goes to `7zz` on the command line, as a list file has one name
  a line. 7-Zip lists "\n" as "_" and doesn't find such an item again, so an edit of one is refused
  (`EditPlan.unchangedItem`).
- **Links to an archive:** an edit is saved to the file the link points to, and the link stays.
- **Nothing is left out quietly:** a chosen item that's gone, or a file or folder Stow may not read,
  stops the pack and is named (`EngineError.unreadableItem`, `PCK-101`, `PCK-103`), as does one whose path is
  longer than macOS takes. Only the folders
  macOS keeps for itself at the top of a disk (`.Trashes`, `.Spotlight-V100` and the like) are skipped when
  they can't be read, and pipes, sockets and devices, which hold nothing to pack.
- **Folders** get their permissions and dates once everything is in them, in disk image staging and for
  what's added to an archive (`TreeStream.copyFolderDetails`).
- **Chosen items that don't come out** are named, since the archive may have changed after it was listed
  (`Extraction.Staged.unexplained`). Of two that a Mac's disk takes for one, both come out, the second as 7-Zip
  names it: "a_1.txt" (`Extraction.Landed`).
- **Extract and repack** says in the Pack window what didn't come out of the old archive, and keeps the unpacked files while Try Again is offered, and removes them when the
  failure is dismissed or something else is packed.

## Grouping and moving in an archive

`EditOperation.arrange` (#564) is one edit for all of it: a new folder, what moves, and what makes way, carried out
in that order. The new folder comes first since things often move into it. `MovePlan` works out where the items
go from paths alone (`PathParts`), for new archives and open ones: the outermost of the selection, names that are
taken, and what can't go into itself. The engine checks each move again, as it does a rename.

- **A made folder** is a real empty one of Stow's own on disk (`MadeFolder`), so it gets its entry, date and
  permissions the way an added folder does. It's put back before a save if macOS cleared it, and doesn't count as an
  original: the Pack window's suggested place, Details and Show in Finder leave it out.
- **Its name** changes the step that made it (`EditSession.nameMadeFolder`, `ArchiveDraft.commitRename`) while that's the
  last one; later it's a rename of its own.
- **Where things went** is asked by every row, so each step answers from a dictionary of its moves (`PathMoves`) by
  the path and the folders above it, not by going through the moves.
- **macOS's details** (`__MACOSX/._name`) go along with their file.
- A folder that only the files in it spoke for is gone once the last of them has left, as after deleting them.
- **7-Zip** renames all entries in one pass (`EditPlan.steps`), so names can be swapped and nothing is packed again.

## New archives and the sample

Welcome and File > New Archive (Command-N) open an unsaved archive draft. Add/remove sources,
then Save configures and creates a real archive using the same engine as quick Pack. Tray and
ordinary-file drops retain the quick Pack path. Closing a changed draft offers Save/Discard/Cancel.

**Files that change after they're added (#565).** `InputRevision` holds what an added file was: its kind,
number, size and date, from one `lstat`, so nothing is followed or downloaded (100,000 files take 0.2 s).
`InputChanges.review` compares them off the main actor when a draft is packed or an open archive is saved,
copied or dragged from, and asks about other versions. The accepted revision travels with each file
(`TreeStream.Item.expected`) and is checked again before, while and after the file is read; a mismatch stops
the operation before anything reaches the destination (`inputChanged`, `161`). What was agreed to at the last
question only has to be of the same kind then, or a log that's always being written to could never be packed.
Files are opened with `O_NOFOLLOW`, whoever asked for them.

Production Release bundles omit `Resources/Sample`. Debug builds copy those deterministic
fixtures for tests and `scripts/snapshot.sh`; the source assets and licenses remain in the repository.
Help > Download Sample Archive (also in Welcome to Stow) is an explicit browser download of the genuine ZIP pinned to revision
`33d533e7a74c0f6c862ce49a8d0fc72e93a71e90`; Help > Sample Credits and Licenses opens its source
and license directory. Open the downloaded ZIP normally. No sample is fetched at launch, no
network code is added for sample downloads, and a missing fixture never becomes a fabricated production archive.

## Saved passwords

`App/Password/ArchivePasswordVault.swift` keeps one generic password in the login Keychain for each archive
(#76), and `SavedPasswords` is the list every window shows (#324). Both are off limits to the engine and the
Finder extension.

| Keychain attribute | What it holds |
| --- | --- |
| Account | SHA-256 of the archive's path, size and modification date: what opening an archive looks up |
| Comment | The archive's path, to show where it is |
| Name (label) | The name somebody gave the entry, or the archive's file name. It counts as a name when it isn't the file name in the path |
| Generic | The entry's `id` once it no longer is the account. Absent in most entries, and in all from before #324 |

- **No migration.** Entries from earlier versions mean the same as before, and an earlier Stow shows a name
  where it showed the file's.
- **An entry outlives its archive's identity.** Saving edits makes the archive a new file, and the entry moves to
  its account and keeps its `id` (`follow`). When another app changed the file, the entry moves once
  the same password is saved for that path again. Earlier versions could leave an entry for each version of the file.
  Windows and presets hold on to the `id`, never to the account.
- **What people did in Settings wins.** A password Stow still knew never replaces a different saved one. An
  entry with a name or an `id` of its own is never deleted or overwritten because an archive refused it: it moves
  to an account that no archive has, where only packing finds it.
- **Changes are one `SecItemUpdate`**, so an entry is never missing in between, and one that fails leaves it as it was.
- A new password typed in Settings is for the file that's at the path now, if Stow can see it.

## Packing presets

A preset (#448) is a set of packing choices under a name, picked for one job at a time in the Pack window
and managed in Settings › Packing. There are none until someone saves one. `App/Model/PackPresets.swift`
holds the model, `App/Model/PackNameTemplate.swift` the names, `App/Pack/PackDestinationAccess.swift` the
folder.

**What it holds.** An `id` that never changes, a name, what the Pack sentence and More Options hold
(`PackPreset.Settings`), and optionally a name template and a folder. Settings are kept in one form only, so
two that pack alike are equal; that's how the sheet knows whether anything was changed. Not in a preset:
- **A password.** It can say that one is wanted (`asksForPassword`) and, optionally, which saved one
  (`passwordReference`, #324): the `id` of an entry in the Keychain, a UUID or a SHA-256 in hex, and nothing else
  is accepted there. The Pack window looks the entry up when the preset is picked and asks if it's gone. A
  Stow from before that ignores the reference and asks each time.
- **Exclusion rules.** It turns the list in Settings › Packing on or off for its jobs and has no copy.
- The ZIP comment, renamed files, and One per Item, which belong to the items of one job.

**Nothing is migrated.** `PackAudience`, `PackLastAudience`, `PackFormat.<audience>`, `PackLevel.<audience>`,
`PackVerify` and the rest stay where they are and mean what they meant. Presets are a separate key, they
aren't made from those settings by themselves, and the Pack window starts without one. Resetting
preferences leaves presets alone, like folder grants.

**Saved form.** `PackPresets` in the defaults: a JSON string with a version and at most 50 presets. Like the
exclusion rules it's read whole or not at all: damaged text, a newer version, or one value no version of
Stow writes means there are no presets for now. The text is kept as it is, every change is refused
(`PackPresets.edit`), and Settings offers to start a new list. Changes are made to what's saved at that
moment, so two windows can't undo each other's.

**One snapshot per job.** Pack turns the sheet into a `PackPlan` of values, and that into jobs. Updating,
renaming or deleting a preset later doesn't reach one that's waiting, running or tried again. A draft keeps
the preset it was last set up with.

**Names.** A template is ordinary text with `{name}`, `{date}` and `{preset}`, each at most once.

| | Rule |
| --- | --- |
| `{name}` | The item without its extension, compound ones included (`Site.tar.gz` gives `Site`); a folder's whole name. Several items in one archive give what their names clearly share (#566), otherwise "Archive", or the new archive's own name. With One per Item, each archive gets its item's name |
| `{date}` | `2026-12-22` in the Mac's time zone and the Gregorian calendar, whatever the language. Read once, when the preset is picked: what the sheet shows is what's written, and all archives of a job share it |
| `{preset}` | The preset's name |
| Refused | `/`, `:`, control characters, a leading dot, other braces, a packing extension at the end, more than 120 bytes of text |
| In values | `/`, `:` and control characters become `-`; a preset's name can't start the file name with a dot |
| Length | At most 220 bytes as the disk counts them (decomposed UTF-8), which leaves room for a number and `.tar.zst.001`. Only the item's name is shortened, between characters |

The result then takes the path every archive name takes: `Compatibility.archiveName` for the recipient's
rules, and `ArchiveCreation` for names that are taken, in any case or accent form. A template without
`{name}` gives One per Item equal names, which are numbered like any others.

**Folders.** A preset's folder is a security-scoped bookmark plus the path to show. `PackDestinationAccess`
opens it when the preset is picked and again when Pack is clicked, and every job holds it until it's done,
a failed one that can be tried again included. macOS follows a folder that was moved or renamed; the sheet
shows where it is now and the bookmark is renewed. One that's gone, in the Trash, on a disk that isn't
connected (it's never mounted to find out) or no longer allowed makes Stow ask. Nothing is written to a
path without its bookmark. Choosing the same folder again repairs the preset.

**Unsupported combinations.** Stow never saves one, but a later version could change what a format allows.
`PackPreset.Settings.conflicts` names what a format can't do; the options go through
`reconcileCapabilities` as always, and the sheet and Settings say what won't happen.

**Packing at once (#567).** `packsAtOnce` is saved as `"isDirect":true`, and not at all when it's off, so other
presets are written as before and an older Stow opens its window for these too. `DirectPack.reading`
(`App/Integration/DirectPacking.swift`) goes through what the Pack window does with nothing changed in it:
the same gathering, rules, report, name and `PackPlan`. `SystemActions.pack(_:with:)` then asks for what's
missing, or opens the window when `needsReview` or the folder can't be reached. The password is looked up
last. macOS's own answer counts: a Keychain question that was turned down is `ArchivePasswordAnswer.declined`
and ends the job, while an entry that's gone or can't be read is asked for. An archive that should have a
password is never made without one. Nothing about it is in the request, the published menu or the log.
Choosing another folder after a failure starts with Keep Both: Replace was an answer about the first folder.

**For other parts of Stow.** `PackPresets.summaries()` gives identities and names, nothing else, and
`PackPresets.preset(_:)` the preset as saved now, or nil once it's deleted. Finder's menu (#451) is built
from these.

## Packing exclusions

People can keep a list of rules for what a new archive leaves out (#446): Settings › Packing › Leave
out of archives. There are none until someone adds one; the suggested rules (`PackExclusions.suggested`)
are only offered. `App/Model/PackExclusions.swift` holds the whole model.

**Matching.** A rule compares one item's own name, never its path, so nothing in it crosses a `/` and
a pattern with a `/` is refused.

| Kind | Matches | Example |
| --- | --- | --- |
| `name` | The whole name, every character literal | `build` matches `Build`, not `build.sh` |
| `suffix` | The end of a longer name; `log` and `*.log` are stored as `.log` | `.tar.gz` matches `a.tar.gz`, not `a.gz`; `.gz` matches both; `.env` matches `prod.env`, not `.env` |
| `wildcard` | The whole name; `*` is any run of characters or none, `?` exactly one | `?.log` matches `a.log`, not `ab.log`; `*.log` matches `.log` too |

- Case never counts (Unicode's lower-case mapping, whatever the Mac's language), and neither does how
  an accent is stored (NFC or NFD). `?` is one character as people see it, an emoji sequence included.
- A leading dot isn't special. `[`, `{` and `\` are ordinary characters; there are no regular
  expressions. A wildcard of only `*` and `?` is refused, since it would leave out everything.
- A rule is for anything, folders or files. A link is neither, so only a rule for anything matches it,
  by the link's own name; links are never followed. A package counts as both.
- The first matching rule in the list is the reason that's shown.
- Cost is bounded: at most 200 rules of 255 characters, no recursion, and a wildcard takes at most name
  length × pattern length steps.

**What a match does.** The scan (`PackRequest.gather`, `ArchiveDraft.scanFiles`) asks
`PackExclusionWalk` about each item as it's read. A folder that matches is left out with everything in
it and isn't opened, so a huge `node_modules` costs one comparison. The names, link and helper-file
checks (`Compatibility`) then see only what's going in.

**What rules never touch.** The items people chose, each item of a Tray group included; a rule that
matches a chosen folder also rests inside it, since whoever picks `node_modules` wants all of it. And
anything inside a package (`isPackage`, or a type that conforms to `com.apple.bundle`, such as a
framework): an app without its `build` folder is a broken app. The package's own name can match.

**One snapshot per job.** The Pack sheet, the Tray, Extract and Repack, Finder's Compress with Stow…
and Services read the rules once, when the items are gathered (`PackRequest.exclusions`); separate
archives share that request. A draft reads them at each add, because it shows exactly what will go in.
Quick Compress takes them with its other defaults (`PackOptions.exclusions`). Editing a rule later
doesn't change a job already submitted. Quick Compress has no window to explain itself in, so it stops
with a message when the rules can't be read or leave nothing to pack. Adding files to an existing
archive doesn't use the rules.

**Saved form.** `PackExclusions` in the defaults: a JSON string with a version and, for each rule, an
`id` that survives editing. Named presets (#448) refer to the whole list, not to single rules. Text that's damaged, from a newer
version or partly invalid counts as unreadable as a whole. Nothing is left out then, and the Pack sheet
and Settings say so.

**Names that start with "._".** Finder's own AppleDouble files stay out of the scan, as before:
`FileManager` doesn't list them. But it hides every such file, whatever it holds, so someone's own
`._notes.txt` used to vanish from archives of its folder. `AppleDouble.lookalikeFiles` now finds those
that don't start with AppleDouble's signature, and they're packed like any other file. Empty, zeroed
and unreadable ones still count as Finder's.
Extracting tells them apart in the same way, in the engine, by what came out: a listing can't show it, so
such files stay among the hidden helper items there. Everything in a `__MACOSX` folder counts as a Mac's.
`FileManager` lists no file with such a name, so code that walks extracted files asks for them
(`AppleDouble.files`, `ownFiles`, `Extraction.contents`), and so does `TemporaryFolder.contents` in tests.
