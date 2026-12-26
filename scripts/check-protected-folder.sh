#!/bin/zsh
# Whether Stow opens an archive in Downloads without macOS asking about it first.
#
#     scripts/check-protected-folder.sh <Stow.app>
#
# macOS asks once per app and folder, and remembers. So this opens a small ZIP in ~/Downloads with a copy of
# the app that has a name macOS has never seen, the way Finder would. While macOS waits for an answer, the
# engine hangs in open() (0.1.24 did), and a dialog about "StowFolderCheck" may stay on the screen:
# "Don't Allow" is fine. Nothing else asks, and the app given isn't changed.
set -euo pipefail

app=${1:?usage: scripts/check-protected-folder.sh <Stow.app>}
[[ -d $app/Contents/XPCServices/StowEngine.xpc ]] || { print -u2 "No Stow at $app"; exit 2; }
work=$(mktemp -d /private/tmp/stow-folder-check.XXXXXX)
zip=$HOME/Downloads/stow-folder-check-$$.zip
copy=$work/StowFolderCheck.app
cleanup() {
    pkill -KILL -f "$copy/" || true # One that waits for macOS goes when the dialog is answered.
    rm -rf "$work" "$zip"
}
trap cleanup EXIT

ditto "$app" "$copy"
rm -rf "$copy/Contents/PlugIns" # They would be registered with macOS.
plist=$copy/Contents/Info.plist
plutil -replace CFBundleIdentifier -string "app.stow.FolderCheck.$(date +%s)" "$plist"
plutil -replace CFBundleName -string StowFolderCheck "$plist"
for key in CFBundleDocumentTypes CFBundleURLTypes NSServices UTExportedTypeDeclarations UTImportedTypeDeclarations; do
    plutil -remove $key "$plist" 2>/dev/null || true
done
codesign --force --sign - --options 0 "$copy" 2>/dev/null

print hello > "$work/hello.txt"
ditto -c -k "$work/hello.txt" "$zip"
open -g -n -a "$copy" "$zip" --args -ApplePersistenceIgnoreState YES -onboarding.completed YES

engine=
for _ in {1..40}; do
    engine=$(pgrep -f "$copy/Contents/XPCServices/StowEngine.xpc/" | head -1) && break
    sleep 0.5
done
[[ -n $engine ]] || { print -u2 "The engine never started, so nothing was checked."; exit 2; }
sleep 3 # Listing one small file takes far less.
sample "$engine" 1 -file "$work/engine.txt" >/dev/null 2>&1 || { print -u2 "Couldn't look into the engine."; exit 2; }
if grep -qE '\b(__open|__open_nocancel|__openat|stat64|lstat64|fclonefileat|clonefileat)  \(in' "$work/engine.txt"; then
    print -u2 "FAILED: the engine is waiting for macOS to let it open a file in Downloads."
    exit 1
fi
print "OK: an archive in Downloads opens without a question."
