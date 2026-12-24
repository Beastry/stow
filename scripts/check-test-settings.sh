#!/bin/zsh
# Fails if a test can write UserDefaults.standard. The test host shares its identifier, and so its settings,
# with an installed Stow: a run that's stopped halfway would leave a test's values in the user's app.
# Reading a value and the domains that end with the process are fine; anything else isn't, handing the store
# on included. Usage: scripts/check-test-settings.sh [folder] (default Tests).
set -euo pipefail
cd "${0:a:h}/.."
folder=${1:-Tests}
[[ -d "$folder" ]] || { echo "error: no folder $folder" >&2; exit 2; }

found=$(find "$folder" -name '*.swift' -print0 | xargs -0 perl -ne '
  my $code = $_;
  $code =~ s{^\s*//.*}{};
  $code =~ s{UserDefaults\.standard\.(object|string|data|bool|integer|double|array|dictionary|volatileDomain|setVolatileDomain)\(}{}g;
  $code =~ s{[!=]== UserDefaults\.standard\b}{}g;
  print "$ARGV:$.: $_" if $code =~ /UserDefaults\.standard\b|\b(in|store|defaults|settings): \.standard\b|\@AppStorage/;
  close ARGV if eof;
')
[[ -z "$found" ]] && { echo "Tests leave UserDefaults.standard alone."; exit 0; }
echo "$found"
echo "error: a test can write the settings of an installed Stow. Use TestSettings (Tests/TestSettings.swift) or a store of its own." >&2
exit 1
