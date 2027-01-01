#!/usr/bin/env python3
"""The long test before a release, on a Mac that's left alone for a little over two hours.

    scripts/long-release-test.py /Volumes/Stow/Stow.app        the app in the draft's DMG
    scripts/long-release-test.py                               a Release build of this checkout
    scripts/long-release-test.py --quick                       a little of everything but the last part, in 15 minutes
    scripts/long-release-test.py --only tests --rounds 20      for a whole night

CI runs every test once, with the same few seeds each time. A fault that shows once in a thousand archives, or
once in four hundred runs, gets past that. This looks for those, with other archives and other sequences each
time, and finishes with one table. Check out the commit the app was built from first: the tests are its own.

    build       check-release-build.py in full, with more closes: the finished app, as Finder and people use it, and
                as an update to the installed Stow, or to --previous.
    memory      measure-memory.sh: every step within its budget.
    speed       measure-extraction.py: from the click until the files are there, beside the installed Stow or --previous.
    archives    Thousands of new archives, locked, damaged and cut off. What Stow says of each has to be true.
    windows     Random sequences of what happens to windows, and nothing may be left behind.
    damage      Fuzzing, and packing, editing and stopping, many times over.
    tests       All tests, three times, 22 minutes each.

A failure that nobody can explain holds the release, also when it doesn't come back: that's what the rare ones
look like. The logs stay, with the seed, and the archives that Stow was wrong about.

Needs an unlocked Mac with the display on, about 10 GB of space and Vendor/ (scripts/fetch-7zip.sh). Stow's windows
come and go all the time. The installed Stow isn't touched, nor its settings, nor the registered extensions.
Exits with 1 when something failed, and with 2 when it couldn't be checked, which says nothing about the build.
"""
import argparse, base64, collections, ctypes, os, pathlib, plistlib, random, re, shutil, signal, subprocess, sys, tempfile, time

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts"
PARTS = ["build", "memory", "speed", "archives", "windows", "damage", "tests"]
REPORTS = pathlib.Path.home() / "Library/Logs/DiagnosticReports"
# One at a time on a Mac: builds share a folder's lock, and two test hosts would share their windows.
LOCK = pathlib.Path("/private/tmp/stow-hosted-tests.lock")
SPACE = 10 << 30


class Unchecked(Exception):
    """It says nothing about Stow."""


class Amounts:
    def __init__(self, quick):
        self.closes, self.archives, self.sequences = (2, 300, 10) if quick else (20, 10_000, 150)
        self.fuzz_minutes, self.stress, self.rounds = (1, 5, 1) if quick else (9, 300, 3)
        self.extractions = 2 if quick else 8


class LongTest:
    def __init__(self, options, out):
        self.options, self.out, self.rows = options, out, []
        self.derived = options.derived.resolve() if options.derived else out / "DerivedData"
        self.amounts, self.app, self.built = Amounts(options.quick), options.app, False
        for name in ("archives", "sequences", "rounds"):
            if (given := getattr(options, name)) is not None: setattr(self.amounts, name, given)

    # Building, and tests in the app ---------------------------------------------------------------------------

    def xcodebuild(self, log, *arguments, settings=None, minutes=60):
        """Its exit code, or None when it was stopped here."""
        command = ["lockf", "-k", "-t", "3600", LOCK, "xcodebuild", "-project", "Stow.xcodeproj", "-scheme", "Stow",
                   "-derivedDataPath", self.derived, *arguments]
        environment = {**os.environ, **{f"TEST_RUNNER_{name}": str(value) for name, value in (settings or {}).items()}}
        with open(log, "w") as out:
            process = subprocess.Popen(command, cwd=ROOT, env=environment, stdout=out, stderr=subprocess.STDOUT, start_new_session=True)
        try: return process.wait(minutes * 60)
        except subprocess.TimeoutExpired:
            return None
        finally:
            if process.poll() is None: os.killpg(process.pid, signal.SIGTERM)
            self.unregister()

    def unregister(self):
        """What Xcode builds, it registers. The installed Stow's extensions have to stay the ones in use."""
        for extension in self.derived.glob("Build/Products/*/Stow.app/Contents/PlugIns/*.appex"):
            subprocess.run(["pluginkit", "-r", extension], capture_output=True)

    def build(self, configuration, *arguments):
        log = self.out / f"build {configuration}.log"
        print(f"Building ({configuration})", flush=True)
        if self.xcodebuild(log, "-configuration", configuration, *arguments) != 0:
            errors = sorted({line.strip() for line in log.read_text(errors="replace").splitlines() if " error: " in line})
            raise Unchecked(f"it doesn't build: {'; '.join(errors[:3]) or log}")

    def hosted(self, name, *only, settings=None, minutes=60, every_test=False):
        """What failed, and the log."""
        needs_a_screen()
        if not self.built:
            self.build("Debug", "build-for-testing")
            self.built = True
        log, results = self.out / f"{name}.log", self.out / f"{name}.xcresult"
        ended = self.xcodebuild(log, "test-without-building", *(f"-only-testing:StowTests/{suite}" for suite in only),
                                "-resultBundlePath", results, settings=settings, minutes=minutes)
        said = log.read_text(errors="replace")
        problems = []
        if ended is None: problems.append(f"it didn't finish within {minutes} minutes")
        # A test that failed twice in a run is one problem.
        for test, why in dict(re.findall(r"✘ Test (.+?) recorded an issue(?: with .+?)? at (\S+:\d+)", said)).items():
            problems.append(f"{test} ({why})")
        if crashed := len(re.findall(r"Restarting after unexpected exit|Crash: Stow", said)): problems.append(f"the test app crashed {crashed} times")
        if ended is not None:
            for check in (["ci-assert-tests.sh"], ["check-tests-ran.py"] if every_test else None):
                if not check: continue
                done = subprocess.run([SCRIPTS / check[0], results], capture_output=True, text=True)
                with open(log, "a") as file: file.write(done.stdout + done.stderr)
                if done.returncode and not problems: problems.append((done.stderr or done.stdout).strip().splitlines()[-1])
            if ended and not problems: problems.append(f"xcodebuild ended with {ended}")
        if not problems: shutil.rmtree(results, ignore_errors=True)
        return problems, said

    # The parts ------------------------------------------------------------------------------------------------

    def finished_app(self):
        if not self.app:
            self.build("Release", "ENABLE_DEBUG_DYLIB=NO", "build")
            self.app = self.derived / "Build/Products/Release/Stow.app"
        return self.app

    def previous(self, app):
        """The version people have now, unless that's `app` itself."""
        previous = self.options.previous or pathlib.Path("/Applications/Stow.app")
        return [previous] if previous.exists() and build_of(previous) != build_of(app) else []

    def part_build(self):
        app = self.finished_app()
        needs_a_screen()
        older = ["--previous", *previous] if (previous := self.previous(app)) else []
        done = self.script("check-release-build.py", app, *older, "--rounds", self.amounts.closes, "--out", self.out / "build",
                           "--only", "folders,opening,extracting,everyday,disks,dragging,closing,glance,forward,update")
        rows = re.findall(r"^\| (\w+) \| (ok|FAILED|NOT CHECKED) \| [^|]+ \| (.*) \|$", done.stdout, re.M)
        if not rows: raise Unchecked((done.stderr or done.stdout).strip().splitlines()[-1])
        problems = [f"{part}: {said}" for part, result, said in rows if result == "FAILED"]
        if not problems and (missed := [f"{part}: {said}" for part, result, said in rows if result == "NOT CHECKED"]): raise Unchecked("; ".join(missed))
        return problems, f"{', '.join(part for part, _, _ in rows)}: {self.amounts.closes} closes for each way and window"

    def part_memory(self):
        app = self.finished_app()
        needs_a_screen()
        done = self.script("measure-memory.sh", app, "--out", self.out / "memory")
        last = (done.stdout + done.stderr).strip().splitlines()[-3:]
        if done.returncode == 2 or "asleep" in done.stderr: raise Unchecked(last[-1])
        return ([] if done.returncode == 0 else ["; ".join(line.strip() for line in last)]), "every step within its budget"

    def part_speed(self):
        app = self.finished_app()
        needs_a_screen()
        done = self.script("measure-extraction.py", app, *(previous := self.previous(app)), "--runs", self.amounts.extractions, "--out", self.out / "speed")
        if done.returncode not in (0, 1): raise Unchecked((done.stderr or done.stdout).strip().splitlines()[-1])
        problems = re.findall(r"^FAILED: (.+)$", done.stdout, re.M)
        problems += [f"slower than before: {archive}, {way}" for archive, way in re.findall(r"^\| ([^|]+) \| ([^|]+) \|.*\*\*slower\*\*", done.stdout, re.M)]
        if done.returncode and not problems: problems.append((done.stderr or done.stdout).strip().splitlines()[-1])
        return problems, "as fast as before" if previous else "measured, with no earlier version beside it"

    def part_archives(self):
        problems, said = self.hosted("archives", "ArchiveTruthTests", settings={"STOW_TRUTH_ARCHIVES": self.amounts.archives},
                                     minutes=10 + self.amounts.archives // 300)
        what = re.search(r"TRUTH (\d+ archives from seed \d+) in \d+ s: (.+)", said)
        if problems and (kept := self.keep_archives(said)): problems.append(f"{kept} of the archives are kept beside the log")
        if not what and not problems: problems.append("the test didn't say what it did")
        return problems, f"{what[1]}, {what[2]}: everything Stow said was true" if what else ""

    def keep_archives(self, said):
        """The test can't write where this can read, so it prints them, in pieces."""
        pieces = collections.defaultdict(dict)
        for seed, name, number, piece in re.findall(r"TRUTH-ARCHIVE (\d+) (\S+) (\d+) ([A-Za-z0-9+/=]+)$", said, re.M): pieces[seed, name][int(number)] = piece
        whole = {f"{seed}-{name}": found for (seed, name), found in pieces.items() if sorted(found) == list(range(len(found)))}
        for name, found in whole.items():
            (self.out / "wrong about").mkdir(exist_ok=True)
            (self.out / "wrong about" / name.replace("/", "_")).write_bytes(base64.b64decode("".join(found[number] for number in range(len(found)))))
        return len(whole)

    def part_windows(self):
        seed = random.randrange(1, 1 << 31)
        problems, said = self.hosted("windows", "WindowSequenceTests", settings={"STOW_WINDOW_SEQUENCES": self.amounts.sequences, "STOW_WINDOW_SEED": seed},
                                     minutes=20 + self.amounts.sequences // 5)
        return problems, f"{self.amounts.sequences} sequences from seed {seed}, and as many comparisons"

    def part_damage(self):
        seed, minutes = random.randrange(1, 1 << 31), self.amounts.fuzz_minutes
        problems, _ = self.hosted("fuzzing", "FuzzTests", settings={"STOW_FUZZ_MINUTES": minutes, "STOW_FUZZ_ITERATIONS": 100_000, "STOW_FUZZ_SEED": seed},
                                  minutes=20 + 2 * minutes)
        more, _ = self.hosted("stress", "ArchiveStressTests", settings={"STOW_STRESS_ROUNDS": self.amounts.stress, "STOW_STRESS_SEED": seed}, minutes=60)
        return problems + more, f"{minutes} minutes of fuzzing and {self.amounts.stress} rounds of everything else, from seed {seed}"

    def part_tests(self):
        failed, count = collections.Counter(), 0
        for number in range(1, self.amounts.rounds + 1):
            print(f"tests, {number} of {self.amounts.rounds}", flush=True)
            problems, said = self.hosted(f"tests {number}", every_test=True, minutes=90)
            failed.update(problems)
            if found := re.findall(r"Test run with (\d+) tests", said): count = max(count, int(found[-1]))
        rounds = self.amounts.rounds
        return [f"{problem}, in {times} of {rounds} rounds" for problem, times in failed.most_common()], f"{count} tests, {rounds} times"

    # The rest ---------------------------------------------------------------------------------------------------

    def script(self, name, *arguments):
        done = subprocess.run([SCRIPTS / name, *map(str, arguments)], cwd=ROOT, capture_output=True, text=True)
        (self.out / f"{name.partition('.')[0]}.log").write_text(done.stdout + done.stderr)
        return done

    def run(self, part):
        started, before = time.time(), reports()
        print(f"{part}", flush=True)
        try:
            problems, fine = getattr(self, f"part_{part}")()
            # A crash counts whoever noticed it: the engine is started again, and a test can pass all the same.
            if crashed := sorted(reports() - before): problems.append(f"macOS wrote crash reports: {', '.join(crashed[:4])}")
            result, said = ("FAILED", "; ".join(problems[:6]) + (f"; and {len(problems) - 6} more" if len(problems) > 6 else "")) if problems else ("ok", fine)
        except Unchecked as reason: result, said = "NOT CHECKED", str(reason)
        took = time.time() - started
        self.rows.append((part, result, f"{took / 60:.0f} min" if took > 90 else f"{took:.0f} s", said.replace("|", "/")))
        print(f"{part}: {result}, {self.rows[-1][2]}. {said[:300]}", flush=True)
        (self.out / "summary.md").write_text(self.table())

    def table(self):
        return "\n".join(["| Part | Result | Time | |", "| --- | --- | --- | --- |"] + [f"| {' | '.join(row)} |" for row in self.rows]) + "\n"


def reports():
    return {path.name for path in REPORTS.glob("*.ips") if re.match(r"(Stow|7zz)", path.name)}


def needs_a_screen():
    root = plistlib.loads(subprocess.run(["ioreg", "-n", "Root", "-d1", "-a"], capture_output=True).stdout)
    if root.get("IOConsoleLocked", False): raise Unchecked("the screen is locked, and no window would be drawn")
    graphics = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    if graphics.CGDisplayIsAsleep(graphics.CGMainDisplayID()): raise Unchecked("the display is asleep, and nothing is drawn then")


def build_of(app):
    return plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleVersion"]


def belongs_to_checkout(app):
    """A released build's number is the count of commits it was made from. Xcode's own builds say 1."""
    build = build_of(app)
    here = subprocess.run(["git", "rev-list", "--count", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    if build not in ("1", here):
        raise Unchecked(f"That's build {build}, and this checkout is build {here}: check out the commit the app was made from, or say --any-checkout.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("app", type=pathlib.Path, nargs="?")
    parser.add_argument("--only", help="parts, separated by commas")
    parser.add_argument("--previous", type=pathlib.Path, help="the version people update from, if not the installed one")
    parser.add_argument("--quick", action="store_true", help="a little of everything")
    parser.add_argument("--archives", type=int, help="how many archives")
    parser.add_argument("--sequences", type=int, help="how many sequences of windows")
    parser.add_argument("--rounds", type=int, help="how often all tests run")
    parser.add_argument("--out", type=pathlib.Path, help="where the logs go")
    parser.add_argument("--derived", type=pathlib.Path, help="build here, and keep it")
    parser.add_argument("--any-checkout", action="store_true", help="the app needn't be this commit's")
    options = parser.parse_args()
    parts = options.only.split(",") if options.only else PARTS[:-1] if options.quick else PARTS
    if unknown := set(parts) - set(PARTS): parser.error(f"no such part: {', '.join(unknown)}")
    if options.app:
        options.app = options.app.resolve()
        if not (options.app / "Contents/MacOS/Stow").is_file(): parser.error(f"no Stow at {options.app}")
        if not options.any_checkout: belongs_to_checkout(options.app)
    if not (ROOT / "Vendor/7zip/7zz").exists(): raise Unchecked("7-Zip is missing: run scripts/fetch-7zip.sh")
    if not (ROOT / "Stow.xcodeproj").exists(): raise Unchecked("Stow.xcodeproj is missing: run xcodegen generate")
    needs_a_screen()

    # Not below ~/Downloads, where macOS would ask about what the tests build.
    out = options.out.resolve() if options.out else pathlib.Path(tempfile.mkdtemp(prefix="stow-long-release-test.", dir="/private/tmp"))
    out.mkdir(parents=True, exist_ok=True)
    if (free := shutil.disk_usage(out).free) < SPACE: raise Unchecked(f"only {free >> 30} GB are free, and it takes {SPACE >> 30}")

    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    awake = subprocess.Popen(["caffeinate", "-dimsu", "-w", str(os.getpid())])
    test = LongTest(options, out)
    print(f"Logs: {out}", flush=True)
    try:
        for part in PARTS:
            if part in parts: test.run(part)
    finally:
        awake.kill()
        test.unregister()
        if not options.derived: shutil.rmtree(test.derived, ignore_errors=True)
    print(f"\n{test.table()}\nLogs: {out}")
    results = {row[1] for row in test.rows}
    if "FAILED" in results: print("\nA failure that nobody can explain holds the release, also when it doesn't come back.")
    sys.exit(0 if results == {"ok"} else 1 if "FAILED" in results else 2)


if __name__ == "__main__":
    try:
        main()
    except Unchecked as reason:
        print(reason, file=sys.stderr)
        sys.exit(2)
