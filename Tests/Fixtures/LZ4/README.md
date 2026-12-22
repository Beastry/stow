# LZ4 fixtures (Tests/LZ4Tests.swift)

Made with the reference tools, `lz4` 1.11.1 and `zstd` 1.6.0. The payload is 9,000 lines of generated text
(223,033 bytes, SHA-256 `94ede92aba3b6d5dbd826603085928eccd6222141b044980febbc1facf601bb1`), which
`LZ4Fixture.payload` writes again to compare every byte:

```python
b"".join(b"%d stow lz4 fixture %d\n" % (i % 97, i * i % 10007) for i in range(9000))
```

| File | Command | What it covers |
| --- | --- | --- |
| `independent.lz4` | `lz4 -B4` | Independent 64 KB blocks, content checksum, no size (the tool's default) |
| `linked.lz4` | `lz4 -B4 -BD -BX --content-size` | Linked blocks, block and content checksums, a size |
| `unchecked.lz4` | `lz4 -B4 -BD --no-frame-crc` | Linked blocks, no checksum at all |
| `legacy.lz4` | `lz4 -l` | The legacy frame |
| `zstd-cli.lz4` | `zstd --format=lz4` | Another writer: linked 64 KB blocks, content checksum, a size |
| `sample.tar.lz4` | `tar --no-mac-metadata -cf - Docs b.md`, then `lz4 -B4 -BD` | A tarball: `Docs/payload.txt` and `b.md` |

The seeds in `../Fuzz` are small, for tests that try every byte:

- `seed-linked.lz4`: the first 40 lines, 74 times over (69,856 bytes), with `lz4 -B4 -BD -BX --content-size`.
  It has to be longer than one 64 KB block: `lz4` marks a frame of a single block as independent.
- `seed-legacy.lz4`: the first 300 lines, with `lz4 -l`.
- `seed-tarball.tar.lz4`: a TAR of `notes.txt`, the first 300 lines, with `lz4 -B4`.

Malformed and unsupported frames are put together in the tests: the tools won't write them.
