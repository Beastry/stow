#!/usr/bin/env bash
# Packs, extracts, checks and edits with every amount of free space, on small disk images (#38), of USB
# sticks too: exFAT and FAT32 have no exclusive rename.
# The app's tests can't do this: their sandbox doesn't allow hdiutil. So this builds the app's and the
# engine's own sources into a command line tool, with the engine behind an XPC connection in the same
# process. Takes a minute or two.
#
# TAR.ZST needs the encoder, a package Xcode downloads: pass its checkout to cover that too, such as
# build/SourcePackages/checkouts/zstd.
set -euo pipefail
cd "$(dirname "$0")/.."

[[ -x Vendor/7zip/7zz ]] || { echo "7zz is missing: run scripts/fetch-7zip.sh first" >&2; exit 2; }
work=$(mktemp -d "${TMPDIR:-/tmp}/stow-full-disk.XXXXXX")
mounted=()
pids=()
cleanup() {
  for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2> /dev/null || true; done
  for disk in ${mounted[@]+"${mounted[@]}"}; do hdiutil detach -quiet -force "$disk" || true; done
  rm -rf "$work"
}
trap cleanup EXIT

if [[ -n "${1:-}" ]]; then
  mkdir "$work/zstd"
  zstd=$(cd "$1/lib" && pwd)
  (cd "$work/zstd" && xcrun clang -O2 -DZSTD_DISABLE_ASM -c "$zstd"/{common,compress,decompress}/*.c && ar -rc ../libzstd.a ./*.o)
  encoder=(-I "$zstd" -L "$work" -lzstd)
else
  echo "TAR.ZST isn't covered: no zstd checkout given"
  encoder=(-D STOW_NO_ZSTD)
fi
flags=(-j4 -swift-version 6 -Onone -suppress-warnings "${encoder[@]}"
       -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-upcoming-feature InferIsolatedConformances)
swiftc "${flags[@]}" -module-name EngineKit -emit-library -static -emit-module \
  -emit-module-path "$work/EngineKit.swiftmodule" -o "$work/libEngineKit.a" \
  Shared/*.swift Engine/EngineService.swift \
  scripts/stress-full-disk/{EngineHost,Temporary}.swift
service='NSXPCConnection(serviceName: EngineHost.serviceName)'
grep -qF "$service" App/Engine/ArchiveEngine.swift || { echo "ArchiveEngine.swift connects in another way now" >&2; exit 2; }
{ echo "import EngineKit"; sed -e '/^import StowEngineHost$/d' -e "s/$service/NSXPCConnection(listenerEndpoint: EngineHost.shared.endpoint)/" App/Engine/ArchiveEngine.swift; } > "$work/ArchiveEngine.swift"
swiftc "${flags[@]}" -default-isolation MainActor -module-name FullDiskCheck -I "$work" -L "$work" -lEngineKit \
  -o "$work/check" Shared/*.swift "$work/ArchiveEngine.swift" \
  App/Engine/{ArchiveClones,ArchiveCreation,ArchiveSaver,DropPublication,ExclusivePublication,ExFATNames,Extraction,LegacyNames,Placement,PublicationRecovery}.swift \
  App/Model/{Archive,ArchiveComment,ArchiveEnd,Checkup,DiskImage,NameEncoding,NameOrder,SearchIndex,StoredNames,Preferences,ZipCommentSave}.swift \
  scripts/stress-full-disk/{Main,Stubs,Temporary}.swift
cp Vendor/7zip/7zz "$work/7zz"

# HFS+ counts every block; APFS, which most Macs use, holds some back. With one disk for everything, the engine
# extracts right into the destination.
cases=(HFS+-working HFS+-destination HFS+-only APFS-working APFS-destination APFS-only ExFAT-destination "MS-DOS FAT32-destination")
if [[ -n "${STOW_CHECK_DISKS:-}" ]]; then IFS=, read -ra cases <<< "$STOW_CHECK_DISKS"; fi
for case in "${cases[@]}"; do
  side=${case##*-} run="$work/$case"
  mkdir -p "$run/disk" "$run/home" "$run/tmp"
  hdiutil create -quiet -size "$([[ $case == MS-DOS* ]] && echo 40m || echo 32m)" -fs "${case%-*}" -volname Stow "$run/disk.dmg"
  hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$run/disk" "$run/disk.dmg"
  mounted+=("$run/disk")
  temporary="$run/tmp"
  if [[ $side != destination ]]; then temporary="$run/disk/tmp"; mkdir "$temporary"; fi
  STOW_CHECK_TEMPORARY="$temporary" "$work/check" "$side" "$run/disk" "$run/home" 500 > "$run/log" 2>&1 &
  pids+=($!)
done
status=0
for index in "${!cases[@]}"; do
  result=passed
  wait "${pids[$index]}" || { result=FAILED; status=1; }
  echo "== ${cases[$index]} disk full: $result"
  cat "$work/${cases[$index]}/log"
done
exit $status
