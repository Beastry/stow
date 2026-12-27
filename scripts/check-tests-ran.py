#!/usr/bin/env python3
"""Fails when tests go missing: every test declared in Tests/ has to be in the results.

    scripts/check-tests-ran.py <xcresult> [--since <commit>]

A run is green when a file has fallen out of the target or a suite was never started, since nothing failed.
The number to expect used to be written in ci.yml, and nobody raised it: with 1,971 tests it still said 971.
Now it's counted in the sources, so there's nothing to raise.

A test that's deleted isn't declared either. With --since, the commit this change is based on, the ones that
are gone are named in a warning. More than one in twenty gone is a failure: that's a lost file or a merge gone
wrong. When it's meant, say so with MAY_REMOVE_TESTS in ci.yml, in the same change.
"""
import argparse, collections, io, json, os, pathlib, re, subprocess, sys, tarfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
ON = {"DEBUG"}  # What `#if` asks for in a test run. Everything else is off.
TEST = re.compile(r"@Test\b|\bfunc\s+(`[^`]+`|\w+)")


def declared(sources):
    """Each test as (file, function), and those that aren't compiled as (file, condition)."""
    tests, left_out = [], []
    for file, text in sorted(sources):
        conditions, waiting = [], False
        for line in text.splitlines():
            line = line.strip()
            if line.startswith("//"): continue
            if line.startswith("#if "): conditions.append(line[4:].strip())
            elif line.startswith("#else") and conditions: conditions[-1] = "not " + conditions[-1]
            elif line.startswith("#endif") and conditions: conditions.pop()
            for found in TEST.finditer(line):
                if found[0] == "@Test": waiting = True
                elif waiting:
                    waiting = False
                    off = [condition for condition in conditions if condition not in ON]
                    left_out.append((file, off[0])) if off else tests.append((file, found[1].strip("`")))
    return tests, left_out


def here():
    return [(str(path.relative_to(ROOT)), path.read_text()) for path in (ROOT / "Tests").rglob("*.swift")]


def at(commit):
    """What Tests/ held then."""
    packed = subprocess.run(["git", "archive", commit, "Tests"], cwd=ROOT, capture_output=True)
    if packed.returncode: sys.exit(f"error: can't read the tests of {commit}: {packed.stderr.decode().strip()}")
    with tarfile.open(fileobj=io.BytesIO(packed.stdout)) as files:
        return [(member.name, files.extractfile(member).read().decode()) for member in files if member.isfile() and member.name.endswith(".swift")]


def ran(bundle):
    """The functions in the results, however each of them ended. `ci-assert-tests.sh` looks at that."""
    out = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", bundle, "--compact"],
                         check=True, capture_output=True, text=True).stdout
    functions, nodes = collections.Counter(), list(json.loads(out)["testNodes"])
    while nodes:
        node = nodes.pop()
        if node.get("nodeType") == "Test Case": functions[node["nodeIdentifier"].rsplit("/", 1)[-1].split("(")[0].strip("`")] += 1
        nodes += node.get("children", [])
    return functions


def missing(tests, functions):
    """Those of `tests` that `functions` has too few of. Two suites can have a test of the same name."""
    left, gone = collections.Counter(functions), []
    for file, name in tests:
        if left[name]: left[name] -= 1
        else: gone.append(f"{name} ({file})")
    return gone


def show(names, limit=40):
    return "\n".join(f"  {name}" for name in names[:limit]) + (f"\n  and {len(names) - limit} more" if len(names) > limit else "")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("results")
    parser.add_argument("--since", metavar="commit")
    options = parser.parse_args()
    tests, left_out = declared(here())
    functions, failed = ran(options.results), False
    print(f"{len(tests)} tests declared, {functions.total()} in the results")
    for (file, condition), count in sorted(collections.Counter(left_out).items()):
        print(f"{count} in {file} are only built with {condition}")
    if not tests: sys.exit("error: no tests found in Tests/")
    if lost := missing(tests, functions):
        print(f"error: {len(lost)} tests never ran:\n{show(lost)}", file=sys.stderr)
        failed = True
    if options.since:
        before, _ = declared(at(options.since))
        gone = missing(before, collections.Counter(name for _, name in tests))
        fewer, allowed = len(before) - len(tests), max(len(before) // 20, int(os.environ.get("MAY_REMOVE_TESTS") or 0))
        print(f"{len(before)} were declared in {options.since[:8]}")
        if gone: print(f"No longer there, or under another name:\n{show(gone)}")
        if gone and os.environ.get("GITHUB_ACTIONS"):
            print(f"::warning title={len(gone)} tests are gone or renamed::{', '.join(gone[:20])}")
        if fewer > allowed:
            print(f"error: {fewer} tests fewer than before. If that's meant, set MAY_REMOVE_TESTS in ci.yml.", file=sys.stderr)
            failed = True
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
