# Split sets (Tests/LinkedSetTests.swift, Tests/ArchiveInputTests.swift)

RAR and ZIP sets whose parts can't be joined end to end (#502), and a numbered one, each with `Docs/noise.bin` and `notes.txt`.
`scripts/make-split-fixtures.py` rebuilds them with what macOS ships.

| Files | Format | Made by |
| --- | --- | --- |
| `Harbor.part1.rar` … `part4.rar` | RAR5, stored | The script, from the published format |
| `Locked.part1.rar` … `part4.rar` | RAR5, stored, AES-256 | The script |
| `Meadow.part01.rar` … `part04.rar` | RAR4, stored | The script |
| `Orchard.rar`, `.r00` … `.r02` | RAR4, stored, older names | The script |
| `Trip.z01`, `.z02`, `.zip` | ZIP | `/usr/bin/zip -s 64k` |
| `Vault.z01`, `.z02`, `.zip` | ZIP, ZipCrypto | `/usr/bin/zip -s 64k -P` |
| `Relay.zip.001` … `.003` | One ZIP cut up (#508) | Python's `zipfile` |

The locked ones open with `Aspen42`, which nothing else uses. No RAR tool made any of these: compressed and
solid sets from WinRAR itself aren't covered.
