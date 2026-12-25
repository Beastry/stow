# LZIP fixtures (Tests/LzipTests.swift)

Written with Python's `lzma` module (liblzma, LZMA with an end mark, `lc=3 lp=0 pb=2`) and the header and
trailer of the [format](https://www.nongnu.org/lzip/manual/lzip_manual.html#File-format) around it. `xz --format=lzip`
and `bsdtar` read all three. The payload is the first 600 lines of the LZ4 fixtures' (`../LZ4/README.md`), SHA-256
`d30fd97bc371ff5f195c9753f206b7b3b75267525a5db88af0c6375a4f38ad87`.

| File | What it covers |
| --- | --- |
| `one.lz` | One member, as `lzip` writes, with a dictionary of 64 KB |
| `members.lz` | Three members of 200 lines, as `plzip` writes, with one of 4 KB |
| `sample.tar.lz` | A tarball in two members: `Docs/payload.txt` and `b.md` |

Damaged and cut-off files are made from these in the tests.
