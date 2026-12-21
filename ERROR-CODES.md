# Stow error codes

Every failure Stow explains carries a code like **`EXT-120`**. The code means the same thing in every
language and every version. The failure card, the failed-activity capsule and the batch and check results (right-click a row)
have **Copy Details**, which puts the code, what people saw, the error's own words and codes, and
the Stow and macOS versions on the clipboard, ready to paste into a bug report.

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
| `101` | macOS doesn't let Stow read the file (e.g. kept in another app's storage, like WeChat's) | Stow's read check before opening (`EACCES`, `EPERM`) |
| `102` | Archive parts are missing or inconsistent; collect all numbered parts and reopen `.001` | split-volume discovery or engine recovery (`missingVolume`) |
| `103` | A file being packed was moved or deleted after it was chosen; packing the same list again can't succeed, so there's no Try Again | Stow's check of the pack's sources after a failure (`ENOENT`) |
| `104` | Packed with a compression method Stow has no decoder for; that isn't damage | 7-Zip "Unsupported Method" |
| `110` | Needs a password, or more than one to be checked | engine (`passwordRequired`, `severalPasswords`) |
| `111` | Wrong password | engine (`wrongPassword`) |
| `120` | Damaged data (a file's data or checksum doesn't match, or its data ends early) | 7-Zip "Data Error", "CRC Failed", "Unexpected end of data" |
| `121` | Damaged structure (headers, unexpected end of archive) | 7-Zip "Headers Error", "Unexpected end of archive", "Unconfirmed start of archive" |
| `130` | Not enough space, at the destination or on the startup disk, where the engine works first | engine (`diskFull`, `workingDiskFull`), `ENOSPC`, `EDQUOT`, Cocoa out-of-space, 7-Zip's `errno=28`, or a nearly full destination |
| `140` | Can't write to the destination | `EACCES`, `EPERM`, `EROFS`, Cocoa no-permission, or a folder Stow can't write to |
| `150` | Archive engine missing | engine (`engineMissing`) |
| `151` | Archive engine out of date | engine (`incompatibleVersion`) |
| `152` | Archive engine stopped unexpectedly | engine (`connectionLost`) |
| `160` | Archive changed on disk while being edited or checked | engine (`changedOnDisk`); a check compares the file before and after |
| `170` | Cancelled | engine (`cancelled`); normally not shown |
| `180` | Stow's own limit (e.g. archives nested more than 8 levels deep) | Stow |
| `181` | Installed app is running; quit it before replacing it | Stow's application installer |
| `199` | Anything else | the details hold the error's own words |

The engine's `EngineFailure` raw values (1–13) cross the XPC connection unchanged and map into the
reasons above, so engine, extraction and packing failures share one table.
