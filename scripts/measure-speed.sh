#!/bin/zsh
# Measures how Stow handles one very large archive, in its real windows.
#
#   scripts/measure-speed.sh [Stow.app] <archive> [--steps open,browse,…] [--loose folder] [--out folder] [-- arguments for Stow]
#
# Steps, in the order given (default open): open, browse, sort, selection, search, extract, stop,
# extractFolder, verify, edit, pack (needs --loose, a folder to pack), rounds (ten more openings).
# `scripts/make-big-archives.py` writes suitable archives and folders.
#
# Each line says how long a step took until the window was at rest (done), the longest the window
# didn't answer meanwhile (stall), and Stow's memory at its highest and at the end, in ms and MB.
# The engine's own peak and, with the extract step, the time 7zz takes by itself follow.
# Default app: build/Build/Products/Release/Stow.app. Measure Release builds: a Debug build is much
# slower. The copy it starts (see `copy-for-measuring.sh`) leaves the installed Stow alone. Leave the
# Mac alone, unlocked and with its display on; Stow stops the run if the display is asleep.
set -euo pipefail
cd "${0:a:h}/.."

app=build/Build/Products/Release/Stow.app
archive= steps=open loose= out=
extra=()
while (( $# )); do
  case $1 in
    --steps) steps=$2; shift 2 ;;
    --loose) loose=${2:A}; shift 2 ;;
    --out) out=$2; shift 2 ;;
    --) shift; extra+=("$@"); break ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *.app|*.app/) app=$1; shift ;;
    *) archive=${1:A}; shift ;;
  esac
done
app=${app:A}
[[ -x $app/Contents/MacOS/Stow ]] || { print -u2 "No Stow.app at $app"; exit 2; }
[[ -f $archive ]] || { print -u2 "Which archive?"; exit 2; }

work=$(mktemp -d "${TMPDIR:-/tmp}/stow-speed.XXXXXX")
work=${work:A}
out=${out:-$work}
mkdir -p "$out"
copy=$work/StowSpeedRun.app
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
pid=
cleanup() {
  [[ -n $pid ]] && kill $pid 2>/dev/null || true
  [[ -d $copy ]] && $lsregister -u "$copy" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
trap "exit 1" INT TERM HUP

name=${archive:t}
case $name in
  *.tar.*) extension=tar.${name:e} ;;
  *) extension=${name:e} ;;
esac
mkdir -p "$work/Out/Extracted"
cp -c "$archive" "$work/Archive.$extension" 2>/dev/null || cp "$archive" "$work/Archive.$extension"
[[ -n $loose ]] && { cp -cR "$loose" "$work/Loose" 2>/dev/null || cp -R "$loose" "$work/Loose"; }
scripts/copy-for-measuring.sh "$app" "$copy" "$work"

# Without the Tray, Stow quits once its last window closes.
tray='<false/>'
[[ ,$steps, == *,rounds,* ]] && tray='<true/>'
log=$out/speed-${name}.log
"$copy/Contents/MacOS/Stow" -StowSpeedRun "$work" -StowSpeedRunSteps "$steps" -StowExtractFolder "$work/Out/Extracted" \
  -tray.enabled "$tray" -tray.menuBarIcon '<false/>' -onboarding.completed '<true/>' "${extra[@]}" > "$log" 2>&1 &
pid=$!
caffeinate -d -w $pid &
print "speed-run archive $name"
# The engine exits by itself once idle, so its peak is read while it runs.
engine_peak=0 shown=0
while kill -0 $pid 2>/dev/null; do
  lines=("${(@f)$(grep '^speed-run ' "$log" 2>/dev/null || true)}")
  while (( shown < ${#lines} )) && [[ -n ${lines[shown + 1]} ]]; do (( shown += 1 )); print -r -- "${lines[shown]}"; done
  for engine in $(pgrep -f "$copy/Contents/XPCServices/StowEngine.xpc" || true); do
    peak=$(footprint -p $engine -f bytes --noCategories 2>/dev/null | awk '/phys_footprint_peak:/ { print $2; exit }') || true
    [[ $peak == <-> ]] && (( peak > engine_peak )) && engine_peak=$peak
  done
  sleep 0.3
done
grep '^speed-run ' "$log" | tail -n +$((shown + 1)) || true
wait $pid || { pid=; print -u2 "Stow stopped early; see $log"; [[ $out == $work ]] && cat "$log" >&2; exit 1; }
pid=
print "speed-run engine peak=$(( engine_peak / 1048576 ))"

if [[ ,$steps, == *,extract,* ]]; then
  zmodload zsh/datetime
  alone=Vendor/7zip/7zz # the app's own runs only inside a sandbox
  started=$EPOCHREALTIME
  if [[ $extension == tar.* ]]; then
    "$alone" x -so "$work/Archive.$extension" 2>/dev/null | "$alone" x -si -ttar -y -bd -bso0 -bsp0 "-o$work/Alone"
  else
    "$alone" x -y -bd -bso0 -bsp0 "-o$work/Alone" "$work/Archive.$extension"
  fi
  printf 'speed-run 7zz-alone finished=%.0f\n' $(( (EPOCHREALTIME - started) * 1000 ))
fi
