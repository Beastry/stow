#!/bin/zsh
# Measures Stow's memory over one fixed session (#441): launch, the Tray, the Browser, Glance,
# Extract All, a new archive, packing, Settings and Welcome to Stow. Each window is measured while
# open and again a few seconds after it closes, and the closed figures must stay within the budget.
#
#   scripts/measure-memory.sh [Stow.app] [--budget tray,windows,settings] [--out folder] [--memgraph]
#                             [--stacks] [--steps tray,browser,glance,extract,new-archive,pack,settings,onboarding]
#
# Budgets, in MB after a close (default 45,95,140): while only Welcome and the Tray have been shown
# (the first window of all costs about 12 MB for good, whichever it is); once an
# archive window (Browser, Glance, new archive, Pack) has been open; once Settings has. What a
# window leaves behind once it has gone is mostly malloc fragmentation, runtime metadata and
# graphics memory still charged to Stow (`Owned physical footprint (unmapped)`); Settings leaves the most.
#
# Default app: build/Build/Products/Release/Stow.app. Measure Release builds; a Debug build is larger.
# The app is copied with its own bundle identifier (app.stow.MemoryRun) and without its Finder and
# Quick Look extensions, document types, URL scheme and Services, so the installed Stow's settings,
# Tray and registered extensions stay as they are. Stow drives the session itself (`MemoryRun`);
# its windows come and go on screen for about three minutes, so leave the Mac alone and unlocked.
# Stow stops the run if the display is asleep: nothing is drawn then, and the figures come out small.
# Results: <out>/summary.txt, plus `footprint` and `vmmap --summary` output for each step. With
# --memgraph, a memory graph after each close as well, for `heap`, `leaks` or Xcode to read; with
# --stacks, those graphs also record where each allocation was made, for `malloc_history`. --steps
# runs only some of the session (launch and the final measurement always run), to look into one.
# Arguments after -- go to Stow as they are.
set -euo pipefail
cd "${0:a:h}/.."

app=build/Build/Products/Release/Stow.app
budgets=(45 95 140)
out=
memgraph=0
stacks=0
steps=
extra=()
while (( $# )); do
  case $1 in
    --budget) given=(${(s:,:)2}); budgets[1,${#given}]=($given); shift 2 ;;
    --out) out=$2; shift 2 ;;
    --memgraph) memgraph=1; shift ;;
    --stacks) memgraph=1; stacks=1; shift ;;
    --steps) steps=$2; shift 2 ;;
    --) shift; extra+=("$@"); break ;;
    -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) app=$1; shift ;;
  esac
done
app=${app:A}
[[ -x $app/Contents/MacOS/Stow ]] || { print -u2 "No Stow.app at $app"; exit 2; }
for b in $budgets; do [[ $b == <-> ]] || { print -u2 "--budget takes whole megabytes: tray,windows,settings"; exit 2; }; done
mkdir -p build
out=${out:-$(mktemp -d "$PWD/build/memory-run.XXXXXX")}
mkdir -p "$out"
out=${out:A}

work=$(mktemp -d "${TMPDIR:-/tmp}/stow-memory.XXXXXX")
work=${work:A}
copy=$work/StowMemoryRun.app
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
pid=
cleanup() {
  [[ -n $pid ]] && kill $pid 2>/dev/null || true
  [[ -d $copy ]] && $lsregister -u "$copy" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
trap "exit 1" INT TERM HUP

# The session's files: the sample archive to browse, extract and pack, and a few loose files for the Tray.
sample="Resources/Sample/Harbor Rebrand Handoff"
mkdir -p "$work/Tray" "$work/Pack" "$work/Out/Extracted"
cp "Resources/Sample/Harbor Rebrand Handoff.zip" "$work/Browse.zip"
cp -R "$sample/." "$work/Pack/"
cp "$sample/Photos/Pier at Dawn.jpg" "$sample/Photos/Old Jetty.heic" "$sample/Specs/Brand Guidelines.pdf" \
   "$sample/Specs/Motion Notes.txt" "$work/Tray/"
cp -R "$sample/Screens" "$work/Tray/"

# A copy nobody else uses: its own identity and container, nothing Finder or Launch Services would
# pick over the installed Stow, and access to the session's folder.
ditto "$app" "$copy"
rm -rf "$copy/Contents/PlugIns"
plist=$copy/Contents/Info.plist
plutil -replace CFBundleIdentifier -string app.stow.MemoryRun "$plist"
for key in CFBundleDocumentTypes CFBundleURLTypes NSServices UTExportedTypeDeclarations UTImportedTypeDeclarations; do
  plutil -remove $key "$plist" 2>/dev/null || true
done
entitlements=$work/entitlements.plist
codesign -d --entitlements - --xml "$app" > "$entitlements" 2>/dev/null
for key in com.apple.security.application-groups com.apple.security.temporary-exception.mach-lookup.global-name \
    com.apple.security.temporary-exception.files.absolute-path.read-write com.apple.security.get-task-allow; do
  /usr/libexec/PlistBuddy -c "Delete :$key" "$entitlements" 2>/dev/null || true
done
/usr/libexec/PlistBuddy -c "Add :com.apple.security.temporary-exception.files.absolute-path.read-write array" \
  -c "Add :com.apple.security.temporary-exception.files.absolute-path.read-write:0 string $work/" \
  -c "Add :com.apple.security.get-task-allow bool true" "$entitlements"
codesign -f -s - --options 0 --timestamp=none --entitlements "$entitlements" "$copy" 2>/dev/null

log=$out/run.log
launch=()
(( stacks )) && launch=(env MallocStackLogging=lite)
[[ -n $steps ]] && extra+=(-StowMemoryRunSteps "$steps")
"${launch[@]}" "$copy/Contents/MacOS/Stow" -StowMemoryRun "$work" -StowExtractFolder "$work/Out/Extracted" \
  -tray.enabled '<true/>' -tray.menuBarIcon '<true/>' -onboarding.completed '<true/>' "${extra[@]}" > "$log" 2>&1 &
pid=$!
caffeinate -d -w $pid & # the display must stay on: a window that isn't drawn measures small
print "Measuring $app (pid $pid); output in $out"

mb() { printf '%.1f' $(( $1 / 1048576.0 )); }
footprint_bytes() { footprint -p $1 -f bytes --noCategories 2>/dev/null | awk '/phys_footprint:/ { print $2; exit }'; }

summary=$out/summary.txt
{
  print "Stow memory run, $(date '+%Y-%m-%d %H:%M')"
  print "App: $app ($(defaults read "$app/Contents/Info" CFBundleShortVersionString) ($(defaults read "$app/Contents/Info" CFBundleVersion)))"
  print "Budget after each close: ${budgets[1]} MB with only Welcome and the Tray shown, ${budgets[2]} MB once an archive window has been open, ${budgets[3]} MB once Settings has"
  print
  printf '%-20s %10s %10s %12s\n' step "Stow MB" "peak MB" "engine MB"
} > "$summary"

over=() handled=0 finished=0 step=0 phase=1
while true; do
  lines=("${(@f)$(grep '^memory-run ' "$log" 2>/dev/null || true)}")
  while (( handled < ${#lines[@]} )) && [[ -n ${lines[handled + 1]} ]]; do
    (( handled += 1 ))
    words=(${=lines[handled]})
    label=${words[2]}
    case $label in
      done) finished=1; break ;;
      failed) print -u2 "Stow stopped: ${lines[handled]}"; exit 1 ;;
    esac
    (( step += 1 ))
    case $label in
      browser|glance|extract|new-archive|pack-sheet|packing) (( phase < 2 )) && phase=2 ;;
      settings) phase=3 ;;
    esac
    name=$(printf '%02d-%s' $step $label)
    footprint -p $pid > "$out/$name.footprint.txt" 2>&1 || true
    vmmap --summary $pid > "$out/$name.vmmap.txt" 2>&1 || true
    if (( memgraph )) && [[ $label == *-closed || $label == final ]]; then
      leaks $pid --outputGraph="$out/$name.memgraph" > /dev/null 2>&1 || true
    fi
    bytes=$(footprint_bytes $pid)
    peak=$(footprint -p $pid -f bytes --noCategories 2>/dev/null | awk '/phys_footprint_peak:/ { print $2; exit }')
    engine=$(pgrep -f "$copy/Contents/XPCServices/StowEngine.xpc" | head -1 || true)
    engine_mb=-
    # The engine exits by itself once idle, perhaps between being found and being measured.
    engine_bytes=
    [[ -n $engine ]] && { engine_bytes=$(footprint_bytes $engine) || true; }
    [[ -n $engine_bytes ]] && engine_mb=$(mb $engine_bytes)
    printf '%-20s %10s %10s %12s\n' $label $(mb $bytes) $(mb $peak) $engine_mb | tee -a "$summary"
    if [[ $label == *-closed || $label == final ]] && (( bytes > budgets[phase] * 1048576 )); then
      over+=("$label $(mb $bytes) MB (budget ${budgets[phase]} MB)")
    fi
    print -r -- $label > "$work/ack"
  done
  (( finished )) && break
  kill -0 $pid 2>/dev/null || { print -u2 "Stow exited before the session finished; see $log"; exit 1; }
  sleep 0.2
done
wait $pid 2>/dev/null || true
pid=

{
  print
  if (( ${#over} )); then
    print "Over budget after closing:"
    printf '  %s\n' "${over[@]}"
  else
    print "Every step stayed within its budget after closing."
  fi
} | tee -a "$summary"
(( ${#over} == 0 ))
