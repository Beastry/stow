#!/bin/zsh
# Whether Stow opens an archive in Downloads without macOS asking about it first.
#
#     scripts/check-protected-folder.sh <Stow.app>
#
# macOS asks once per app and folder, and remembers. So this opens a small ZIP with a copy of the app that has a
# name macOS has never seen, the way Finder would, and reads in macOS's log what was refused and what was asked.
# The copy keeps Stow's sandbox: without it the engine is allowed more, and the check passed a build that asked.
#
# First comes a folder nobody is asked about, where macOS only notes that the engine reached for a file it has
# no access to. A build that fails there never gets to ~/Downloads, so nothing appears on the screen. 0.1.24 does
# get there, and leaves macOS's question about “StowFolderCheck” on the screen; the answer doesn't matter.
# Needs macOS 27.3, which asks about 0.1.24. The GitHub runners' 27.0.1 didn't, so there this would say OK.
# The app given isn't changed. Needs an administrator's account, for the log. `check-release-build.py` runs this
# with everything else a finished build has to pass.
set -euo pipefail

app=${1:?usage: scripts/check-protected-folder.sh <Stow.app>}
[[ -x $app/Contents/MacOS/Stow ]] || { print -u2 "No Stow at $app"; exit 2; }
work=$(mktemp -d /private/tmp/stow-folder-check.XXXXXX)
name=stow-folder-check-$$.zip
copy=$work/StowFolderCheck.app
id=app.stow.FolderCheck.$(date +%s).$$
stop() { pkill -KILL -f "$copy/" || true } # One that waits for macOS goes when the dialog is answered.
cleanup() { stop; rm -rf "$work" "$HOME/Downloads/$name"; }
trap cleanup EXIT

"${0:a:h}/copy-for-checking.sh" "$app" "$copy" $id

print hello > "$work/hello.txt"
ditto -c -k "$work/hello.txt" "$work/$name"

stow_pid() { pgrep -f "^$copy/Contents/MacOS/Stow" | head -1; }
# What macOS and Stow have said since `since`, as one reading. zsh has a log of its own.
entries() {
    /usr/bin/log show --start "$since" --info --style compact --predicate "
        (eventMessage CONTAINS 'Sandbox:' AND eventMessage CONTAINS '$name') OR
        (process == 'tccd' AND eventMessage CONTAINS '$id') OR
        (subsystem == 'app.stow.Stow' AND category == 'launch' AND processID == $(stow_pid || print 0))" 2>/dev/null
}
try() { # try <folder>
    since=$(date '+%Y-%m-%d %H:%M:%S')
    [[ $1 == $work ]] || cp "$work/$name" "$1/"
    open -g -n -a "$copy" "$1/$name" --args -ApplePersistenceIgnoreState YES -onboarding.completed '<true/>' -tray.enabled '<false/>'
    local engine= said refused asked listed
    for _ in {1..40}; do
        engine=$(pgrep -f "$copy/Contents/.*/StowEngine.xpc/" | head -1) && break
        sleep 0.5
    done
    [[ -n $engine ]] || { print -u2 "The engine never started, so nothing was checked."; exit 2; }
    # Until Stow shows the file, or macOS refuses or asks. A busy Mac takes its time, and a fixed wait that ends
    # too early would find nothing wrong.
    for _ in {1..20}; do
        sleep 1
        said=$(entries)
        refused=$(print -r -- "$said" | grep 'Sandbox:' | grep -E '(StowEngine|7zz)\(' || true)
        asked=$(print -r -- "$said" | grep -E ' tccd\[' || true)
        [[ -z $refused && $asked != *AUTHREQ_PROMPTING* && -z $listed ]] || break
        # One more reading after the listing: the engine still reads then.
        [[ $said != *'First listing shown'* ]] || listed=yes
    done
    [[ $asked == *$id* ]] || { print -u2 "macOS's log says nothing about the copy, so nothing was checked."; exit 2; }
    stop
    if [[ -n $refused || $asked == *AUTHREQ_PROMPTING* ]]; then
        print -u2 "FAILED: the engine reached for the archive itself in $1. In Downloads, macOS asks about that and Stow waits."
        [[ -z $refused ]] || print -u2 -r -- "$refused"
        exit 1
    fi
    [[ -n $listed ]] || { print -u2 "FAILED: Stow didn't open the archive in $1 within 20 seconds."; exit 1; }
}
try "$work"
try "$HOME/Downloads"
print "OK: an archive in Downloads opens without a question."
