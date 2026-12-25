#!/bin/zsh
# Makes the copy of Stow that `measure-memory.sh` and `measure-speed.sh` start.
#
#   scripts/copy-for-measuring.sh <Stow.app> <copy.app> <folder>
#
# Nobody else uses it: it has its own identity (app.stow.MemoryRun) and container, nothing that
# Finder or Launch Services would pick over the installed Stow, and access to <folder>.
set -euo pipefail
app=${1:A} copy=$2 folder=${3:A}
ditto "$app" "$copy"
rm -rf "$copy/Contents/PlugIns"
plist=$copy/Contents/Info.plist
plutil -replace CFBundleIdentifier -string app.stow.MemoryRun "$plist"
for key in CFBundleDocumentTypes CFBundleURLTypes NSServices UTExportedTypeDeclarations UTImportedTypeDeclarations; do
  plutil -remove $key "$plist" 2>/dev/null || true
done
entitlements=$(mktemp "${TMPDIR:-/tmp}/stow-entitlements.XXXXXX")
trap 'rm -f "$entitlements"' EXIT
codesign -d --entitlements - --xml "$app" > "$entitlements" 2>/dev/null
for key in com.apple.security.application-groups com.apple.security.temporary-exception.mach-lookup.global-name \
    com.apple.security.temporary-exception.files.absolute-path.read-write com.apple.security.get-task-allow; do
  /usr/libexec/PlistBuddy -c "Delete :$key" "$entitlements" 2>/dev/null || true
done
/usr/libexec/PlistBuddy -c "Add :com.apple.security.temporary-exception.files.absolute-path.read-write array" \
  -c "Add :com.apple.security.temporary-exception.files.absolute-path.read-write:0 string $folder/" \
  -c "Add :com.apple.security.get-task-allow bool true" "$entitlements"
codesign -f -s - --options 0 --timestamp=none --entitlements "$entitlements" "$copy" 2>/dev/null
