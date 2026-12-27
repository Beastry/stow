#!/bin/zsh
# Fails if code looks for the slashes of a path by character. To Swift a slash and a mark after it are one
# character, so `path.hasPrefix(folder + "/")` says that "Docs/\u{301}x" isn't in "Docs", and a folder was
# copied into itself. `PathParts` (Shared/PathParts.swift) has every rule for paths, and goes by the bytes.
# Usage: scripts/check-path-rules.sh [folder…] (default: all of Stow's code but its tests).
set -euo pipefail
folders=("${@:a}")
cd "${0:a:h}/.."
(( $# )) || folders=(App Shared Engine EngineHost FinderSync QuickLook)
for folder in $folders; do [[ -d "$folder" ]] || { echo "error: no folder $folder" >&2; exit 2; }; done

found=$(find $folders -name '*.swift' -print0 | sort -z | xargs -0 perl -ne '
  BEGIN { our (%prefix, @lines) }
  my $code = $_;
  $code =~ s{^\s*//.*}{};
  $code =~ s{\s//\s.*}{};
  # A name for "folder/", to be compared further down.
  $prefix{$1} = 1 if $code =~ m{\b(?:let|var)\s+(\w+)\b[^=]*=.*\+\s*"/"\s*$};
  push @lines, [$., $_, $code];
  if (eof) {
    my $names = join "|", map quotemeta, sort keys %prefix;
    for (@lines) {
      my ($number, $line, $code) = @$_;
      my $isRaw = $code =~ m{\b(?:hasPrefix|starts)\((?:with:\s*)?(?:"[^"]*(?<!:/)/"|.*(?:\+\s*|appending\()"/"\)?)\s*\)} # hasPrefix(folder + "/"), hasPrefix("/")
        || $code =~ m{\b(?:split|components)\((?:separator|separatedBy):\s*"/"}                      # split(separator: "/")
        || $code =~ m{(?<!unicodeScalars)(?<!utf8)\.contains\("/"\)}                                 # contains("/")
        || $code =~ m{\b(?:firstIndex|lastIndex|range|replacingOccurrences)\(of:\s*"/"}              # firstIndex(of: "/")
        || $code =~ m{\w\[[^\]]+\]\s*[!=]=\s*"/"}                                                    # path[index] == "/"
        || ($code !~ m{unicodeScalars|utf8} && $code =~ m{\w\s*(?:\(\w+:\s*)?\{\s*\$0\s*[!=]=\s*"/"})       # split { $0 == "/" }
        || ($names && $code =~ m{\b(?:hasPrefix|starts)\((?:with:\s*)?(?:$names)\s*\)|\bdropFirst\((?:$names)\.count\)});
      print "$ARGV:$number: $line" if $isRaw;
    }
    (%prefix, @lines) = ();
    close ARGV;
  }
')
[[ -z "$found" ]] && { echo "Paths are compared by PathParts alone."; exit 0; }
echo "$found"
echo "error: a slash is looked for by character, which misses it before a name that begins with an accent. Use PathParts (Shared/PathParts.swift)." >&2
exit 1
