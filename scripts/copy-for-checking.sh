#!/bin/zsh
# Makes the copy of a finished Stow that `check-protected-folder.sh` and `check-release-build.py` start.
#
#   scripts/copy-for-checking.sh <Stow.app> <copy.app> <identifier> [library to put into it]
#
# It has a name and settings of its own, and nothing that Finder or Launch Services would pick over the
# installed Stow. It keeps Stow's sandbox and is given nothing more: a copy without the sandbox once passed a
# build that asked about every archive in Downloads. The app given isn't changed.
set -euo pipefail
app=${1:A} copy=$2 id=$3 library=${4:-}
[[ -x $app/Contents/MacOS/Stow ]] || { print -u2 "No Stow at $app"; exit 2; }
entitlements=$(mktemp "${TMPDIR:-/tmp}/stow-entitlements.XXXXXX")
trap 'rm -f "$entitlements"' EXIT

ditto "$app" "$copy"
# From a DMG that a browser downloaded, macOS would refuse to start a copy that isn't notarized.
xattr -dr com.apple.quarantine "$copy" 2>/dev/null || true
rm -rf "$copy/Contents/PlugIns" # They would be registered with macOS.
if [[ -n $library ]]; then
    cp "$library" "$copy/Contents/Frameworks/"
    codesign --force --sign - "$copy/Contents/Frameworks/${library:t}" 2>/dev/null
fi
plist=$copy/Contents/Info.plist
plutil -replace CFBundleIdentifier -string "$id" "$plist"
plutil -replace CFBundleName -string "${${copy:t}%.app}" "$plist"
for key in CFBundleDocumentTypes CFBundleURLTypes NSServices UTExportedTypeDeclarations UTImportedTypeDeclarations; do
    plutil -remove $key "$plist" 2>/dev/null || true
done
codesign -d --entitlements - --xml "$app" 2>/dev/null | plutil -convert xml1 -o "$entitlements" -
[[ $(/usr/libexec/PlistBuddy -c "Print :com.apple.security.app-sandbox" "$entitlements" 2>/dev/null) == true ]] ||
    { print -u2 "$app has no sandbox, so a copy of it would say nothing."; exit 2; }
# These belong to the developer's team, and this copy has none.
for key in com.apple.security.application-groups com.apple.application-identifier com.apple.developer.team-identifier; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$entitlements" 2>/dev/null || true
done
codesign --force --sign - --options 0 --timestamp=none --entitlements "$entitlements" "$copy" 2>/dev/null
