#!/bin/zsh
# Builds official pinned 7-Zip + Stow's bounded, decoder-only Zstd-in-7Z registration, its TAR
# fixes (binary attribute values, GNU sparse files in pax headers, how a TAR ended), hard links in HFS+ images and
# damaged headers in RAR 4 archives.
# The separate LGPL executable, license and complete corresponding source ship in the XPC.
set -euo pipefail
cd "${0:a:h}/.."

version=26.06
archive=7z2606-src.tar.xz
sha256=a4e374c8f864f51df48c2cfd0e1413ec3b2ea030deae852d6a655402ebb61ac4
url=https://github.com/ip7z/7zip/releases/download/$version/$archive
patches=(scripts/patches/7zip/*.patch)
# Recipe and patch changes invalidate both local reuse and CI caches.
recipe=$(cat scripts/fetch-7zip.sh scripts/build-7zip-source.sh $patches | shasum -a 256 | cut -d' ' -f1)
dest=Vendor/7zip
if [[ -x $dest/7zz && -f $dest/7-Zip-Stow-Source.tar.xz && "$(cat $dest/VERSION 2>/dev/null)" == "$version-$recipe" ]]; then
  echo "7-Zip $version + Stow patches already in $dest"; exit 0
fi

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
curl --fail --location --silent --show-error --output "$work/$archive" "$url"
echo "$sha256  $work/$archive" | shasum -a 256 --check --status \
  || { echo "error: checksum mismatch for $archive" >&2; exit 1; }
mkdir -p "$work/source" "$work/output"
tar -xJf "$work/$archive" -C "$work/source"
chmod -R u+w "$work/source"
# The official release uses CRLF. Normalize only the patched files before applying.
for file in C/7zVersion.h C/ZstdDec.h C/ZstdDec.c CPP/7zip/Compress/ZstdDecoder.h CPP/7zip/Compress/ZstdDecoder.cpp \
            CPP/7zip/Archive/Tar/TarIn.cpp CPP/7zip/Archive/Tar/TarIn.h CPP/7zip/Archive/Tar/TarItem.h \
            CPP/7zip/Archive/Tar/TarHandler.cpp CPP/7zip/Archive/Tar/TarUpdate.cpp CPP/7zip/Archive/HfsHandler.cpp \
            CPP/7zip/Archive/Rar/RarHandler.cpp \
            CPP/7zip/UI/Common/ArchiveExtractCallback.cpp CPP/7zip/UI/Console/List.cpp; do
  perl -pi -e 's/\r$//' "$work/source/$file"
done
for patch in $patches; do
  patch -d "$work/source" -p1 < "$patch"
done
# Keep source distribution complete and marked as modified, including the build recipe/patches.
cp scripts/fetch-7zip.sh $patches "$work/source/"
cp scripts/build-7zip-source.sh "$work/source/build-stow-7zip.sh"
cat > "$work/source/STOW-MODIFICATIONS.txt" <<EOF
Stow modification, 2026-11-07, official 7-Zip $version source SHA-256 $sha256.
Decoder-only 7Z method 04F71101 registration, known property lengths, 512 MiB window cap.
Standalone .zst decoding is unchanged. No Zstd 7Z encoder is provided.
Stow modification, 2026-12-07 (tar-pax-headers.patch), TAR reading only:
- pax records end at their stored size, so binary SCHILY.xattr values (written by libarchive,
  the macOS tar) no longer discard the path, size and times of the same header;
- GNU sparse files described in pax headers (formats 0.0, 0.1 and 1.0) extract as the real
  file, holes as zeros; an unusable description fails instead of extracting the stored form;
- sparse members extract from a tar read sequentially (standard input) as well;
- an update refuses to rewrite such a member's header (it would lose the map) and copies it
  unchanged otherwise.
TAR creation from files is unchanged.
Both patches were re-based from 26.04 to 26.06 on 2026-12-20; upstream has neither behavior.
Stow modification, 2026-12-24 (hfs-hard-links.patch), HFS+ reading only:
- a file with several names (hard links) has its contents, permissions and times under each of
  them, instead of being an empty file that extracts without an error;
- a slash in a name reads as a colon, as from APFS and as macOS itself shows it to programs,
  instead of an underscore.
Stow modification, 2026-12-31 (tar-stream-end.patch), TAR reading only:
- a TAR read from standard input reports a damaged header or a missing end after its last file, as
  one read from a file does before the first, with the same exit code; upstream says nothing;
- files that follow the end of a TAR are reported as an error, not listed or extracted;
- standard input is read to its end, so the program writing to it can finish checking what it writes.
Stow modification, 2026-12-31 (rar-damaged-header.patch), RAR 4 reading only:
- a file header that makes no sense is reported as a headers error, as one with a wrong checksum is;
  upstream ends the list of files there and says nothing.
Offline rebuild on macOS with Xcode command line tools: zsh ./build-stow-7zip.sh
This builds both slices and writes ./7zz. It requires no network or Stow repository.
The included patch documents all source edits. Archive excludes generated objects only.
fetch-7zip.sh records provenance but is the repository download/patch wrapper, not the offline recipe.
EOF
# Archive before building so no generated objects are included.
tar -cJf "$work/output/7-Zip-Stow-Source.tar.xz" -C "$work/source" .
cp "$work/source/DOC/License.txt" "$work/output/License.txt"
if ! scripts/build-7zip-source.sh "$work/source" "$work/output/7zz" > "$work/build.log" 2>&1; then
  tail -80 "$work/build.log" >&2
  exit 1
fi
archs=$(lipo -archs "$work/output/7zz")
echo "$version-$recipe" > "$work/output/VERSION"
# Do not destroy a working engine until the complete replacement has built successfully.
mkdir -p "$dest"
cp "$work/output/"* "$dest/"
echo "7-Zip $version + Stow patches → $dest/7zz ($archs)"
