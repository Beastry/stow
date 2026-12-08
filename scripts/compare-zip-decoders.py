#!/usr/bin/env python3
"""Time raw ZIP extraction by the bundled 7zz against ditto, bsdtar and unzip (#329).

Decoders only: no sandbox, staging, audit or publication. Builds three deterministic corpora
under WORK, zips each with ditto, then prints the median of RUNS extractions per tool
(after one warm-up) as a Markdown table.
"""
import argparse
from pathlib import Path
import random
import shutil
import statistics
import subprocess
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("work", type=Path, help="scratch folder for corpora, archives and output")
parser.add_argument("--sevenzip", type=Path, default=Path("Vendor/7zip/7zz"))
parser.add_argument("--runs", type=int, default=7)
args = parser.parse_args()

rng = random.Random(329)


def corpus(name, files):
    base = args.work / "corpus" / name
    if not base.is_dir():
        for relative, data in files:
            path = base / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
    return base


corpora = [
    ("1,000 small files", corpus("small", [
        (f"d{i // 100}/note-{i:04}.txt", (f"line {i}\n" * rng.randint(1, 40)).encode()) for i in range(1000)])),
    ("mixed 10 MB", corpus("mixed", [(f"blob-{i}.bin", rng.randbytes(2 << 20)) for i in range(4)] + [
        (f"text/vector-{i}.svg", (f"<path d='M{i} 0 L {i * 2} 10'/>\n" * 2000).encode()) for i in range(16)])),
    ("40 MB incompressible", corpus("media", [("movie.mp4", rng.randbytes(40 << 20))])),
]
tools = {
    "7zz (Stow engine)": lambda z, o: [str(args.sevenzip), "x", "-y", "-bso0", "-bsp0", f"-o{o}", str(z)],
    "ditto (Archive Utility)": lambda z, o: ["ditto", "-x", "-k", str(z), str(o)],
    "bsdtar (libarchive)": lambda z, o: ["bsdtar", "-xf", str(z), "-C", str(o)],
    "unzip (Info-ZIP)": lambda z, o: ["unzip", "-q", "-o", str(z), "-d", str(o)],
}
archives = args.work / "archives"
archives.mkdir(parents=True, exist_ok=True)
out = args.work / "out"

print("| Archive | Bytes | " + " | ".join(tools) + " |")
print("| --- | ---: | " + " | ".join("---:" for _ in tools) + " |")
for name, base in corpora:
    archive = archives / (base.name + ".zip")
    if not archive.exists():
        subprocess.run(["ditto", "-c", "-k", "--norsrc", "--noextattr", str(base), str(archive)], check=True)
    row = [name, f"{archive.stat().st_size:,}"]
    for command in tools.values():
        times = []
        for run in range(args.runs + 1):
            shutil.rmtree(out, ignore_errors=True)
            out.mkdir()
            started = time.perf_counter()
            subprocess.run(command(archive, out), check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if run:
                times.append((time.perf_counter() - started) * 1000)
        row.append(f"{statistics.median(times):.0f}")
    print("| " + " | ".join(row) + " |")
shutil.rmtree(out, ignore_errors=True)
