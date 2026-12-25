#!/usr/bin/env python3
"""Archives with very many files, for scripts/measure-speed.sh and for trying Stow by hand.

    scripts/make-big-archives.py <folder> [--files 100000] [--formats zip,7z,tar.gz] [--7zz <path>]
    scripts/make-big-archives.py <folder> --big <MB per file> [--formats …]
    scripts/make-big-archives.py <folder> --loose 100000

Half of the files, 50,000 at most, sit in one folder (Photos/Thumbnails). The others are packages of a
project, some of them deep, with a few names in other scripts; Deep/ goes 60 folders down. The same
arguments always write the same names and contents. ZIP and TAR.GZ are written without unpacked copies;
a 7Z needs its files on disk first, 100,000 at a time, so leave 500 MB free for that. `--big` packs
three files of that size, half of each of them incompressible. `--loose` writes the files unpacked.
"""
import argparse, io, os, random, shutil, subprocess, sys, tarfile, tempfile, time, zipfile

WORDS = ("archive", "browser", "cache", "client", "config", "core", "event", "folder", "format", "handler", "index",
         "layout", "loader", "model", "parser", "queue", "reader", "render", "router", "schema", "server", "stream",
         "style", "table", "theme", "token", "utils", "view", "worker", "writer")
KINDS = ("js", "js", "js", "ts", "d.ts", "json", "md", "css", "map", "png", "svg", "txt", "swift", "html", "yml", "")
OTHER = ("会议记录", "Überblick", "résumé", "資料", "Žluťoučký", "настройки")
TEXT = " ".join(random.Random(7).choices(WORDS, k=4000)).encode()
START = 1_700_000_000


def names(count):
    """Paths in the order a packer that walks folders would write them."""
    flat = min(count // 2, 50_000)
    for number in range(flat):
        yield f"Photos/Thumbnails/IMG_{number:05d}.jpg"
    folder = "Deep"
    deep = 0
    for level in range(1, 61):
        folder += f"/Level {level}"
        for name in ("Notes.txt", "Data.json"):
            yield f"{folder}/{name}"
            deep += 1
    rng = random.Random(count)
    left, package = count - flat - deep, 0
    while left > 0:
        package += 1
        root = f"Project/packages/{rng.choice(WORDS)}-{rng.choice(WORDS)}-{package}"
        yield f"{root}/package.json"
        left -= 1
        for part in ("src", "lib", "test", "docs/pages", "assets/icons/small"):
            for number in range(rng.randint(1, 14)):
                if left <= 0:
                    return
                kind = rng.choice(KINDS)
                stem = rng.choice(OTHER) if rng.random() < 0.01 else rng.choice(WORDS)
                yield f"{root}/{part}/{stem}-{number}" + (f".{kind}" if kind else "")
                left -= 1


def contents(path, rng, small):
    size = rng.randint(20, 400 if small else 1600)
    if path.endswith((".jpg", ".png")):
        return rng.randbytes(min(size, 300))
    start = rng.randrange(len(TEXT) - 1700)
    return TEXT[start:start + size]


def entries(count):
    """Folders before what's in them, as a Mac packs them; None as contents is a folder."""
    rng, seen = random.Random(count + 1), set()
    for path in names(count):
        parts = path.split("/")
        for depth in range(1, len(parts)):
            folder = "/".join(parts[:depth])
            if folder not in seen:
                seen.add(folder)
                yield folder, None, START + rng.randrange(60_000_000)
        yield path, contents(path, rng, count > 200_000), START + rng.randrange(60_000_000)


def write_zip(target, items):
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED, compresslevel=1) as archive:
        for path, data, date in items:
            info = zipfile.ZipInfo(path if data is not None else path + "/", time.localtime(date)[:6])
            info.create_system = 3
            info.external_attr = (0o100644 << 16) if data is not None else (0o040755 << 16) | 0x10
            info.compress_type = zipfile.ZIP_DEFLATED if data else zipfile.ZIP_STORED
            archive.writestr(info, data or b"")


def write_tar(target, items):
    with tarfile.open(target, "w:gz", compresslevel=1, format=tarfile.PAX_FORMAT) as archive:
        for path, data, date in items:
            info = tarfile.TarInfo(path)
            info.mtime, info.mode = date, 0o644 if data is not None else 0o755
            info.type = tarfile.REGTYPE if data is not None else tarfile.DIRTYPE
            info.size = len(data or b"")
            archive.addfile(info, io.BytesIO(data) if data is not None else None)


def write_loose(root, items):
    dates = []
    for path, data, date in items:
        place = os.path.join(root, path)
        if data is None:
            os.makedirs(place, exist_ok=True)
        else:
            os.makedirs(os.path.dirname(place), exist_ok=True)
            with open(place, "wb") as file:
                file.write(data)
            os.utime(place, (date, date))
        if data is None:
            dates.append((place, date))
    for place, date in reversed(dates):
        os.utime(place, (date, date))


def write_7z(target, items, tool, scratch):
    batch, more = [], True
    while more:
        batch = []
        for item in items:
            batch.append(item)
            if len(batch) == 100_000:
                break
        else:
            more = False
        if not batch:
            break
        root = tempfile.mkdtemp(dir=scratch)
        try:
            write_loose(root, batch)
            subprocess.run([tool, "a", "-mx=1", "-bso0", "-bsp0", target, "."], cwd=root, check=True)
        finally:
            shutil.rmtree(root)


def big_files(folder, megabytes):
    rng = random.Random(megabytes)
    for number in range(3):
        with open(os.path.join(folder, f"Recording {number + 1}.mov"), "wb") as file:
            for _ in range(megabytes):
                file.write(rng.randbytes(512 * 1024) + (TEXT * 24)[:512 * 1024].ljust(512 * 1024, b" "))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("folder")
    parser.add_argument("--files", type=int, default=100_000)
    parser.add_argument("--formats", default="zip,7z,tar.gz")
    parser.add_argument("--7zz", dest="tool", default="Vendor/7zip/7zz")
    parser.add_argument("--big", type=int, metavar="MB")
    parser.add_argument("--loose", type=int, metavar="FILES")
    options = parser.parse_args()
    folder, tool = os.path.abspath(options.folder), os.path.abspath(options.tool)
    os.makedirs(folder, exist_ok=True)
    if options.loose:
        return write_loose(os.path.join(folder, f"Loose-{options.loose}"), entries(options.loose))
    for kind in options.formats.split(","):
        name = f"Big-{options.big}MB" if options.big else f"Many-{options.files}"
        target = os.path.join(folder, f"{name}.{kind}")
        if os.path.exists(target):
            sys.exit(f"{target} is there already")
        if options.big:
            with tempfile.TemporaryDirectory(dir=folder) as scratch:
                big_files(scratch, options.big)
                if kind == "tar.gz":
                    subprocess.run(["tar", "--options", "gzip:compression-level=1", "-czf", target, "-C", scratch, "."], check=True)
                else:
                    subprocess.run([tool, "a", "-mx=1", "-bso0", "-bsp0", target, "."], cwd=scratch, check=True)
        elif kind == "zip":
            write_zip(target, entries(options.files))
        elif kind == "tar.gz":
            write_tar(target, entries(options.files))
        else:
            write_7z(target, iter(entries(options.files)), tool, folder)
        print(f"{target}: {os.path.getsize(target) / 1e6:.1f} MB")


main()
