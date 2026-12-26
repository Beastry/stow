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
# no access to. A build that fails there never gets to ~/Downloads, so nothing appears on the screen.
# The app given isn't changed. Needs an administrator's account, for the log.
set -euo pipefail

app=${1:?usage: scripts/check-protected-folder.sh <Stow.app>}
[[ -d $app/Contents/XPCServices/StowEngine.xpc ]] || { print -u2 "No Stow at $app"; exit 2; }
work=$(mktemp -d /private/tmp/stow-folder-check.XXXXXX)
name=stow-folder-check-$$.zip
copy=$work/StowFolderCheck.app
id=app.stow.FolderCheck.$(date +%s)
stop() { pkill -KILL -f "$copy/" || true } # One that waits for macOS goes when the dialog is answered.
cleanup() { stop; rm -rf "$work" "$HOME/Downloads/$name"; }
trap cleanup EXIT

ditto "$app" "$copy"
rm -rf "$copy/Contents/PlugIns" # They would be registered with macOS.
plist=$copy/Contents/Info.plist
plutil -replace CFBundleIdentifier -string $id "$plist"
plutil -replace CFBundleName -string StowFolderCheck "$plist"
for key in CFBundleDocumentTypes CFBundleURLTypes NSServices UTExportedTypeDeclarations UTImportedTypeDeclarations; do
    plutil -remove $key "$plist" 2>/dev/null || true
done
codesign -d --entitlements - --xml "$app" 2>/dev/null | plutil -convert xml1 -o "$work/entitlements" -
# These belong to the developer's team, and this copy has none.
for key in com.apple.security.application-groups com.apple.application-identifier com.apple.developer.team-identifier; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$work/entitlements" 2>/dev/null || true
done
codesign --force --sign - --options 0 --entitlements "$work/entitlements" "$copy" 2>/dev/null
[[ $(/usr/libexec/PlistBuddy -c "Print :com.apple.security.app-sandbox" "$work/entitlements" 2>/dev/null) == true ]] ||
    { print -u2 "$app has no sandbox, so this would say nothing."; exit 2; }

print hello > "$work/hello.txt"
ditto -c -k "$work/hello.txt" "$work/$name"

entries() { /usr/bin/log show --start "$since" --info --style compact --predicate "$1" 2>/dev/null; } # zsh has a log of its own.
try() { # try <folder>
    since=$(date '+%Y-%m-%d %H:%M:%S')
    [[ $1 == $work ]] || cp "$work/$name" "$1/"
    open -g -n -a "$copy" "$1/$name" --args -ApplePersistenceIgnoreState YES -onboarding.completed '<true/>' -tray.enabled '<false/>'
    local engine=
    for _ in {1..40}; do
        engine=$(pgrep -f "$copy/Contents/XPCServices/StowEngine.xpc/" | head -1) && break
        sleep 0.5
    done
    [[ -n $engine ]] || { print -u2 "The engine never started, so nothing was checked."; exit 2; }
    sleep 3 # Listing one small file takes far less.
    local refused asked
    refused=$(entries "eventMessage CONTAINS 'Sandbox:' AND eventMessage CONTAINS '$name'" | grep -E '(StowEngine|7zz)\(' || true)
    asked=$(entries "process == 'tccd' AND eventMessage CONTAINS '$id'")
    [[ $asked == *$id* ]] || { print -u2 "macOS's log says nothing about the copy, so nothing was checked."; exit 2; }
    stop
    if [[ -n $refused || $asked == *AUTHREQ_PROMPTING* ]]; then
        print -u2 "FAILED: the engine reached for the archive itself in $1. In Downloads, macOS asks about that and Stow waits."
        [[ -z $refused ]] || print -u2 -r -- "$refused"
        exit 1
    fi
}
try "$work"
try "$HOME/Downloads"
print "OK: an archive in Downloads opens without a question."
