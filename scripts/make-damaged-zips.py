#!/usr/bin/env python3
"""Rebuilds Tests/Fixtures/DamagedZIP: the same five files, zipped by the writers people meet.

Usage: scripts/make-damaged-zips.py [folder]    (default Tests/Fixtures/DamagedZIP)

The archives are intact and committed. Tests/ZipRecoveryTests.swift damages them in memory, one record at a
time (#453), so each case says which bytes it changed. Needs only what macOS ships: zip, ditto and Python 3.
"""
import io, os, subprocess, sys, tempfile, time, zipfile

out = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures/DamagedZIP")


def noise(count, state=453):
    """Bytes that don't compress; `DamagedZIP.contents` in the tests writes the same ones."""
    result = bytearray()
    for _ in range(count):
        state = (state * 1103515245 + 12345) & 0x7FFFFFFF
        result.append(state >> 16 & 0xFF)
    return bytes(result)


FILES = {
    "Docs/plan.txt": b"Harbour plan line\n" * 60,
    "Docs/raw.bin": noise(900),
    "Docs/empty.txt": b"",
    "Café.txt": b"Unicode name\n" * 20,
    "last.txt": b"The last entry in the archive\n" * 50,
}


class Pipe(io.RawIOBase):
    """A stream that can't seek, so zipfile writes data descriptors."""

    def __init__(self):
        self.data = bytearray()

    def writable(self):
        return True

    def write(self, data):
        self.data += data
        return len(data)


os.makedirs(out, exist_ok=True)
os.environ["TZ"] = "UTC"
time.tzset()
stamp = time.mktime((2026, 12, 22, 12, 0, 0, 0, 0, 0))
with tempfile.TemporaryDirectory() as source:
    os.mkdir(f"{source}/Docs")
    for name, data in FILES.items():
        with open(f"{source}/{name}", "wb") as file:
            file.write(data)
        os.utime(f"{source}/{name}", (stamp, stamp))
    os.utime(f"{source}/Docs", (stamp, stamp))

    def run(name, *command):
        path = f"{out}/{name}"
        if os.path.exists(path):
            os.remove(path)
        subprocess.run([part or path for part in command], cwd=source, check=True)

    run("infozip.zip", "zip", "-X", "-D", "-q", None, *FILES)
    run("infozip-descriptors.zip", "zip", "-X", "-D", "-q", "-fd", None, *FILES)
    run("infozip-zip64.zip", "zip", "-X", "-D", "-q", "-fz", None, *FILES)
    run("ditto.zip", "ditto", "-c", "-k", "--norsrc", ".", None)

pipe = Pipe()
with zipfile.ZipFile(pipe, "w") as archive:
    for name, data in FILES.items():
        method = zipfile.ZIP_STORED if name.endswith(".bin") else zipfile.ZIP_DEFLATED
        archive.writestr(zipfile.ZipInfo(name, (2026, 12, 22, 12, 0, 0)), data, method)
with open(f"{out}/python-stream.zip", "wb") as file:
    file.write(pipe.data)
