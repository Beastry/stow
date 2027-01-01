#!/usr/bin/env python3
"""Checks a finished Stow.app for the faults that only finished builds have had.

    scripts/check-release-build.py <Stow.app> [--only folders,opening,extracting,everyday,disks,dragging,closing,glance,forward]
                                   [--rounds 6] [--ways small,button,…] [--out <folder>]

It drives a copy with an identity of its own that keeps Stow's sandbox (`copy-for-checking.sh`), and opens
archives with it through Launch Services, as Finder does. The app given isn't changed; the installed Stow, its
settings and everyone's archives are left alone.

    folders     An archive in an ordinary folder and one in Downloads open without macOS asking
                (`check-protected-folder.sh`). 0.1.24 waited for an answer.
    opening     Opening a large archive doesn't copy it. Stow copies without a word when it can't clone, and
                the first fix for 0.1.24 did that with every archive.
    extracting  Extract All gives the files that were packed, from ZIP, 7Z and TAR.GZ, and Stow doesn't write
                them a second time. What comes out of a download has its mark, and what doesn't has none: here
                and in the next two parts. A rename takes the mark off a file or an app, but only in a folder
                someone chose, so tests can't show it.
    everyday    A file in a folder previewed with Quick Look, the archive closed and opened again, and some of it
                extracted, from ZIP and 7Z, and a folder of that packed by a preset from Finder's menu that packs at
                once (#567). Files put into a new folder of an archive, which is saved, and a new archive with folders
                of its own (#564). Pack… from Finder's menu, cancelled: no window stays, and Finder is in front (#572).
                An app in a disk image installed where an older one is: Cancel keeps the old one, Replace moves it to
                the Trash, on a disk made for it (#570).
    disks       The same on USB sticks, for which it makes images with exFAT and FAT32, and packing there too.
                Up to 0.1.26 nothing could be extracted to FAT32, and to exFAT no archive with a link in it.
    dragging    What's dragged out of an archive's list to a folder Stow has no access to, here and to such sticks: it
                arrives as it was packed, with a download's mark or none, and scripts and apps can be opened. Up to
                0.1.28 macOS refused them, because they kept its mark for what a sandboxed app makes; and a folder
                dragged out while Stow was still reading the archive came with part of its files. With hundreds
                of files at once, Stow stopped for good. Nothing moves
                the pointer: `drag-out.m` does what AppKit does when a drag begins and ends.
    closing     Archive windows close in every way there is, the first archive's and a second one's, while
                the main thread is busy. SwiftUI used to abort in about one close out of four (#460).
    glance      New Archive opens in front of the archive. To Glance and back, then quit: nothing hangs, nothing
                crashes, and no process stays behind.
    forward     Stow is behind another app, in every state it can be in: its window, Glance, minimized, hidden, with
                the Tray open, nothing open at all. Opened again as the Dock and Spotlight do, with an archive as
                Finder does, or from the Tray's menu, the right window is in front of everything. Up to 0.1.27
                Glance stayed behind.
    update      Not run unless asked for, with --previous <Stow.app>. What that version had open is still in Open Recent
                once this one has taken its place, and opens from there. Not Sparkle's own work: only builds
                signed by the team update themselves.
    group       Not run unless asked for. Stow writes to the App Group it shares with its Finder extension;
                without it, both use a pasteboard and say nothing, as every release up to 0.1.16 did (#431).
                Takes a build signed by the team, under its own name. So it's only for a Mac without a Stow,
                like the one that makes the release.

`extracting`, `everyday`, `disks`, `closing` and `glance` need a build with `App/Integration/ReleaseRun.swift` in it, `folders` and
`closing` macOS 27.3, because 27.0.1 doesn't show their faults. All of it takes about four minutes. Windows
come and go in front, so leave the Mac alone, unlocked and with its display on. `folders` and `opening` read
macOS's log, which takes an administrator's account. When something fails, logs and crash reports are kept in
the folder the last line names. Exits with 1 when something failed and 2 when it couldn't be checked.
"""
import argparse, concurrent.futures, contextlib, ctypes, glob, hashlib, itertools, json, os, pathlib, platform, plistlib, re, shutil, signal, stat, subprocess, sys, tempfile, time, unicodedata, zipfile

SCRIPTS = pathlib.Path(__file__).resolve().parent
PARTS = ["folders", "opening", "extracting", "everyday", "disks", "dragging", "closing", "glance", "forward"]
ASKED = ["group", "update"]
BESIDE = {"folders", "opening"}
WAYS = {  # As `ReleaseRunSession.Closing` has them.
    "small": "A small archive",
    "many": "100,000 files",
    "extracted": "Right after Extract All",
    "button": "With the red button",
    "reopened": "And opening it again within 0.15 s",
    "glance": "After going to Glance and back",
    "close-archive": "Close Archive",
    "close-archive-in-glance": "Close Archive in Glance",
    "quit": "And quitting within 0.06 s",
}
SLOW = {"many", "quit"}  # A third of the rounds.
PLACES = ("first", "second")
SHOWS = (27, 3)  # The macOS that showed 0.1.24's fault and #460. On 27.0.1 neither build did anything wrong.
A_SESSION = 3  # Closes, before Stow is started again.
IDENTIFIER = "app.stow.ReleaseCheck"
TEAM = "YNQ2233752"
LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
REPORTS = pathlib.Path.home() / "Library/Logs/DiagnosticReports"
STICKS = ("ExFAT", "MS-DOS FAT32")  # As hdiutil calls them.
MARK, DOWNLOAD = "com.apple.quarantine", "8D0B2A3C-6F0E-4B57-9C63-582582582582"
CROWD = 300  # Files dragged out together.
LARGE = 60  # MB dragged out at once, to see that it is moved.
MANY = 30_000  # Files in the archive that's dragged from while it's being read.
BIG = 200 << 20  # Bytes in the archive that must not be copied.
SILENCE = 45  # Seconds without a word from Stow, whose own limits are 20, …
EXTRACTING = 140  # … and 120 for Extract All.


class Unchecked(Exception):
    """It says nothing about the build."""


# What a process has written ---------------------------------------------------------------------------------

class Usage(ctypes.Structure):
    """rusage_info_v4 in <sys/resource.h>."""
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in (
        "user_time system_time pkg_idle_wkups interrupt_wkups pageins wired_size resident_size phys_footprint "
        "proc_start_abstime proc_exit_abstime child_user_time child_system_time child_pkg_idle_wkups "
        "child_interrupt_wkups child_pageins child_elapsed_abstime diskio_bytesread diskio_byteswritten "
        "cpu_time_qos_default cpu_time_qos_maintenance cpu_time_qos_background cpu_time_qos_utility "
        "cpu_time_qos_legacy cpu_time_qos_user_initiated cpu_time_qos_user_interactive billed_system_time "
        "serviced_system_time logical_writes lifetime_max_phys_footprint instructions cycles billed_energy "
        "serviced_energy interval_max_phys_footprint runnable_time").split()]


libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
libc = ctypes.CDLL("/usr/lib/libSystem.dylib")
libc.getxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
libc.getxattr.restype = ctypes.c_ssize_t
libc.sandbox_extension_issue_file.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
libc.sandbox_extension_issue_file.restype = ctypes.c_char_p


def written(pid):
    usage = Usage()
    return usage.logical_writes if libproc.proc_pid_rusage(pid, 4, ctypes.byref(usage)) == 0 else None


# Stow, started as Finder starts it --------------------------------------------------------------------------

def processes(copy):
    """The copy's own processes: Stow, its engine and 7-Zip."""
    found = subprocess.run(["pgrep", "-f", f"^{re.escape(str(copy))}/"], capture_output=True, text=True).stdout.split()
    return [int(pid) for pid in found]


def name_of(pid):
    buffer = ctypes.create_string_buffer(4096)
    libproc.proc_pidpath(pid, buffer, 4096)
    return buffer.value.decode(errors="replace").rsplit("/", 1)[-1]


def stop(copy):
    for pid in processes(copy):
        try: os.kill(pid, signal.SIGKILL)
        except ProcessLookupError: pass


class Stow:
    def __init__(self, copy, files, log, arguments=(), environment=()):
        self.copy, self.log, self.read = copy, log, 0
        self.writes = {}  # What each process has written, by its name and number.
        log.touch()
        self.earlier = set(processes(copy))  # One that was just stopped can take a moment to go.
        subprocess.run(["open", "-n", "-a", copy, *files, "--stdout", log, "--stderr", log,
                        *(word for value in environment for word in ("--env", value)), "--args",
                        "-ApplePersistenceIgnoreState", "YES", "-onboarding.completed", "<true/>",
                        # Without the Tray, Stow quits once its last window has closed.
                        "-tray.enabled", "<true/>", "-tray.menuBarIcon", "<false/>",
                        "-browse.archiveWindowMode", "browser",
                        "-extract.folderConflict", "keepBoth", "-extract.fileConflict", "keepBoth", *arguments], check=True)
        self.started = time.monotonic()
        self.pid = self.wait_for_process()

    def wait_for_process(self):
        while time.monotonic() < self.started + 20:
            for pid in processes(self.copy):
                if pid not in self.earlier and name_of(pid) == "Stow":
                    return pid
            time.sleep(0.05)
        raise Unchecked("the copy of Stow didn't start")

    @property
    def is_running(self):
        return name_of(self.pid) == "Stow"

    def measure(self):
        for pid in processes(self.copy):
            amount = written(pid)
            if amount is not None:
                self.writes[(name_of(pid), pid)] = amount

    def wrote(self, *names):
        return sum(amount for (name, _), amount in self.writes.items() if not names or name in names)

    def lines(self):
        """What the driver has said since the last call."""
        said = self.log.read_bytes()[self.read:]
        whole = said[:said.rfind(b"\n") + 1]
        self.read += len(whole)
        return [line.removeprefix("release-run ") for line in whole.decode(errors="replace").splitlines() if line.startswith("release-run ")]

    def follow(self, measuring=False):
        """Every line until Stow has gone. Then `gone`, or `hung` when it was stopped here."""
        heard, was_running, patience = time.monotonic(), True, SILENCE
        while True:
            for line in self.lines():
                heard, patience = time.monotonic(), EXTRACTING if line.startswith("extract ") else SILENCE
                with open(self.log.with_suffix(".times.txt"), "a") as times: times.write(f"{heard - self.started:7.2f} {line}\n")
                if line.startswith("stuck the display is asleep"): raise Unchecked(line.removeprefix("stuck "))
                yield line
            if not was_running:
                return (yield "gone")
            was_running = self.is_running
            if measuring:
                self.measure()
            if time.monotonic() - heard > patience:
                subprocess.run(["sample", str(self.pid), "2", "-file", self.log.with_suffix(".sample.txt")], capture_output=True)
                self.stop()
                return (yield "hung")
            time.sleep(0.05)

    def stop(self): stop(self.copy)


# The archives -----------------------------------------------------------------------------------------------

def make_tree(folder):
    """A little of what goes wrong when files are written: names, links, permissions, nothing at all."""
    for name, content in {"Read Me.txt": b"hello\n", "Notes/会议记录.txt": "会议".encode(), "Notes/Über uns.md": b"# \n",
                          "Notes/Deep/er/still/file.bin": os.urandom(1 << 20), "Empty.dat": b"", ".hidden": b"x",
                          "Tools/run.sh": b"#!/bin/sh\necho ok\n"}.items():
        path = folder / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
    (folder / "Nothing in here").mkdir()
    (folder / "Tools/run.sh").chmod(0o755)
    (folder / "Tools/shortcut").symlink_to("run.sh")
    for path in folder.rglob("*"):
        if not path.is_symlink():
            os.utime(path, (1_700_000_000, 1_700_000_000))


def zip_of(files, archive):
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_STORED) as out:
        for name, content in files:
            out.writestr(name, content)


def make_many(archive):
    zip_of(((f"Photos/{number // 50_000}/IMG_{number:06d}.jpg", b"") for number in range(100_000)), archive)


def differences(original, extracted, on_a_stick=False):
    """What isn't the same: names, kinds, contents, links, permissions, dates. A stick has no permissions, and macOS
    keeps what else it knows of a file there in another one, whose name starts with "._"."""
    def listing(root):
        return {unicodedata.normalize("NFC", str(path.relative_to(root))): path for path in root.rglob("*")
                if not (on_a_stick and path.name.startswith("._") and os.path.lexists(path.with_name(path.name[2:])))}
    if not extracted.is_dir():
        return [f"{extracted.name} is missing"]
    ours, theirs = listing(original), listing(extracted)
    found = [f"{original.name}/{name} is missing" for name in ours.keys() - theirs.keys()]
    found += [f"{original.name}/{name} is new" for name in theirs.keys() - ours.keys()]
    for name in ours.keys() & theirs.keys():
        a, b = ours[name], theirs[name]
        x, y = a.lstat(), b.lstat()
        what = None
        if stat.S_IFMT(x.st_mode) != stat.S_IFMT(y.st_mode): what = "is of another kind"
        elif a.is_symlink(): what = None if os.readlink(a) == os.readlink(b) else "points somewhere else"
        elif a.is_file() and not same_contents(a, b): what = "has other contents"
        elif a.is_file() and not on_a_stick and (x.st_mode ^ y.st_mode) & 0o100: what = "can no longer be run, or can now"
        elif a.is_file() and abs(x.st_mtime - y.st_mtime) > 2: what = "has another date"
        if what: found.append(f"{original.name}/{name} {what}")
    return sorted(found)


def set_mark(archive, download=None):
    """Makes it a download, or not one. Without this it has the mark of whoever started this script, if that's an app."""
    subprocess.run(["xattr", "-d", MARK, archive], capture_output=True)
    if download: subprocess.run(["xattr", "-w", MARK, f"0083;65e00000;Safari;{download}", archive], check=True)


def mark_of(item):
    value = ctypes.create_string_buffer(1024)
    length = libc.getxattr(os.fsencode(item), MARK.encode(), value, 1024, 0, 1)  # XATTR_NOFOLLOW
    return value.raw[:length].decode(errors="replace").rstrip("\0") if length >= 0 else None


def is_held_back(item):
    """macOS opens no app and runs no script that a sandboxed app made without leave: the mark's 4 says so."""
    return not item.name.startswith("._") and bool(int((mark_of(item) or "0").split(";")[0], 16) & 4)


def wrong_marks(item, download=None):
    """The files and apps in `item` that don't have the download's mark, or that have one without a download."""
    if item.is_symlink() or item.name.startswith("._"): return []  # On a stick, that's where the marks are.
    if item.is_dir() and item.suffix != ".app": return [wrong for child in sorted(item.iterdir()) for wrong in wrong_marks(child, download)]
    mark = mark_of(item)
    if (mark or "").endswith(f";{download}") if download else mark is None: return []
    return [f"{item.name} " + (f"has the mark {mark}" if mark else "doesn't have the download's mark")]


def make_app(path, version):
    (path / "Contents/MacOS").mkdir(parents=True)
    shutil.copy("/usr/bin/true", path / "Contents/MacOS/Tool")
    with open(path / "Contents/Info.plist", "wb") as info:
        plistlib.dump({"CFBundleExecutable": "Tool", "CFBundleIdentifier": "app.stow.ReleaseCheck.tool", "CFBundlePackageType": "APPL",
                       "CFBundleShortVersionString": version}, info)
    subprocess.run(["codesign", "--force", "--sign", "-", path], check=True, capture_output=True)


def same_contents(a, b):
    if a.stat().st_size != b.stat().st_size:
        return False
    with open(a, "rb") as one, open(b, "rb") as other:
        while block := one.read(1 << 20):
            if block != other.read(1 << 20):
                return False
    return True


# The check --------------------------------------------------------------------------------------------------

class Check:
    def __init__(self, app, previous, rounds, wanted, work, out):
        self.app, self.previous, self.rounds, self.wanted, self.work, self.out = app, previous, rounds, wanted, work, out
        self.started = time.time()
        self.rows, self.ways, self.kept = [], {}, set()
        # One for each window's closes, which run side by side. The first one does everything else.
        self.copies = {place: work / f"Stow{place.capitalize()}Check.app" for place in PLACES}
        self.copy = self.copies["first"]
        self.launches = itertools.count(1)

    def launch(self, files, arguments=(), copy=None, environment=()):
        return Stow(copy or self.copy, files, self.out / f"stow-{next(self.launches):03d}.log", arguments, environment)

    def drive(self, folder, files, steps, copy=None):
        return self.launch([folder / "Out", *files], ["-StowReleaseRun", folder, "-StowReleaseRunSteps", ",".join(steps),
                                                      "-StowReleaseRunArchives", ",".join(file.name for file in files),
                                                      "-StowExtractFolder", folder / "Out"], copy)

    def folder(self, name):
        folder = self.work / name
        (folder / "Out").mkdir(parents=True)
        (folder / "Out/Nothing to pack.txt").write_text("Stow won't ask to pack an empty folder.")
        return folder

    def crash_reports(self, expected=0):
        """The copies' own, which macOS writes a moment after a crash, or not at all when there were many. They're
        moved to the logs."""
        deadline = time.monotonic() + (10 if expected else 3)
        found = []
        while True:
            for path in map(pathlib.Path, glob.glob(str(REPORTS / "*.ips"))):
                try:
                    if path.stat().st_mtime < self.started or path in self.kept: continue
                    if not json.loads(path.open(errors="replace").readline()).get("bundleID", "").startswith(IDENTIFIER): continue
                    shutil.move(path, self.out / path.name)
                except (OSError, ValueError): continue  # Half written, or gone again.
                found.append(self.out / path.name)
            if len(found) > expected or time.monotonic() >= deadline: return found
            time.sleep(0.5)

    # Each part gives what it found wrong, and what to say when nothing is.

    def folders(self):
        needs_a_macos_that_shows_it()
        run = subprocess.run([SCRIPTS / "check-protected-folder.sh", self.app], capture_output=True, text=True)
        (self.out / "folders.log").write_text(run.stdout + run.stderr)
        said = run.stderr.strip() or run.stdout.strip() or "check-protected-folder.sh said nothing"
        if run.returncode not in (0, 1): raise Unchecked(said)
        return ([said.splitlines()[0]] if run.returncode else []), "macOS refused nothing and asked nothing, in Downloads either"

    def opening(self):
        archive = self.folder("opening") / "Big.zip"
        zip_of([("Big/noise.bin", os.urandom(BIG))], archive)
        # Stow says there how long the first listing took, in every build since 0.1.5.
        said = self.out / "opening.log"
        with open(said, "w") as file:
            watch = subprocess.Popen(["/usr/bin/log", "stream", "--style", "compact", "--predicate",
                                      'subsystem == "app.stow.Stow" AND category == "launch"'], stdout=file)
        try:
            deadline = time.monotonic() + 10
            while not said.stat().st_size and time.monotonic() < deadline: time.sleep(0.05)
            stow = self.launch([archive])
            def opened(): return f"Stow[{stow.pid}:" in said.read_text(errors="replace")
            deadline = time.monotonic() + 30
            while not opened() and time.monotonic() < deadline:
                stow.measure()
                time.sleep(0.03)
            for _ in range(10):
                stow.measure()
                time.sleep(0.1)
            stow.stop()
        finally:
            watch.kill()
        if not opened(): return ["the archive didn't open within 30 s"], ""
        if not any(name == "StowEngine" for name, _ in stow.writes): raise Unchecked("the engine wasn't seen")
        amount = f"{stow.wrote() >> 20} MB written to open an archive of {BIG >> 20} MB"
        return ([f"it was copied: {amount}"] if stow.wrote() > BIG // 10 else []), amount

    def extracting(self):
        folder, originals = self.folder("extracting"), self.work / "originals"
        for name in ("From ZIP", "From 7Z", "From TAR"): make_tree(originals / name)
        (originals / "Big").mkdir()
        (originals / "Big/noise.bin").write_bytes(os.urandom(BIG))
        os.utime(originals / "Big/noise.bin", (1_700_000_000, 1_700_000_000))
        make_app(originals / "Little.app", "1.0")
        def pack(*command): subprocess.run(command, check=True, cwd=originals, env={**os.environ, "COPYFILE_DISABLE": "1"})
        pack("zip", "-qry", folder / "a.zip", "From ZIP")
        pack("zip", "-qr0", folder / "b.zip", "Big")
        pack("tar", "--format", "7zip", "-cf", folder / "c.7z", "From 7Z")
        pack("tar", "-czf", folder / "d.tar.gz", "From TAR")
        pack("zip", "-qry", folder / "e.zip", "Little.app")
        for archive in folder.glob("?.*"): set_mark(archive, DOWNLOAD)
        stow = self.drive(folder, sorted(folder.glob("?.*")), ["extract"])
        problems, extracted, last = [], 0, ""
        for line in stow.follow(measuring=True):
            if line.startswith("extracted"): extracted += 1
            if line.startswith("stuck"): problems.append(line.removeprefix("stuck "))
            if line == "hung": problems.append(f"it stopped answering (after “{last}”)")
            if line == "gone" and not problems and last != "exited": problems.append(f"it crashed (after “{last}”)")
            last = line
        if not problems:
            for tree in sorted(originals.iterdir()):
                problems += differences(tree, folder / "Out" / tree.name) or wrong_marks(folder / "Out" / tree.name, DOWNLOAD)
            if stow.wrote("Stow") > BIG // 10:
                problems.append(f"Stow wrote {stow.wrote('Stow') >> 20} MB itself: the files were written twice")
        return problems, (f"{extracted} archives, every file as it was packed, with the download's mark; "
                          f"{BIG >> 20} MB extracted with {stow.wrote('Stow') >> 20} MB written by Stow itself")

    def everyday(self):
        problems, originals = [], self.work / "everyday"
        for name, tree, command in (("a.zip", "Mit ZIP", ("zip", "-qry")), ("b.7z", "Mit 7Z", ("tar", "--format", "7zip", "-cf"))):
            make_tree(originals / tree)
            folder = self.folder(f"everyday {name}")
            subprocess.run([*command, folder / name, tree], check=True, cwd=originals, env={**os.environ, "COPYFILE_DISABLE": "1"})
            download = DOWNLOAD if name == "a.zip" else None
            set_mark(folder / name, download)
            grouped = "Grouped " + name
            shutil.copy2(folder / name, folder / "Out" / grouped)
            found, said = self.steps(self.drive(folder, [folder / name], ["everyday", f"group:{grouped}", "pack-at-once:Notes", "cancel-pack:Notes"]))
            if not found:
                note = hashlib.sha256((originals / tree / "Notes/会议记录.txt").read_bytes()).hexdigest()
                if f"previewed {note}" not in said: found.append("the preview shows something else")
                out, there = folder / "Out", {path.name for path in (folder / "Out").iterdir()}
                if there != {"Notes", "Read Me.txt", "run.sh", "Nothing to pack.txt", "Notes Check.zip", grouped, "Grouped.zip"}: found.append(f"extracted: {', '.join(sorted(there))}")
                else:
                    found += differences(originals / tree / "Notes", out / "Notes")
                    found += [f"{file} has other contents" for file, path in (("Read Me.txt", "Read Me.txt"), ("run.sh", "Tools/run.sh"))
                              if not same_contents(originals / tree / path, out / file)]
                    for item in ("Notes", "Read Me.txt", "run.sh"): found += wrong_marks(out / item, download)
                    again = self.work / f"packed at once {name}"
                    subprocess.run(["ditto", "-xk", out / "Notes Check.zip", again], check=True)
                    found += [f"packed at once: {problem}" for problem in differences(originals / tree / "Notes", again / "Notes")]
                    found += self.grouped(originals / tree, out / grouped, out / "Grouped.zip")
            problems += [f"{name}: {problem}" for problem in found]
        return problems + [f"installing: {problem}" for problem in self.installing()], \
            "ZIP and 7Z: previewed, closed, opened again, some of it extracted and packed by a preset, files grouped in it and in a new archive, Pack cancelled; an app installed over an older one, and not without a yes"

    def grouped(self, original, edited, new):
        """The same files, two of them in another folder now, and nothing else."""
        problems = []
        for archive, others in ((edited, True), (new, False)):
            place = self.work / f"from {archive.parent.parent.name}" / archive.name
            wanted, found = place / "wanted" / original.name, place / "found"
            found.mkdir(parents=True)
            if others:
                shutil.copytree(original, wanted, symlinks=True)
                (wanted / "Together").mkdir()
                for name in ("Tools", "Read Me.txt"): (wanted / name).rename(wanted / "Together" / name)
            else:
                (wanted / "Empty").mkdir(parents=True)
                shutil.copytree(original / "Notes", wanted / "Together/Notes")
                shutil.copy2(original / "Read Me.txt", wanted / "Together")
            run = subprocess.run(["ditto", "-xk", archive, found] if archive.suffix == ".zip" else ["tar", "-xf", archive, "-C", found],
                                 capture_output=True, text=True)
            if run.returncode: problems.append(f"{archive.name} can't be extracted: {run.stderr.strip()}")
            else: problems += [f"{archive.name}: {problem}" for problem in differences(wanted, found / original.name if others else found)]
        return problems

    def installing(self):
        """On a disk of its own, so that the old app goes to the Trash there and not to anyone's own."""
        def hdiutil(*command): subprocess.run(["hdiutil", *command], check=True, capture_output=True)
        image, folder, new = self.work / "apps.dmg", self.work / "apps", self.work / "new app"
        folder.mkdir()
        make_app(new / "Tool.app", "2.0")
        hdiutil("create", "-size", "60m", "-fs", "APFS", "-volname", "APPS", image)
        hdiutil("attach", "-nobrowse", "-noautoopen", "-mountpoint", folder, image)
        try:
            make_app(folder / "Out/Tool.app", "1.0")
            hdiutil("create", "-srcfolder", new, "-volname", "Tool", "-format", "UDZO", folder / "Tool.dmg")
            problems, _ = self.steps(self.drive(folder, [folder / "Tool.dmg"], ["install"]))
            if not problems:
                problems = differences(new / "Tool.app", folder / "Out/Tool.app")
                if extra := {path.name for path in (folder / "Out").iterdir()} - {"Tool.app"}: problems.append(f"left behind: {', '.join(sorted(extra))}")
                if subprocess.run(["codesign", "--verify", "--strict", folder / "Out/Tool.app"], capture_output=True).returncode: problems.append("its signature is broken")
            return problems
        finally:
            subprocess.run(["hdiutil", "detach", "-force", folder], capture_output=True)

    def steps(self, stow):
        """What went wrong in a run, and everything it said."""
        problems, said = [], []
        for line in stow.follow():
            if line.startswith("stuck"): problems.append(line.removeprefix("stuck "))
            last = said[-1] if said else ""
            if line == "hung": problems.append(f"it stopped answering (after “{last}”)")
            if line == "gone" and not problems and last != "exited": problems.append(f"it crashed (after “{last}”)")
            said.append(line)
        return problems, said

    def disks(self):
        problems = []
        for format in STICKS:
            with self.stick(format, "packing") as (name, folder): problems += [f"{name}: {problem}" for problem in self.one_disk(folder)]
        return problems, "exFAT and FAT32: every file as it was packed, links too, nothing left beside them, and packed again"

    @contextlib.contextmanager
    def stick(self, format, purpose):
        name = format.split()[-1]
        image, folder = self.work / f"{purpose} {name}.dmg", self.work / f"{purpose} {name}"
        folder.mkdir()
        def hdiutil(*command): subprocess.run(["hdiutil", *command], check=True, capture_output=True)
        hdiutil("create", "-size", "100m", "-fs", format, "-volname", "STICK", image)
        hdiutil("attach", "-nobrowse", "-noautoopen", "-mountpoint", folder, image)
        try: yield name, folder
        finally: subprocess.run(["hdiutil", "detach", "-force", folder], capture_output=True)

    def one_disk(self, folder):
        originals, out, problems, last = self.work / "for sticks", folder / "Out", [], ""
        names = {"Aus ZIP": "a.zip", "Aus 7Z": "b.7z", "Aus TAR": "c.tar.gz"}
        if not originals.exists():
            for name in names: make_tree(originals / name)
        def pack(*command): subprocess.run(command, check=True, cwd=originals, env={**os.environ, "COPYFILE_DISABLE": "1"})
        pack("zip", "-qry", folder / "a.zip", "Aus ZIP")
        pack("tar", "--format", "7zip", "-cf", folder / "b.7z", "Aus 7Z")
        pack("tar", "-czf", folder / "c.tar.gz", "Aus TAR")
        for archive in names.values(): set_mark(folder / archive, DOWNLOAD)
        out.mkdir()
        (out / "Nothing to pack.txt").write_text("Stow won't ask to pack an empty folder.")
        stow = self.drive(folder, [folder / name for name in names.values()], ["extract", "pack:Aus ZIP"])
        for line in stow.follow():
            if line.startswith("stuck"): problems.append(line.removeprefix("stuck "))
            if line == "hung": problems.append(f"it stopped answering (after “{last}”)")
            if line == "gone" and not problems and last != "exited": problems.append(f"it crashed (after “{last}”)")
            last = line
        if problems: return problems
        for name in names: problems += differences(originals / name, out / name, on_a_stick=True) or wrong_marks(out / name, DOWNLOAD)
        there = {path.name for path in out.iterdir() if not path.name.startswith("._")}
        if extra := there - {*names, "Nothing to pack.txt", "Aus ZIP.zip"}: problems.append(f"left behind: {', '.join(sorted(extra))}")
        if "Aus ZIP.zip" not in there: return problems + ["the new archive is missing"]
        again = self.work / f"again {folder.name}"
        subprocess.run(["ditto", "-xk", out / "Aus ZIP.zip", again], check=True)
        # Links and all; what was a program isn't one any more, once it has been on such a disk.
        return problems + [f"packed again, {problem}" for problem in differences(originals / "Aus ZIP", again / "Aus ZIP", on_a_stick=True)]

    def dragging(self):
        library, copy = self.work / "drag-out.dylib", self.work / "StowDragCheck.app"
        made = subprocess.run(["xcrun", "clang", "-fobjc-arc", "-dynamiclib", "-framework", "AppKit", "-o", library, SCRIPTS / "drag-out.m"],
                              capture_output=True, text=True)
        if made.returncode: raise Unchecked(f"drag-out.m can't be built: {made.stderr.strip() or 'no compiler'}")
        if subprocess.run([SCRIPTS / "copy-for-checking.sh", self.app, copy, f"{IDENTIFIER}.drag", library]).returncode:
            raise Unchecked("no copy could be made of it")
        originals, archives = self.work / "to drag", {}
        make_tree(originals / "Folder")
        # On a stick, macOS names the files it keeps details in like this one. It's someone's own.
        (originals / "Folder/Notes/._mine.txt").write_text("mine")
        make_app(originals / "Folder/Tools/Inner.app", "1.0")
        make_app(originals / "Little.app", "1.0")
        shutil.copy2(originals / "Folder/Tools/run.sh", originals / "run.sh")
        shutil.copy2(originals / "run.sh", originals / "Folder/Tools/locked.sh")
        (originals / "Folder/Tools/locked.sh").chmod(0o555)
        shutil.copy2(originals / "Folder/Notes/Über uns.md", originals / "Über uns.md")
        for name, download in (("Mine.zip", None), ("Download.zip", DOWNLOAD)):
            archives[self.work / name] = download
            subprocess.run(["zip", "-qry", self.work / name, "."], check=True, cwd=originals)
            set_mark(self.work / name, download)
        problems = []
        def drag(disk, places, on_a_stick=False):
            for (archive, download), place in zip(archives.items(), places):
                problems.extend(f"{disk}, {archive.name}: {problem}" for problem in self.one_drag(copy, library, archive, download, originals, place, on_a_stick))
        def into(folder, name):
            (folder / name).mkdir()
            return folder / name
        try:
            # Dragged as soon as it's shown, while Stow still reads the rest. Up to 0.1.28 that brought only what was
            # listed by then, and Stow called it done. Only without entries for the folders, as `zip` and Finder write
            # them: with one, 7-Zip brings all that's in the folder.
            many = self.work / "many to drag"
            with zipfile.ZipFile(self.work / "Many.zip", "w") as archive:
                for number in range(MANY):
                    file = many / f"Many/{number // 1000}/{number}.txt"
                    file.parent.mkdir(parents=True, exist_ok=True)
                    file.touch()
                    archive.write(file, file.relative_to(many))
            set_mark(self.work / "Many.zip", DOWNLOAD)
            found = self.one_drag(copy, library, self.work / "Many.zip", DOWNLOAD, many, into(self.work, "dropped early"), False)
            missing = sum(problem.endswith(" is missing") for problem in found)
            if missing: problems.append(f"dragged early: {missing} files and folders of {MANY} files are missing")
            elif found: problems.append(f"dragged early: {found[0]}, and {len(found) - 1} more")
            drag("here", [into(self.work, "dropped"), into(self.work, "dropped too")])
            # Up to 0.1.28 Stow stopped for good with this many at once. Each holds more than a pipe does.
            crowd = self.work / "crowd to drag"
            crowd.mkdir()
            for number in range(CROWD): (crowd / f"{number}.bin").write_bytes(os.urandom(100_000))
            subprocess.run(["zip", "-qr0", self.work / "Crowd.zip", "."], check=True, cwd=crowd)
            set_mark(self.work / "Crowd.zip", DOWNLOAD)
            problems += [f"{CROWD} files: {problem}" for problem in self.one_drag(copy, library, self.work / "Crowd.zip", DOWNLOAD, crowd, into(self.work, "dropped together"), False)]
            # Stow writes it once, where it gets ready. Here it's moved from there, and that it isn't would go unnoticed.
            large = self.work / "large to drag"
            (large / "Large").mkdir(parents=True)
            (large / "Large/file.bin").write_bytes(os.urandom(1 << 20) * LARGE)
            subprocess.run(["zip", "-qr0", self.work / "Large.zip", "Large"], check=True, cwd=large)
            set_mark(self.work / "Large.zip", DOWNLOAD)
            problems += [f"a large one: {problem}" for problem in self.one_drag(copy, library, self.work / "Large.zip", DOWNLOAD, large, into(self.work, "dropped large"), False, most=LARGE * 3 // 2)]
            # Also right on the stick: then the folder Stow prepares things in is inside the one they're dropped into.
            for format in STICKS:
                with self.stick(format, "dragging") as (name, folder): drag(name, [folder, into(folder, "In here")], on_a_stick=True)
        finally:
            stop(copy)
            subprocess.run([LSREGISTER, "-u", copy], capture_output=True)
        return problems, "here and to exFAT and FAT32: files, folders, scripts and apps as they were packed, with the right mark, and they can be opened; a folder dragged while the archive is being read is complete"

    def one_drag(self, copy, library, archive, download, originals, place, on_a_stick, most=None):
        before, names = set(os.listdir(place)), [item.name for item in originals.iterdir()]
        def ticket(name):
            given = libc.sandbox_extension_issue_file(b"com.apple.app-sandbox.read-write", os.fsencode((place / name).resolve()), 0)
            if not given: raise Unchecked("macOS gave no ticket for a drop")
            return f"{(place / name).resolve()}\t{given.decode()}"
        stow = self.launch([archive], ["-browse.defaultView", "list"], copy=copy,
                           environment=[f"DYLD_INSERT_LIBRARIES={copy}/Contents/Frameworks/{library.name}", "STOW_DRAG_OUT=" + "\n".join(map(ticket, names))])
        problems, last = [], ""
        for line in stow.follow(measuring=most is not None):
            if line.startswith("stuck"): problems.append(line.removeprefix("stuck "))
            if line == "hung": problems.append(f"it stopped answering (after “{last}”)")
            if line == "gone" and not problems and last != "exited": problems.append(f"it crashed (after “{last}”)")
            last = line
        if most is not None:
            amount = stow.wrote("Stow") >> 20
            if amount > most: problems.append(f"Stow wrote {amount} MB, so it wasn't moved")
            if amount < most // 3: problems.append(f"only {amount} MB were seen being written, so this says nothing")
        if problems: return problems
        for name in names:
            original, dropped = originals / name, place / name
            if original.is_dir(): problems += differences(original, dropped, on_a_stick)
            elif not dropped.is_file(): problems.append(f"{name} is missing")
            elif not same_contents(original, dropped): problems.append(f"{name} has other contents")
            problems += wrong_marks(dropped, download) if dropped.exists() else []
            problems += [f"{item.name} can't be opened, it has a sandbox's mark" for item in (dropped, *dropped.rglob("*")) if is_held_back(item)]
        extra = {name for name in set(os.listdir(place)) - before - {unicodedata.normalize(form, name) for name in names for form in ("NFC", "NFD")} if not name.startswith(".")}
        if extra: problems.append(f"left behind: {', '.join(sorted(extra))}")
        if download or problems: return problems  # macOS would ask about a download that's opened.
        for tool in ("run.sh", "Folder/Tools/run.sh", "Folder/Tools/locked.sh", "Little.app/Contents/MacOS/Tool", "Folder/Tools/Inner.app/Contents/MacOS/Tool"):
            try: done = subprocess.run([place / tool], capture_output=True, timeout=20).returncode
            except OSError as error: done = error.strerror
            if done != 0: problems.append(f"{tool} can't be run: {done}")
        return problems

    def closing(self):
        needs_a_macos_that_shows_it()
        folder = self.folder("closing")
        for name in ("First", "Second"): zip_of([(f"{name}/file {n}.txt", b"hello") for n in range(12)], folder / f"{name}.zip")
        if "many" in self.wanted: make_many(folder / "Many.zip")
        self.ways = {(way, place): {"closes": 0, "crashes": 0, "returned": 0, "problem": None} for way in self.wanted for place in PLACES}
        with concurrent.futures.ThreadPoolExecutor() as together:
            for done in [together.submit(self.close_all, folder, place, self.copies[place]) for place in PLACES]: done.result()
        crashes, closes, returned = (sum(row[what] for row in self.ways.values()) for what in ("crashes", "closes", "returned"))
        reports = self.crash_reports(expected=crashes)
        problems = [f"{WAYS[way]}, {place} window: {row['problem']}" for (way, place), row in self.ways.items() if row["problem"]]
        if crashes: problems.insert(0, f"Stow crashed in {crashes} of {closes} closes")
        elif reports: problems.append(f"macOS wrote {len(reports)} crash reports")
        # Known, and rare in front of a person: it takes a Stow that isn't the active app (`presentWindow`).
        return problems, f"{closes} closes, no crash" + (f"; {returned} times the window came back and closed again" if returned else "")

    def close_all(self, folder, place, copy):
        """Few closes to a session, and many sessions: the first close after a launch crashed most often."""
        for way in self.wanted:
            row, silent = self.ways[way, place], 0
            rounds = max(2, self.rounds // 3) if way in SLOW else self.rounds
            last_archive = folder / ("Many.zip" if way == "many" else "First.zip" if place == "first" else "Second.zip")
            archives = [last_archive] if place == "first" else [folder / "First.zip", last_archive]
            while row["closes"] < rounds and not row["problem"]:
                times = 1 if way == "quit" else min(A_SESSION, rounds - row["closes"])
                stow, last = self.drive(folder, archives, [f"close:{way}:{place}:{times}"], copy), ""
                before = row["closes"]
                for line in stow.follow():
                    if line.startswith("close "): row["closes"] += 1
                    elif line.startswith("came-back"): row["returned"] += 1
                    elif line.startswith("stuck"): row["problem"] = line.removeprefix("stuck ")
                    elif line == "hung": row["problem"] = f"it stopped answering (after “{last}”)"
                    elif line == "gone" and last != "exited" and not row["problem"]:
                        if row["closes"] > before: row["crashes"] += 1
                        else: silent += 1
                    last = line
                if silent > 2: row["problem"] = f"it went away before the window closed, three times (after “{last}”)"

    def glance(self):
        folder = self.folder("glance")
        zip_of([(f"First/file {n}.txt", b"hello") for n in range(12)], folder / "First.zip")
        problems, sessions, slowest = [], 3, 0
        for _ in range(sessions):
            stow, last, quitting = self.drive(folder, [folder / "First.zip"], ["new-archive", "glance:3"]), "", None
            for line in stow.follow():
                if line == "quitting": quitting = time.monotonic()
                if line.startswith("stuck"): problems.append(line.removeprefix("stuck "))
                elif line == "hung": problems.append(f"it stopped answering (after “{last}”)")
                elif line == "gone" and last != "exited": problems.append(f"it crashed (after “{last}”)")
                last = line if not line.startswith("stuck") else "exited"
            if quitting: slowest = max(slowest, time.monotonic() - quitting)
            deadline = time.monotonic() + 10
            while processes(self.copy) and time.monotonic() < deadline: time.sleep(0.1)
            if left := {name_of(pid) for pid in processes(self.copy)}: problems.append(f"{', '.join(sorted(left))} kept running after Stow quit")
            stow.stop()
            if problems: break
        if (reports := self.crash_reports()) and not problems: problems.append(f"macOS wrote {len(reports)} crash reports")
        return problems, f"{sessions} new archives in front, {sessions * 3} times to Glance and back, {sessions} quits, the slowest in {slowest:.1f} s"

    def forward(self):
        folder = self.folder("forward")
        archive = folder / "First.zip"
        zip_of([(f"First/file {n}.txt", b"hello") for n in range(12)], archive)
        problems, times, last = [], [], ""
        # The other app is a second Stow, with its welcome window: every Mac has one here, and it's nobody's.
        other = self.launch([], copy=self.copies["second"])
        def come_forward(copy, *files): subprocess.run(["open", "-a", copy, *files], check=True)
        try:
            for way in ("again", "file", "tray"):
                stow = self.drive(folder, [archive], [f"forward:{way}"])
                for line in stow.follow():
                    word, _, rest = line.partition(" ")
                    if word == "behind": come_forward(other.copy)
                    elif word == way != "tray": come_forward(self.copy, *([archive] if way == "file" else []))
                    elif word == "came": times.append(int(rest.split()[-1]))
                    elif word == "wrong": problems.append(rest)
                    elif word == "stuck": problems.append(rest)
                    elif line == "hung": problems.append(f"it stopped answering (after “{last}”)")
                    elif line == "gone" and last != "exited" and not last.startswith("stuck"): problems.append(f"it crashed (after “{last}”)")
                    last = line
                stow.stop()
        finally:
            other.stop()
        return problems, f"{len(times)} times the right window came to the front, the slowest in {max(times, default=0) / 1000:.1f} s"

    def update(self):
        if not self.previous: raise Unchecked("there's no earlier version to update from: --previous <Stow.app>")
        folder, copy = self.folder("update"), self.work / "StowUpdateCheck.app"
        # The settings stay after a check, so nothing in them may have these names yet.
        old, new = [folder / f"{name} {int(time.time())}.zip" for name in ("Before", "Also before")], folder / "After.zip"
        for archive in (*old, new): zip_of([(f"{archive.stem}/file {n}.txt", b"hello") for n in range(12)], archive)
        problems = []
        try:
            for app, files, steps in ((self.previous, old, ["glance:1"]), (self.app, [new], [f"recent:{archive.name}" for archive in old])):
                shutil.rmtree(copy, ignore_errors=True)
                if subprocess.run([SCRIPTS / "copy-for-checking.sh", app, copy, f"{IDENTIFIER}.update"]).returncode: raise Unchecked(f"no copy could be made of {app}")
                stow, last = self.drive(folder, files, steps, copy), ""
                for line in stow.follow():
                    if line.startswith("stuck"): problems.append(line.removeprefix("stuck "))
                    elif line == "hung": problems.append(f"it stopped answering (after “{last}”)")
                    elif line == "gone" and last != "exited": problems.append(f"it crashed (after “{last}”)")
                    last = line if not line.startswith("stuck") else "exited"
                stow.stop()
                if problems and app == self.previous: raise Unchecked(f"the earlier version didn't get that far: {'; '.join(problems)}")
        finally:
            stop(copy)
            subprocess.run([LSREGISTER, "-u", copy], capture_output=True)
        return problems, f"what {version(self.previous)} had open opens from Open Recent"

    def group(self):
        signature = subprocess.run(["codesign", "-dv", self.app], capture_output=True, text=True).stderr
        if f"TeamIdentifier={TEAM}" not in signature: raise Unchecked("macOS opens the group only to builds signed by the team")
        library = pathlib.Path.home() / "Library"
        # On a runner, packaging has started the app before (`smoke-test-app.py`), and nobody's settings are there.
        if (library / "Containers/app.stow.Stow").exists() and not os.environ.get("GITHUB_ACTIONS"):
            raise Unchecked("this Mac has a Stow, and this would start as that one")
        # What the Finder extension needs to know for its menu, published at every launch.
        settings = library / f"Group Containers/{TEAM}.app.stow.Stow/finder-menu-settings.json"
        settings.unlink(missing_ok=True)
        stow = Stow(self.app, [], self.out / "group.log")
        deadline = time.monotonic() + 20
        while not settings.exists() and time.monotonic() < deadline: time.sleep(0.2)
        stow.stop()
        return ([] if settings.exists() else ["Stow wrote nothing to its App Group: the Finder extension only has the pasteboard"]), \
            "Stow's settings for the Finder extension are in the App Group"

    def run(self, part):
        started = time.monotonic()
        try:
            problems, fine = getattr(self, part)()
            result, said = ("FAILED", "; ".join(problems[:4]) + (f"; and {len(problems) - 4} more" if len(problems) > 4 else "")) if problems else ("ok", fine)
        except Unchecked as reason:
            result, said = "NOT CHECKED", str(reason)
        self.rows.append((part, result, f"{time.monotonic() - started:.0f} s", said))
        print(f"{part}: {result}", flush=True)

    def table(self):
        lines = ["| Part | Result | Time | |", "| --- | --- | --- | --- |"] + [f"| {' | '.join(row)} |" for row in sorted(self.rows, key=lambda row: (PARTS + ASKED).index(row[0]))]
        if self.ways:
            lines += ["", "| Closing | First window: crashes | Second window: crashes |", "| --- | --- | --- |"]
            def cell(way, place):
                row = self.ways[way, place]
                return f"{row['crashes']} of {row['closes']}" + (f", came back {row['returned']} times" if row["returned"] else "") + (f", then stopped: {row['problem']}" if row["problem"] else "")
            lines += [f"| {title} | {cell(way, 'first')} | {cell(way, 'second')} |" for way, title in WAYS.items() if way in self.wanted]
        return "\n".join(lines)


def version(app):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    return f"{info['CFBundleShortVersionString']} ({info['CFBundleVersion']})"


def needs_a_macos_that_shows_it():
    if tuple(map(int, platform.mac_ver()[0].split(".")[:2])) < SHOWS:
        raise Unchecked(f"this fault is only known to show on macOS {'.'.join(map(str, SHOWS))} and later, and this is {platform.mac_ver()[0]}")


def is_locked():
    root = plistlib.loads(subprocess.run(["ioreg", "-n", "Root", "-d1", "-a"], capture_output=True).stdout)
    return root.get("IOConsoleLocked", False)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("app", type=pathlib.Path)
    parser.add_argument("--only", default=",".join(PARTS), help="parts, separated by commas")
    parser.add_argument("--rounds", type=int, default=6, help="closes for each way and window")
    parser.add_argument("--ways", default=",".join(WAYS), help="ways to close, separated by commas")
    parser.add_argument("--previous", type=pathlib.Path, help="the version people update from")
    parser.add_argument("--out", type=pathlib.Path, help="where the logs go")
    options = parser.parse_args()
    app, parts = options.app.resolve(), options.only.split(",")
    if unknown := set(parts) - {*PARTS, *ASKED}: parser.error(f"no such part: {', '.join(unknown)}")
    for given in filter(None, (app, options.previous)):
        if not (given / "Contents/MacOS/Stow").is_file(): parser.error(f"no Stow at {given}")
    if is_locked(): raise Unchecked("The screen is locked, so no window would be drawn. Nothing was checked.")

    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    work = pathlib.Path(tempfile.mkdtemp(prefix="stow-release-check.", dir="/private/tmp"))
    out = options.out.resolve() if options.out else work.with_name(work.name.replace("check.", "check-logs."))
    out.mkdir(parents=True, exist_ok=True)
    check = Check(app, options.previous and options.previous.resolve(), options.rounds, options.ways.split(","), work, out)
    awake = subprocess.Popen(["caffeinate", "-du", "-w", str(os.getpid())])
    try:
        print(f"Stow {version(app)}, {app}", flush=True)
        if subprocess.run(["codesign", "--verify", "--deep", "--strict", app]).returncode: sys.exit("Its signature is broken.")
        for place, copy in check.copies.items():
            if subprocess.run([SCRIPTS / "copy-for-checking.sh", app, copy, f"{IDENTIFIER}.{place}"]).returncode:
                raise Unchecked("No copy could be made of it, so nothing was checked.")
        if set(parts) - {"folders", "opening", "group"} and b"StowReleaseRun" not in (app / "Contents/MacOS/Stow").read_bytes():
            raise Unchecked("This build has no ReleaseRun, so only the parts folders and opening can check it: --only folders,opening")
        # These two mind neither each other nor what's in front.
        with concurrent.futures.ThreadPoolExecutor() as together: list(together.map(check.run, BESIDE & set(parts)))
        for part in PARTS + ASKED:
            if part in parts and part not in BESIDE: check.run(part)
    finally:
        awake.kill()
        for copy in check.copies.values():
            stop(copy)
            subprocess.run([LSREGISTER, "-u", copy], capture_output=True)
        shutil.rmtree(work, ignore_errors=True)
    table = check.table()
    print(f"\n{table}")
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a") as file: file.write(f"\n### {app.name} checked\n\n{table}\n")
    results = {row[1] for row in check.rows}
    if results == {"ok"}:
        if not options.out: shutil.rmtree(out, ignore_errors=True)
        return
    print(f"\nLogs: {out}")
    sys.exit(1 if "FAILED" in results else 2)


if __name__ == "__main__":
    try:
        main()
    except Unchecked as reason:
        print(reason, file=sys.stderr)
        sys.exit(2)
