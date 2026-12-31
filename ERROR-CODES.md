# Stow error codes

Every failure Stow explains carries a code like **`EXT-120`**. The code means the same thing in every
language and every version. The failure card, the failed-activity capsule and the batch and check results (right-click a row)
have **Copy Details**, which puts the code, what people saw, the error's own words and codes, and
the Stow and macOS versions on the clipboard, ready to paste into a bug report.

**Copy Details names files.** It copies what people saw and the error's own words, so it can hold the
archive's name, names of files inside it, disk and folder names, and sometimes whole paths. Read it
before posting it anywhere public, or use a problem report instead.

Codes are `<area>-<reason>`. Numbers are never reused or renumbered; new reasons get new numbers.
`ErrorCodeTests` pins this table.

## Areas — what Stow was doing

| Code | Area |
| --- | --- |
| `OPN` | Opening or listing an archive (including archives inside archives) |
| `EXT` | Extracting |
| `INS` | Installing (apps to Applications, fonts, installers) |
| `PCK` | Packing (creating archives) |
| `CPY` | Copying items out of an archive |
| `VER` | Checking an archive against its checksums (Verify Archive) |
| `GEN` | Not tied to one step (summaries, Stow's own limits) |

## Reasons — why it failed

| Code | Reason | Where it comes from |
| --- | --- | --- |
| `100` | Not an archive Stow can read | engine (`notAnArchive`) |
| `101` | macOS doesn't let Stow read the file (e.g. kept in another app's storage, like WeChat's); when packing, a file or folder whose permissions keep people out | Stow's read check before opening or packing (`EACCES`, `EPERM`) |
| `102` | Archive parts are missing or inconsistent. Numbered parts, TARs included: collect all of them and open any one; a gap is named, and a set whose last part is shorter than the others has all of them, so it's `120` or `121` when it can't be read. RAR and `.z01` sets: the message names the missing part (#502) | split-volume discovery or engine recovery (`missingVolume`) |
| `103` | A file being packed was moved or deleted after it was chosen; packing the same list again can't succeed, so there's no Try Again | Stow's check of the pack's sources after a failure (`ENOENT`) |
| `104` | Packed with a compression method Stow has no decoder for; that isn't damage | 7-Zip "Unsupported Method", except for a file that a ZIP lists as LZMA or PPMd: Stow reads those, so it's damaged (`120`) or has another password (`111`) |
| `105` | The archive was moved, renamed or deleted, or its disk isn't connected | Stow's look at the file before opening it (`fileGone`: `ENOENT`, `ENOTDIR`) |
| `106` | The archive is an empty file, usually an unfinished download or copy | Stow's look at the file before opening it (`fileEmpty`) |
| `110` | Needs a password, or more than one to be checked | engine (`passwordRequired`, `severalPasswords`) |
| `111` | Wrong password | engine (`wrongPassword`) |
| `120` | Damaged data (a file's data or checksum doesn't match, or its data ends early) | 7-Zip "Data Error", "CRC Failed", "Unexpected end of data"; "Unsupported Method" for a file that a ZIP lists as LZMA or PPMd |
| `121` | Damaged structure (headers, unexpected end of archive) | 7-Zip "Headers Error", "Unexpected end of archive", "Unconfirmed start of archive" |
| `130` | Not enough space, at the destination or on the startup disk, where the engine works first | engine (`diskFull`, `workingDiskFull`), `ENOSPC`, `EDQUOT`, Cocoa out-of-space, 7-Zip's `errno=28`, or a nearly full destination |
| `140` | Can't write to the destination, or what's to be replaced there can't be moved to the Trash | `EACCES`, `EPERM`, `EROFS`, Cocoa no-permission, a folder Stow can't write to, or an item that stays (`EngineError.immovableItem`) |
| `141` | The folder to write to was moved, renamed or deleted, or its disk isn't connected | Stow's look at the folder after a failure (`ENOENT`) |
| `150` | Archive engine missing | engine (`engineMissing`) |
| `151` | Archive engine out of date | engine (`incompatibleVersion`) |
| `152` | Archive engine stopped unexpectedly | engine (`connectionLost`) |
| `160` | Archive changed on disk while being edited or checked | engine (`changedOnDisk`); a check compares the file before and after |
| `161` | A file to pack isn't the one that was added any more, or was written to while Stow read it; Try Again takes it as it is then (#565) | Stow's look at each added file before, while and after it's read (`inputChanged`) |
| `170` | Cancelled | engine (`cancelled`); normally not shown |
| `180` | Stow's own limit (e.g. archives nested more than 8 levels deep) | Stow |
| `181` | Installed app is running; quit it before replacing it. Stow can't replace itself | Stow's application installer |
| `199` | Anything else | the details hold the error's own words |

## Problem reports

**Report…** beside Copy Details, *Report a Problem…* in a failed row's context menu, and **Help ›
Report a Problem…** open a report that names no files (#455). The window shows all of it; Copy, Save
and Copy and Open GitHub give out exactly that text. Opening GitHub sends nothing: the new-issue page
gets the same three questions from everyone, and the report goes along once it's pasted.

A report can only say what its fields allow. They are filled in when the failure happens, from closed
lists and numbers, and no text is copied from the error (`App/Report/ProblemFacts.swift`):

| Line | Holds |
| --- | --- |
| Error | The code, and its row in the tables here in a few words |
| Where | Which part of Stow was working |
| Format | A type Stow knows, read from the end of the name, and whether it's split |
| Progress, Inside, Stop requested | How far the task was, how many archives deep, and whether it had been told to stop |
| Engine messages | Those of 7-Zip's own phrases Stow lists (“CRC Failed”), without the file they're about |
| Error codes | Domain and number of the error and those under it; a domain Stow doesn't list is “other” |
| System error, Damaged files, Time | A number each, and the time in UTC |
| Stow, 7-Zip, macOS, Mac | Versions at the time of the failure, and the chip |

Never in it: names of files, folders, disks or people's accounts, paths, passwords, anything from the
Keychain or an archive's contents, and access bookmarks.

Stow keeps the last 50 failures for two weeks in `Problems.json` in its container, so a report can be
made after the failure has left the screen; that's about 20 KB. Clear, in the window, deletes them.
Cancelled tasks aren't kept, nor is anything Quick Look's and Finder's extensions do by themselves.

The engine's `EngineFailure` raw values (1–16) cross the XPC connection unchanged and map into the
reasons above, so engine, extraction and packing failures share one table.
