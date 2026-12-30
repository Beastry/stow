#!/usr/bin/env python3
"""How long people wait from the click until their files are there (#571), for one version of Stow or several.

    scripts/measure-extraction.py <Stow.app>                         one version
    scripts/measure-extraction.py <Stow.app> <earlier Stow.app>      and what's slower than in the earlier one
    scripts/measure-extraction.py <Stow.app> --only small --runs 3   a quick look

Three ways, each with the same archives, settings, disk and a folder without the result in it:

    closed      Finder's Extract Here while Stow isn't open, so starting it is part of the wait
    open        the same with Stow open
    window      Extract All in the archive's window, and Stop. Stow measures these itself (`SpeedRun`).

The first two are watched from outside (measure-extraction.swift) and need nothing from the app, so released
versions can be measured too. The versions take turns, so that whatever else the Mac does hits them alike. The
first run of a copy is reported by itself: macOS checks a new app then. The archives carry a browser's mark for
downloads, as most do, and it isn't over until every file has it too. After each run, outside the timing, every
file is compared with what went into the archive. A run that's stuck or wrong counts as failed, not as slow.

    zip         120 documents and photos, 26 MB       small       10,000 small files
    large       one film of 500 MB                    parts       the documents and photos as a 7Z in parts
    encrypted   a 7Z with a password. With `closed` and `open` it's the time until Stow asks for it; with `window`
                the answer comes at once, because people's time to type isn't Stow's.

Versions from 0.1.29 on also mark their steps (`ExtractionSteps`), and a second table tells them apart.
Needs Vendor/ (scripts/fetch-7zip.sh), about 3 GB of space, and a Mac that's left alone with its display on: about
a quarter of an hour for two versions. Finder shows the results, as it does for people. The installed Stow isn't touched.
Exits with 1 when something failed or got slower, and with 2 when it couldn't be measured.
"""
import argparse, collections, ctypes, hashlib, json, os, pathlib, plistlib, random, re, shutil, signal, statistics, subprocess, sys, tempfile, time, zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts"
WAYS = ["closed", "open", "window"]
SETTINGS = ["-tray.enabled", "NO", "-tray.menuBarIcon", "NO", "-onboarding.completed", "YES"]
WAYS_MEASURED = {"closed": "closed", "open": "open", "listing": "window: its files are shown", "window": "window: extracted",
                 "stop": "window: stopped, nothing left behind"}
PASSWORD = "harbor 9"
MARK, DOWNLOADED = "com.apple.quarantine", "0083;65e00000;Safari;8D0B2A3C-6F0E-4B57-9C63-571571571571"
PATIENCE = 60
# Slower means: by this share of the earlier version's median, by this many ms, and in every run. Chance alone gets
# there in one comparison out of five, so what looks slower is measured again, and counts when it is again. From how
# much the same code differs from itself (Handoff/archive-performance-baseline.md): starting an app varies the most.
LIMITS = {"closed": (0.25, 150)}
OTHERWISE = (0.15, 50)
# Signposts are stamped with mach_continuous_time, which is CLOCK_MONOTONIC_RAW in other units.
STEPS = {"list": "list", "unpack": "7-Zip", "engine-check": "check", "check": "check", "place": "place", "mark": "mark"}


class Unmeasured(Exception):
    """It says nothing about Stow."""


# Archives ---------------------------------------------------------------------------------------------------------

def documents(rng, words):
    for number in range(40): yield f"Harbor/Photos/IMG_{number:03d}.jpg", rng.randbytes(500_000)
    for number in range(78): yield f"Harbor/Notes/{number % 6}/Page {number}.txt", words[rng.randrange(1000):][:rng.randrange(10_000, 200_000)]
    yield "Harbor/会议记录/第一季度.txt", "会议记录\n".encode() * 400
    yield "Harbor/Read Me.txt", b"Harbor\n"


def small_files(rng, words):
    for number in range(10_000):
        start = rng.randrange(1000)
        yield f"Site/packages/{number // 40:03d}/{('src', 'lib', 'test')[number % 3]}/file-{number}.js", words[start:start + rng.randrange(200, 4000)]


def film(rng, words):
    yield "Film.mov", b"".join(rng.randbytes(1 << 20) for _ in range(500))


class Fixture:
    """An archive, and what has to come out of it."""

    def __init__(self, name, folder, contents, parts=None, password=None):
        self.name, self.folder, self.password = name, folder, password
        folder.mkdir(parents=True)
        rng = random.Random(571)
        words = " ".join(rng.choices(["harbor", "tide", "crane", "pier", "cargo", "lantern", "rope", "signal"], k=60_000)).encode()
        items = dict(contents(rng, words))
        self.files = {path: hashlib.sha256(data).hexdigest() for path, data in items.items()}
        self.size = sum(map(len, items.values()))
        if parts or password:
            loose = folder / "Loose"
            for path, data in items.items():
                (loose / path).parent.mkdir(parents=True, exist_ok=True)
                (loose / path).write_bytes(data)
            options = [f"-v{parts}"] if parts else [f"-p{password}"]
            subprocess.run([ROOT / "Vendor/7zip/7zz", "a", "-t7z", "-mx5", *options, "-bso0", "-bsp0", folder / "Archive.7z", "."], cwd=loose, check=True)
            shutil.rmtree(loose)
        else:
            with zipfile.ZipFile(folder / "Archive.zip", "w", zipfile.ZIP_DEFLATED, compresslevel=1) as file:
                for path, data in items.items(): file.writestr(zipfile.ZipInfo(path, (2026, 1, 2, 3, 4, 6)), data, zipfile.ZIP_DEFLATED)
        self.archives = sorted(folder.iterdir())
        self.packed = sum(file.stat().st_size for file in self.archives)

    def place(self, folder):
        """Copies nobody has read yet, and nothing beside them. The first part."""
        clear(folder)
        for file in self.archives:
            subprocess.run(["cp", "-c", file, folder], check=True)
            # Most archives people open are downloads, and Stow gives what comes out of them the same mark.
            subprocess.run(["xattr", "-w", MARK, DOWNLOADED, folder / file.name], check=True)
        return folder / self.archives[0].name

    def problem(self, folder):
        """What's wrong with what came out."""
        packed = {file.name for file in self.archives}
        found = {str(path.relative_to(folder)): hashlib.sha256(path.read_bytes()).hexdigest() for path in folder.rglob("*")
                 if path.is_file() and path.name not in packed}
        if found == self.files: return None
        wrong = sorted(path for path in found.keys() | self.files.keys() if found.get(path) != self.files.get(path))
        return f"{len(wrong)} of {len(self.files)} files are missing or different, first {wrong[0]}"


FIXTURES = {
    "zip": lambda folder: Fixture("zip", folder, documents),
    "small": lambda folder: Fixture("small", folder, small_files),
    "large": lambda folder: Fixture("large", folder, film),
    "encrypted": lambda folder: Fixture("encrypted", folder, documents, password=PASSWORD),
    "parts": lambda folder: Fixture("parts", folder, documents, parts="8m"),
}


def clear(folder):
    folder.mkdir(exist_ok=True)
    for item in folder.iterdir(): shutil.rmtree(item) if item.is_dir() else item.unlink()


# Stow -------------------------------------------------------------------------------------------------------------

class Version:
    """A copy of an app that nobody else uses, with access to the folder it works in."""

    def __init__(self, app, name, work):
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        self.label = f"{info['CFBundleShortVersionString']} ({info['CFBundleVersion']})"
        # Earlier ones would wait for somebody to type it.
        self.takes_passwords = b"StowSpeedRunPassword" in (app / "Contents/MacOS/Stow").read_bytes()
        self.is_new = True
        self.app = work / f"{name}.app"
        subprocess.run([SCRIPTS / "copy-for-measuring.sh", app, self.app, work], check=True)
        subprocess.run(["xattr", "-dr", "com.apple.quarantine", self.app], capture_output=True)

    def running(self): return subprocess.run(["pgrep", "-f", f"^{re.escape(str(self.app))}/"], capture_output=True, text=True).stdout.split()

    def start(self):
        subprocess.run(["open", "-g", "-n", "-a", self.app, "--args", *SETTINGS], check=True)
        time.sleep(2.5)

    def quit(self, patience=0):
        """Without the Tray, Stow ends by itself once it has done what Finder asked for."""
        end = time.monotonic() + patience
        while self.running() and time.monotonic() < end: time.sleep(0.05)
        for sign in ("-TERM", "-KILL"):
            if not (left := self.running()): return
            subprocess.run(["kill", sign, *left], capture_output=True)
            time.sleep(0.3)


class Measurement:
    def __init__(self, versions, fixtures, runs, work, out):
        self.versions, self.fixtures, self.runs, self.work, self.out = versions, fixtures, runs, work, out
        self.rows, self.again = [], {}
        self.watcher = work / "measure-extraction"
        subprocess.run(["swiftc", "-O", SCRIPTS / "measure-extraction.swift", "-o", self.watcher], check=True)

    def add(self, version, fixture, way, **values):
        row = {"version": version.label, "app": version.app.stem, "archive": fixture.name, "way": way, **values}
        self.rows.append(row)
        with open(self.out / "runs.jsonl", "a") as file: file.write(json.dumps(row) + "\n")
        shown = ", ".join(f"{key} {value:.0f}" if isinstance(value, float) else f"{key} {value}" for key, value in values.items() if key != "clock")
        print(f"{version.label} {fixture.name} {way}: {shown}", flush=True)

    def turns(self, rounds):
        """Each version first as often as the others."""
        for number in range(rounds): yield number, self.versions if number % 2 == 0 else self.versions[::-1]

    def extract(self, version, fixture, way, **more):
        archive, asks = fixture.place(self.work / "Finder"), fixture.password is not None
        if way == "closed" and version.is_new: more["first"] = True
        version.is_new = False
        done = subprocess.run([self.watcher, version.app, archive, "window" if asks else "files", str(PATIENCE), *SETTINGS], capture_output=True, text=True)
        if done.returncode: raise Unmeasured(f"Stow couldn't be reached: {done.stderr.strip()}")
        seen = json.loads(done.stdout)
        if asks: failed = None if "window" in seen else f"no question within {PATIENCE} s"
        elif "done" not in seen: failed = f"not done within {PATIENCE} s"
        else: failed = fixture.problem(self.work / "Finder")
        self.add(version, fixture, way, **seen, **more, **({"failed": failed} if failed else {}))

    def closed(self, fixture):
        for _, versions in self.turns(self.runs):
            for version in versions:
                self.extract(version, fixture, "closed")
                version.quit(0 if fixture.password else 5)

    def open(self, fixture):
        # A question stays open, so there Stow is started for each run.
        rounds, each = (self.runs, 1) if fixture.password else (2, -(-self.runs // 2))
        for _, versions in self.turns(rounds):
            for version in versions:
                version.start()
                for _ in range(each):
                    self.extract(version, fixture, "open")
                    time.sleep(1)
                version.quit()

    def window(self, fixture):
        # One extraction for each start: up to 0.1.28, the last one's "done" was taken for the next one's.
        for number, versions in self.turns(self.runs):
            for version in versions:
                if fixture.password and not version.takes_passwords: continue
                folder = self.work / "Window"
                clear(folder)
                fixture.place(folder)
                (folder / "Out/Extracted").mkdir(parents=True)
                command = [version.app / "Contents/MacOS/Stow", "-StowSpeedRun", folder, "-StowSpeedRunSteps", "open,extract,stop" if number < 2 else "open,extract",
                           "-StowExtractFolder", folder / "Out/Extracted", *SETTINGS]
                if fixture.password: command += ["-StowSpeedRunPassword", fixture.password]
                try: said = subprocess.run(command, capture_output=True, text=True, timeout=PATIENCE).stdout
                except subprocess.TimeoutExpired as late: said = (late.stdout or b"").decode()
                finally: version.quit()
                self.read(version, fixture, said)

    def read(self, version, fixture, said):
        lines = [(name, dict(re.findall(r"(\w+)=(-?\d+)", rest))) for name, rest in re.findall(r"^speed-run (\S+) ?(.*)$", said, re.M)]
        for name, values in lines:
            if name == "open": self.add(version, fixture, "listing", done=float(values["full"]))
            if name == "extract-all":
                failed = None
                if "finished" not in values: failed = f"nothing within {PATIENCE} s"
                elif "bytes" in values and (int(values["files"]), int(values["bytes"])) != (len(fixture.files), fixture.size):
                    failed = f"{values['files']} files with {values['bytes']} bytes"
                self.add(version, fixture, "window", done=float(values.get("finished", 0)), stall=float(values["stall"]), peak=float(values["peak"]),
                         **({"clock": int(values["clock"])} if "clock" in values else {}), **({"failed": failed} if failed else {}))
            if name.startswith("stop-"): self.add(version, fixture, "stop", done=float(values["cleaned"]), capsule=float(values["capsule"]))
        if not any(name == "extract-all" for name, _ in lines): self.add(version, fixture, "window", failed=f"nothing within {PATIENCE} s")

    # What it says -------------------------------------------------------------------------------------------------

    def values(self, version, archive, way, key="done", first=False, rows=None):
        """A new copy's first start is another matter, and only counted when it's asked for."""
        return [row[key] for row in (self.rows if rows is None else rows) if (row["app"], row["archive"], row["way"]) == (version.app.stem, archive, way)
                and key in row and "failed" not in row and row.get("first", False) == first]

    @staticmethod
    def key(archive, way): return "window" if archive.password and way in ("closed", "open") else "done"

    def is_slower(self, archive, way, rows=None):
        if len(self.versions) < 2 or way == "stop": return False
        now, before = (self.values(version, archive.name, way, self.key(archive, way), rows=rows) for version in self.versions[:2])
        if not now or not before: return False
        share, margin = LIMITS.get(way, OTHERWISE)
        usual = statistics.median(before)
        return statistics.median(now) > max(usual * (1 + share), usual + margin) and min(now) > usual

    def look_again(self):
        """Measures what looks slower once more, by itself."""
        for archive in self.fixtures:
            for way, lines in (("closed", ["closed"]), ("open", ["open"]), ("window", ["listing", "window"])):
                if not (suspects := [line for line in lines if self.is_slower(archive, line)]): continue
                print(f"{archive.name}, {way}: slower than before, so once more", flush=True)
                known = len(self.rows)
                getattr(self, way)(archive)
                for line in suspects: self.again[archive.name, line] = self.is_slower(archive, line, self.rows[known:])

    def table(self):
        lines = ["| Archive | Way | " + " | ".join(version.label for version in self.versions) + " | |",
                 "| --- | --- |" + " ---: |" * len(self.versions) + " --- |"]
        for archive in self.fixtures:
            for way in WAYS_MEASURED:
                all_runs = [self.values(version, archive.name, way, self.key(archive, way)) for version in self.versions]
                if not any(all_runs): continue
                verdict = {None: "", True: "**slower**", False: "slower at first, not when measured again"}[self.again.get((archive.name, way))]
                name = WAYS_MEASURED[way] + (", until it asks" if self.key(archive, way) == "window" else "")
                lines.append(f"| {archive.name} | {name} | " + " | ".join(map(spread, all_runs)) + f" | {verdict} |")
        for archive in self.fixtures:
            first = [self.values(version, archive.name, "closed", self.key(archive, "closed"), first=True) for version in self.versions]
            if any(first): lines.append(f"| {archive.name} | closed, a new copy's first start | " + " | ".join(map(spread, first)) + " | |")
        return "\n".join(lines)

    def signs(self):
        """How soon Stow shows that it's busy, where it takes long enough for that."""
        found = [(archive.name, way, [self.values(version, archive.name, way, "window") for version in self.versions])
                 for archive in self.fixtures if not archive.password for way in ("closed", "open")]
        lines = ["| Archive | Way | " + " | ".join(version.label for version in self.versions) + " |", "| --- | --- |" + " ---: |" * len(self.versions)]
        lines += [f"| {name} | {way} | " + " | ".join(map(spread, runs)) + " |" for name, way, runs in found if any(runs)]
        return "\n".join(lines) if len(lines) > 2 else "None took long enough."

    def peaks(self):
        lines = ["| Archive | " + " | ".join(version.label for version in self.versions) + " |", "| --- |" + " ---: |" * len(self.versions)]
        for archive in self.fixtures:
            peaks = [self.values(version, archive.name, "open", "peak") for version in self.versions]
            if any(peaks): lines.append(f"| {archive.name} | " + " | ".join(f"{max(values):.0f} MB" if values else "–" for values in peaks) + " |")
        return "\n".join(lines)

    def steps(self, marks):
        """Where the time goes, from the marks that newer versions leave. The first start is among them."""
        lines = ["| Archive | Way | before the list | list | 7-Zip | check | place | mark | the rest |", "| --- | --- |" + " ---: |" * 7]
        for archive in self.fixtures:
            for way in ("closed", "open", "window"):
                found = []
                for row in self.rows:
                    if (row["app"], row["archive"], row["way"]) != (self.versions[0].app.stem, archive.name, way) or "done" not in row or "failed" in row or "clock" not in row: continue
                    start, end = row["clock"], row["clock"] + row["done"] * 1e6
                    inside = [(STEPS[name], begin, finish) for name, begin, finish in marks if begin >= start and begin <= end]
                    if not inside: continue
                    took = collections.Counter()
                    for name, begin, finish in inside: took[name] += (min(finish, end) - begin) / 1e6
                    # In the window, the list was read before the click.
                    took["before"] = (min(begin for _, begin, _ in inside) - start) / 1e6
                    took["rest"] = row["done"] - sum(took.values())
                    found.append(took)
                if found: lines.append(f"| {archive.name} | {way} | " + " | ".join(f"{statistics.median(took[name] for took in found):.0f}" for name in ("before", "list", "7-Zip", "check", "place", "mark", "rest")) + " |")
        return "\n".join(lines) if len(lines) > 2 else None


def spread(runs):
    if not runs: return "–"
    if len(runs) == 1: return f"{runs[0]:.0f}"
    return f"{statistics.median(runs):.0f} ({min(runs):.0f}–{max(runs):.0f}, n={len(runs)})"


# Marks ------------------------------------------------------------------------------------------------------------

class Marks:
    """The steps Stow and its engine mark, from macOS's log."""

    def __init__(self, path):
        self.path = path
        self.file = open(path, "w")
        self.process = subprocess.Popen(["/usr/bin/log", "stream", "--signpost", "--style", "ndjson", "--predicate",
                                         'subsystem == "app.stow.Stow" AND category == "extraction"'], stdout=self.file, stderr=subprocess.DEVNULL)

    def read(self):
        time.sleep(1.5)
        self.process.terminate()
        self.process.wait()
        self.file.close()
        numbers = (ctypes.c_uint32 * 2)()
        ctypes.CDLL(None).mach_timebase_info(numbers)
        begun, marks = {}, []
        for line in self.path.read_text(errors="replace").splitlines():
            try: event = json.loads(line)
            except ValueError: continue
            if event.get("signpostName") not in STEPS: continue
            key, at = (event["processID"], event["signpostID"], event["signpostName"]), event["machTimestamp"] * numbers[0] / numbers[1]
            if event["signpostType"] == "begin": begun[key] = at
            elif key in begun: marks.append((event["signpostName"], begun.pop(key), at))
        return marks


def needs_a_screen():
    root = plistlib.loads(subprocess.run(["ioreg", "-n", "Root", "-d1", "-a"], capture_output=True).stdout)
    if root.get("IOConsoleLocked", False): raise Unmeasured("the screen is locked, and no window would be drawn")
    graphics = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    if graphics.CGDisplayIsAsleep(graphics.CGMainDisplayID()): raise Unmeasured("the display is asleep, and nothing is drawn then")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("apps", type=pathlib.Path, nargs="+", metavar="Stow.app", help="the version to look at first, then what it's compared with")
    parser.add_argument("--only", help=f"archives, separated by commas: {', '.join(FIXTURES)}")
    parser.add_argument("--ways", help=f"separated by commas: {', '.join(WAYS)}")
    parser.add_argument("--runs", type=int, default=8, help="of each version, archive and way (8)")
    parser.add_argument("--out", type=pathlib.Path, help="where every run is written down")
    options = parser.parse_args()
    names, ways = (options.only or ",".join(FIXTURES)).split(","), (options.ways or ",".join(WAYS)).split(",")
    if unknown := (set(names) - set(FIXTURES)) | (set(ways) - set(WAYS)): parser.error(f"unknown: {', '.join(unknown)}")
    for app in options.apps:
        if not (app / "Contents/MacOS/Stow").is_file(): parser.error(f"no Stow at {app}")
    if not (ROOT / "Vendor/7zip/7zz").exists(): raise Unmeasured("7-Zip is missing: run scripts/fetch-7zip.sh")
    needs_a_screen()

    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    work = pathlib.Path(tempfile.mkdtemp(prefix="stow-extraction.", dir="/private/tmp"))
    out = options.out.resolve() if options.out else pathlib.Path(tempfile.mkdtemp(prefix="stow-extraction-times.", dir="/private/tmp"))
    out.mkdir(parents=True, exist_ok=True)
    (out / "runs.jsonl").unlink(missing_ok=True)
    awake = subprocess.Popen(["caffeinate", "-dimsu", "-w", str(os.getpid())])
    versions, marks = [], None
    try:
        if shutil.disk_usage(work).free < 3 << 30: raise Unmeasured("it takes 3 GB of space")
        versions += [Version(app.resolve(), f"Stow {number}", work) for number, app in enumerate(options.apps, 1)]
        fixtures = [FIXTURES[name](work / "Archives" / name) for name in FIXTURES if name in names]
        for fixture in fixtures: print(f"{fixture.name}: {len(fixture.files)} files, {fixture.size:,} bytes, {fixture.packed:,} packed in {len(fixture.archives)}", flush=True)
        measurement = Measurement(versions, fixtures, options.runs, work, out)
        marks = Marks(out / "steps.ndjson")
        for fixture in fixtures:
            for way in WAYS:
                if way in ways: getattr(measurement, way)(fixture)
        measurement.look_again()
        report = f"Milliseconds: median (fastest–slowest, runs)\n\n{measurement.table()}\n\nUntil the progress shows, where it takes longer than half a second:\n\n{measurement.signs()}\n\nThe most memory Stow, its engine and 7-Zip had together (`open`):\n\n{measurement.peaks()}\n"
        if steps := measurement.steps(marks.read()): report += f"\nWhere the time goes in {versions[0].label}, median ms:\n\n{steps}\n"
        failed = [row for row in measurement.rows if "failed" in row]
        for row in failed: report += f"\nFAILED: {row['version']} {row['archive']} {row['way']}: {row['failed']}"
        (out / "report.md").write_text(report)
        print(f"\n{report}\nEvery run: {out}/runs.jsonl")
        needs_a_screen()
        sys.exit(1 if failed or any(measurement.again.values()) else 0)
    finally:
        awake.kill()
        if marks and marks.process.poll() is None: marks.process.kill()
        for version in versions: version.quit()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    try:
        main()
    except Unmeasured as reason:
        print(reason, file=sys.stderr)
        sys.exit(2)
