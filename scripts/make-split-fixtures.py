#!/usr/bin/env python3
"""Makes the split sets that LinkedSetTests and ArchiveInputTests read, into Tests/Fixtures/Split (or the folder given).

ZIP sets (Name.z01, Name.z02, Name.zip) come from macOS's own `zip -s`. No RAR tool is free to use for
that, so the RAR sets are written here from the published format: stored files only, RAR5 and RAR4, with
`.part1.rar` and `.rar`/`.r00` names, one of them locked. The numbered set is one ZIP cut up. Every file's contents are made here.

    scripts/make-split-fixtures.py [folder]
    scripts/make-split-fixtures.py --big 2000 100 <folder>   # MB of data, MB per part: for measuring
"""
import hashlib, hmac, os, pathlib, random, shutil, struct, subprocess, sys, tempfile, zipfile, zlib

PASSWORD = "Aspen42"  # Only these fixtures use it.
DOS_TIME = (46 << 25 | 11 << 21 | 5 << 16) | (9 << 11 | 30 << 5)  # 2026-11-05 09:30
UNIX_TIME = 1793871000


def crc(data):
    return zlib.crc32(data) & 0xFFFFFFFF


def vint(value):
    out = bytearray()
    while True:
        out.append(value & 0x7F | (0x80 if value > 0x7F else 0))
        value >>= 7
        if not value:
            return bytes(out)


def aes_cbc(key, iv, data):
    return subprocess.run(["/usr/bin/openssl", "enc", "-aes-256-cbc", "-nopad", "-K", key.hex(), "-iv", iv.hex()],
                          input=data, stdout=subprocess.PIPE, check=True).stdout


# RAR5 -----------------------------------------------------------------------------------------------

def block5(kind, flags, fields, extra=b"", size=None):
    body = vint(kind) + vint(flags | (1 if extra else 0) | (2 if size is not None else 0))
    body += (vint(len(extra)) if extra else b"") + (vint(size) if size is not None else b"") + fields + extra
    body = vint(len(body)) + body
    return struct.pack("<I", crc(body)) + body


def locked5(name, data, password):
    """The file's encrypted bytes and its encryption record (AES-256, PBKDF2 with 2^15 rounds)."""
    salt, iv = hashlib.sha256(b"salt" + name).digest()[:16], hashlib.sha256(b"iv" + name).digest()[:16]
    rounds, secret = 1 << 15, password.encode()
    key = hashlib.pbkdf2_hmac("sha256", secret, salt, rounds)
    long = hashlib.pbkdf2_hmac("sha256", secret, salt, rounds + 32)
    check = bytes(a ^ b ^ c ^ d for a, b, c, d in zip(long[:8], long[8:16], long[16:24], long[24:32]))
    record = vint(1) + vint(0) + vint(1) + bytes([15]) + salt + iv + check + hashlib.sha256(check).digest()[:4]
    return aes_cbc(key, iv, data + bytes(-len(data) % 16)), vint(len(record)) + record


def rar5(files, room, password=None):
    signature, volumes = b"Rar!\x1a\x07\x01\x00", []

    def start():
        number = len(volumes)
        volumes.append(bytearray(signature + block5(1, 0, vint(3) + vint(number) if number else vint(1))))

    start()
    for name, data in files:
        stream, extra = locked5(name, data, password) if password and data is not None else (data or b"", b"")
        offset, folder = 0, data is None
        while True:
            free = room - len(volumes[-1]) - 120 - len(name) - len(extra)
            if free < 16:
                volumes[-1] += block5(5, 0, vint(1))
                start()
                continue
            part = stream[offset:offset + (free // 16 * 16)]
            before, after = offset > 0, offset + len(part) < len(stream)
            checksum = crc(part) if after else crc(data or b"")
            fields = vint(3 if folder else 6) + vint(len(data or b"")) + vint(0o40755 if folder else 0o100644)
            fields += struct.pack("<I", UNIX_TIME) + (b"" if folder else struct.pack("<I", checksum))
            fields += vint(0) + vint(1) + vint(len(name)) + name
            volumes[-1] += block5(2, (8 if before else 0) | (16 if after else 0), fields, extra, len(part)) + part
            offset += len(part)
            if not after:
                break
            volumes[-1] += block5(5, 0, vint(1))
            start()
    volumes[-1] += block5(5, 0, vint(0))
    return volumes


# RAR4 -----------------------------------------------------------------------------------------------

def block4(kind, flags, fields):
    body = struct.pack("<BHH", kind, flags, 7 + len(fields)) + fields
    return struct.pack("<H", crc(body) & 0xFFFF) + body


def rar4(files, room, new_names):
    signature, volumes = b"Rar!\x1a\x07\x00", []

    def start():
        flags = 0x1 | (0x10 if new_names else 0) | (0 if volumes else 0x100)
        volumes.append(bytearray(signature + block4(0x73, flags, bytes(6))))

    start()
    for name, data in files:
        offset, stream, folder = 0, data or b"", data is None
        while True:
            free = room - len(volumes[-1]) - 80 - len(name)
            if free < 16:
                volumes[-1] += block4(0x7B, 0x4001, b"")
                start()
                continue
            part = stream[offset:offset + free]
            before, after = offset > 0, offset + len(part) < len(stream)
            flags = 0x8000 | (1 if before else 0) | (2 if after else 0) | (0xE0 if folder else 0)
            fields = struct.pack("<IIBIIBBHI", len(part), len(stream), 3, crc(part) if after else crc(stream), DOS_TIME,
                                 20, 0x30, len(name), 0o40755 if folder else 0o100644) + name
            volumes[-1] += block4(0x74, flags, fields) + part
            offset += len(part)
            if not after:
                break
            volumes[-1] += block4(0x7B, 0x4001, b"")
            start()
    volumes[-1] += block4(0x7B, 0x4000, b"")
    return volumes


# Sets -----------------------------------------------------------------------------------------------

def write(folder, names, volumes):
    for index, volume in enumerate(volumes):
        (folder / names(index)).write_bytes(volume)


def parts(stem, width=1):
    return lambda index: f"{stem}.part{index + 1:0{width}}.rar"


def volumes(stem):
    return lambda index: f"{stem}.rar" if index == 0 else f"{stem}.{chr(ord('r') + (index - 1) // 100)}{(index - 1) % 100:02}"


def zip_set(folder, stem, files, size, *options):
    with tempfile.TemporaryDirectory() as work:
        for name, data in files:
            path = pathlib.Path(work, "in", name.decode())
            path.parent.mkdir(parents=True, exist_ok=True)
            if data is not None:
                path.write_bytes(data)
                os.utime(path, (UNIX_TIME, UNIX_TIME))
        subprocess.run(["/usr/bin/zip", "-q", "-X", "-D", "-r", "-s", size, *options, f"{work}/{stem}.zip", "."],
                       cwd=f"{work}/in", check=True)
        for path in pathlib.Path(work).glob(stem + ".z*"):
            shutil.move(path, folder / path.name)


def numbered(folder, name, files, size):
    path = folder / name
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        for entry, data in files:
            if data is not None:
                info = zipfile.ZipInfo(entry.decode(), (2026, 11, 5, 9, 30, 0))
                info.compress_type = zipfile.ZIP_DEFLATED
                archive.writestr(info, data)
    whole = path.read_bytes()
    path.unlink()
    for index, start in enumerate(range(0, len(whole), size)):
        (folder / f"{name}.{index + 1:03}").write_bytes(whole[start:start + size])


def contents(noise, seed=497):
    source = random.Random(seed)
    return [(b"Docs", None), (b"Docs/noise.bin", source.randbytes(noise)),
            (b"notes.txt", b"".join(b"Line %d of the notes.\n" % line for line in range(1, 60)))]


def main():
    if sys.argv[1:2] == ["--big"]:
        total, each, folder = int(sys.argv[2]) << 20, int(sys.argv[3]) << 20, pathlib.Path(sys.argv[4])
        folder.mkdir(parents=True, exist_ok=True)
        block = random.Random(1).randbytes(1 << 20)
        write(folder, parts("Big", 3), rar5([(b"big.bin", block * (total >> 20))], each))
        return
    folder = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).parent.parent / "Tests/Fixtures/Split")
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir(parents=True)
    write(folder, parts("Harbor"), rar5(contents(5000), 2048))
    write(folder, parts("Locked"), rar5(contents(5000), 2048, PASSWORD))
    write(folder, parts("Meadow", 2), rar4(contents(5000), 2048, True))
    write(folder, volumes("Orchard"), rar4(contents(5000), 2048, False))
    zip_set(folder, "Trip", contents(150_000), "64k")
    zip_set(folder, "Vault", contents(150_000), "64k", "-P", PASSWORD)
    numbered(folder, "Relay.zip", contents(5000), 2048)


main()
