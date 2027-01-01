#!/usr/bin/env bash
# Checks a packaged Stow.app (and optionally its DMG) before anything is uploaded.
#
#   scripts/verify-app-bundle.sh [--mode adhoc|signed|notarized] path/to/Stow.app [path/to/Stow.dmg]
#
# Every mode: the bundle layout (app, StowEngine.xpc + 7zz, Quick Look and Finder extensions,
# Sparkle.framework and its helpers, and no Tray helper since #440), Universal 2 binaries, App
# Sandbox on every executable we build (Sparkle's helpers run outside the sandbox by design), the
# App Group on Stow.app and StowFinderSync (#32), no get-task-allow, the Sparkle configuration
# (feed, public key, installer service, mach-lookup exceptions), and
# `codesign --verify --deep --strict`. The DMG, when given, must hold Stow.app and an
# /Applications link. Sizes stay under a limit (#515).
# signed:    also Developer ID authority, the expected Team ID (TEAM_ID env, if set), hardened
#            runtime and a secure timestamp on every piece; the DMG itself is signed.
# notarized: also stapled tickets on app and DMG, and Gatekeeper (`spctl`) accepts both.
set -euo pipefail

mode=adhoc
if [[ ${1:-} == --mode ]]; then mode=${2:?}; shift 2; fi
case $mode in adhoc|signed|notarized) ;; *) echo "error: unknown mode $mode" >&2; exit 2 ;; esac
app=${1:?usage: $0 [--mode adhoc|signed|notarized] Stow.app [Stow.dmg]}
dmg=${2:-}
TEAM_ID=${TEAM_ID:-}
cd "$(dirname "$0")/.."

problems=0
ok()   { echo "ok    $*"; }
fail() { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::error::$*"; else echo "FAIL  $*"; fi; problems=$((problems + 1)); }

[[ -d $app ]] || { fail "$app is not a directory"; exit 1; }

# Development fixtures must never return to a production package.
if [[ -e "$app/Contents/Resources/Sample" ]]; then
  fail "production bundle contains Sample fixtures"
else
  ok "production bundle omits Sample fixtures"
fi

# --- Layout + Universal 2 ---------------------------------------------------------------------
if scripts/check-universal.sh "$app" > /tmp/stow-universal.$$ 2>&1; then
  ok "every binary is arm64 + x86_64 ($(tail -1 /tmp/stow-universal.$$))"
else
  cat /tmp/stow-universal.$$; fail "Universal 2 / layout check failed"
fi
rm -f /tmp/stow-universal.$$

# Everything we sign: the app, its bundles, each 7zz and Sparkle's helpers.
sparkle="$app/Contents/Frameworks/Sparkle.framework"
sparkle_b="$sparkle/Versions/B"
code=("$app")
while IFS= read -r p; do code+=("$p"); done < <(find "$app/Contents" \( -type d \( -name '*.xpc' -o -name '*.appex' -o -name '*.framework' -o -name '*.app' \) \) -o \( -type f \( -name 7zz -o -name Autoupdate \) \) | sort)
host="$app/Contents/Frameworks/StowEngineHost.framework"
for p in "$host/Versions/A/XPCServices/StowEngine.xpc" \
         "$host/Versions/A/XPCServices/StowEngine.xpc/Contents/MacOS/7zz" \
         "$app/Contents/PlugIns/StowQuickLook.appex" \
         "$app/Contents/PlugIns/StowFinderSync.appex" \
         "$sparkle" \
         "$sparkle_b/XPCServices/Installer.xpc" \
         "$sparkle_b/XPCServices/Downloader.xpc" \
         "$sparkle_b/Autoupdate" \
         "$sparkle_b/Updater.app"; do
  [[ -e $p ]] || fail "missing ${p#"$app"/}"
done
# The source that ships with 7zz holds each of Stow's patches and every file they change.
while IFS= read -r -d '' source_archive; do
  members=$(tar -tJf "$source_archive") || fail "unreadable 7-Zip corresponding source"
  for patch in scripts/patches/7zip/*.patch; do
    for member in "./${patch##*/}" $(sed -n 's|^+++ b/\([^[:space:]]*\).*|./\1|p' "$patch"); do
      grep -Fxq "$member" <<< "$members" || fail "corresponding source omits $member"
    done
  done
done < <(find "$app/Contents" -type f -name 7-Zip-Stow-Source.tar.xz -print0)
# Stow 0.1.16-0.1.19 embedded a menu-bar Tray helper here; Stow no longer has one (#440).
[[ ! -e "$app/Contents/Helpers" ]] || fail "unexpected Contents/Helpers (the Tray helper was removed in #440)"

# One engine, for the app and Quick Look, which both have to load the framework it's in (#515).
engines=$(find "$app/Contents" -type d -name StowEngine.xpc | wc -l | tr -d ' ')
[[ $engines == 1 ]] || fail "$engines copies of StowEngine.xpc, not one"
for binary in "$app/Contents/MacOS/Stow" "$app/Contents/PlugIns/StowQuickLook.appex/Contents/MacOS/StowQuickLook"; do
  for arch in arm64 x86_64; do
    otool -arch "$arch" -L "$binary" | grep -q 'StowEngineHost.framework' || fail "${binary##*/} ($arch) doesn't load StowEngineHost.framework, so it finds no engine"
  done
done
# The engine must carry the modified executable's license; the app the corresponding source.
while IFS= read -r -d '' engine; do
  [[ -s "$engine/Contents/Resources/7-Zip-License.txt" ]] || fail "missing 7-Zip-License.txt in ${engine#"$app"/}"
done < <(find "$app/Contents" -type d -name StowEngine.xpc -print0)
source_archive="$app/Contents/Resources/7-Zip-Stow-Source.tar.xz"
if [[ -s $source_archive ]]; then
  members=$(tar -tJf "$source_archive") || fail "unreadable 7-Zip corresponding source"
  for member in ./C/ZstdDec.c ./C/ZstdDec.h ./C/7zVersion.h \
                ./CPP/7zip/Compress/ZstdDecoder.cpp ./CPP/7zip/Compress/ZstdDecoder.h \
                ./CPP/7zip/Bundles/Alone2/makefile.gcc ./C/var_mac_arm64.mak \
                ./C/var_mac_x64.mak ./DOC/License.txt ./DOC/copying.txt ./build-stow-7zip.sh \
                ./CPP/7zip/Archive/Tar/TarIn.cpp ./CPP/7zip/Archive/Tar/TarHandler.cpp \
                ./STOW-MODIFICATIONS.txt ./zstd-7z-decoder.patch ./tar-pax-headers.patch ./tar-stream-end.patch ./rar-damaged-header.patch; do
    grep -Fxq "$member" <<< "$members" || fail "corresponding source omits $member"
  done
else
  fail "missing 7-Zip-Stow-Source.tar.xz in Contents/Resources"
fi

# --- Size (#515) ----------------------------------------------------------------------------------
# In MB (10^6 bytes), about 5% above what each took when the limit was set. Raise one only for something
# worth its size, and say so in ARCHITECTURE.md › Size.
app_limit=45 dmg_limit=17
check_size() { # <label> <bytes> <limit in MB>
  local size; size=$(awk -v b="$2" 'BEGIN { printf "%.1f", b / 1e6 }')
  if (( $2 <= $3 * 1000000 )); then ok "$1 is $size MB (limit $3)"
  else fail "$1 is $size MB, over its limit of $3"; fi
}
check_size "the app" "$(find "$app" -type f -exec stat -f %z {} + | awk '{ s += $1 } END { print s + 0 }')" "$app_limit"
[[ -z $dmg || ! -f $dmg ]] || check_size "the DMG" "$(stat -f %z "$dmg")" "$dmg_limit"
# Symbol names are a fifth of 7zz; the ones it imports are all that should be left (about 130).
while IFS= read -r -d '' sz; do
  (( $(nm -arch arm64 "$sz" | wc -l) < 1000 )) || fail "${sz#"$app"/} still has its symbol names"
done < <(find "$app" -type f -name 7zz -print0)

# --- Sparkle configuration (#35) -----------------------------------------------------------------
if python3 - "$app" <<'PY'
import base64, plistlib, subprocess, sys
app = sys.argv[1]
info = plistlib.load(open(f"{app}/Contents/Info.plist", "rb"))
problems = []
feed = info.get("SUFeedURL", "")
if feed != "https://github.com/Beastry/stow/releases/latest/download/appcast.xml":
    problems.append(f"SUFeedURL is {feed!r}")
try:
    if len(base64.b64decode(info.get("SUPublicEDKey", ""), validate=True)) != 32: raise ValueError
except Exception:
    problems.append("SUPublicEDKey is not a 32-byte EdDSA public key")
for key in ("SUEnableInstallerLauncherService", "SUEnableDownloaderService"):
    if info.get(key) is not True: problems.append(f"{key} is not YES")
if not str(info.get("CFBundleVersion", "")).replace(".", "").isdigit():
    problems.append(f"CFBundleVersion {info.get('CFBundleVersion')!r} is not numeric")
xml = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", app], capture_output=True).stdout
ents = plistlib.loads(xml) if xml.strip() else {}
names = ents.get("com.apple.security.temporary-exception.mach-lookup.global-name", [])
bundle = info.get("CFBundleIdentifier", "")
for suffix in ("-spks", "-spki"):
    if bundle + suffix not in names: problems.append(f"mach-lookup exception {bundle}{suffix} missing (has {names})")
if ents.get("com.apple.security.network.client") is not True:
    problems.append("the app lacks com.apple.security.network.client; Office/HTML Quick Look needs WebKit to launch")
# Network access belongs to the UI host's system renderer, never archive parsing.
from pathlib import Path
for engine in Path(app).rglob("StowEngine.xpc"):
    for executable in (engine, engine / "Contents/MacOS/7zz"):
        xml = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(executable)], capture_output=True).stdout
        engine_ents = plistlib.loads(xml) if xml.strip() else {}
        if engine_ents.get("com.apple.security.network.client") or engine_ents.get("com.apple.security.network.server"):
            problems.append(f"{executable}: archive parsing must not have network entitlements")
        # The engine writes to folders Stow lets it into. Without the last one, macOS marks what it writes there
        # as made by a sandboxed app, and extracted apps and scripts don't open.
        allowed = {"com.apple.security.app-sandbox", "com.apple.security.inherit" if executable != engine
                   else "com.apple.security.files.user-selected.executable", "com.apple.security.get-task-allow"}
        for extra in sorted(set(engine_ents) - allowed): problems.append(f"{executable}: unexpected entitlement {extra}")
        for missing in sorted(allowed - {"com.apple.security.get-task-allow"} - set(engine_ents)):
            problems.append(f"{executable}: lacks {missing}")
for p in problems: print(p)
sys.exit(1 if problems else 0)
PY
then ok "Sparkle configuration; Quick Look host networking; archive engines with their own entitlements only"
else fail "Sparkle configuration (see above)"
fi


# --- App Group hand-off (#32) ------------------------------------------------------------------
# Stow.app and StowFinderSync share YNQ2233752.app.stow.Stow so the Finder mailbox can use the
# container (pasteboard remains the ad-hoc fallback when macOS won't open the group).
if python3 - "$app" <<'PY'
import plistlib, subprocess, sys
app = sys.argv[1]
want = "YNQ2233752.app.stow.Stow"
problems = []
for rel, label in (
    ("", "Stow.app"),
    ("Contents/PlugIns/StowFinderSync.appex", "StowFinderSync.appex"),
):
    path = app if not rel else f"{app}/{rel}"
    xml = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", path], capture_output=True).stdout
    ents = plistlib.loads(xml) if xml.strip() else {}
    groups = ents.get("com.apple.security.application-groups", [])
    if want not in groups:
        problems.append(f"{label}: missing application-group {want} (has {groups})")
    if ents.get("com.apple.security.app-sandbox") is not True:
        problems.append(f"{label}: App Sandbox entitlement missing")
for p in problems: print(p)
sys.exit(1 if problems else 0)
PY
then ok "App Group YNQ2233752.app.stow.Stow on Stow.app and StowFinderSync"
else fail "App Group hand-off entitlements (see above)"
fi

# --- Signatures --------------------------------------------------------------------------------
if codesign --verify --deep --strict --verbose=2 "$app" 2>/tmp/stow-cs.$$; then
  ok "codesign --verify --deep --strict"
else
  cat /tmp/stow-cs.$$; fail "codesign --verify --deep --strict failed"
fi
rm -f /tmp/stow-cs.$$

for p in "${code[@]}"; do
  rel=${p#"$(dirname "$app")"/}
  info=$(codesign -dvvv "$p" 2>&1 || true)
  ents=$(codesign -d --entitlements - --xml "$p" 2>/dev/null || true)
  entfile=$(mktemp); printf '%s' "$ents" > "$entfile"
  # Sparkle's Installer, Downloader, Autoupdate and Updater run outside the sandbox (sandboxing guide).
  if [[ $p != *.framework && $p != "$sparkle"/* ]]; then
    sandbox=$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$entfile" 2>/dev/null || true)
    [[ $sandbox == true ]] || fail "$rel: App Sandbox entitlement missing"
  fi
  if /usr/libexec/PlistBuddy -c 'Print :com.apple.security.get-task-allow' "$entfile" >/dev/null 2>&1; then
    fail "$rel: has get-task-allow (notarization rejects it)"
  fi
  rm -f "$entfile"
  if [[ $mode != adhoc ]]; then
    grep -q 'flags=.*runtime' <<<"$info" || fail "$rel: hardened runtime is off"
    grep -q '^Authority=Developer ID Application:' <<<"$info" || fail "$rel: not signed with a Developer ID Application certificate"
    grep -q '^Timestamp=' <<<"$info" || fail "$rel: no secure timestamp"
    if [[ -n $TEAM_ID ]]; then
      grep -q "^TeamIdentifier=$TEAM_ID\$" <<<"$info" || fail "$rel: Team ID is not $TEAM_ID ($(sed -n 's/^TeamIdentifier=//p' <<<"$info"))"
    fi
  fi
  who=$(sed -n 's/^Authority=//p' <<<"$info" | head -1); echo "      $rel: ${who:-ad-hoc}"
done

if [[ $mode == notarized ]]; then
  if xcrun stapler validate "$app" >/dev/null 2>&1; then ok "app ticket stapled"; else fail "app has no stapled ticket"; fi
  if spctl --assess --type execute -vvv "$app" 2>&1; then ok "Gatekeeper accepts the app"; else fail "spctl rejects the app"; fi
fi

# --- DMG ---------------------------------------------------------------------------------------
# hdiutil, which only speaks when it fails: `-quiet` would hide the reason too.
image() {
  local said status=0
  said=$(hdiutil "$@" 2>&1) || { status=$?; printf '%s\n' "hdiutil $1 (exit $status):" "${said:-no reason given}" | sed 's/^/      /'; }
  return $status
}

if [[ -n $dmg ]]; then
  [[ -f $dmg ]] || { fail "$dmg does not exist"; dmg=""; }
fi
if [[ -n $dmg ]]; then
  image verify "$dmg" && ok "hdiutil verify $(basename "$dmg")" || fail "hdiutil verify failed"
  mnt=$(mktemp -d)
  if image attach -nobrowse -readonly -noautoopen -mountpoint "$mnt" "$dmg"; then
    [[ -d "$mnt/Stow.app" ]] && ok "DMG holds Stow.app" || fail "DMG has no Stow.app at its top level"
    [[ -L "$mnt/Applications" && $(readlink "$mnt/Applications") == /Applications ]] \
      && ok "DMG has an /Applications link" || fail "DMG has no /Applications link"
    if [[ -d "$mnt/Stow.app" ]] && ! codesign --verify --deep --strict "$mnt/Stow.app" 2>/dev/null; then
      fail "Stow.app inside the DMG fails codesign --verify"
    fi
    image detach "$mnt" || image detach -force "$mnt" || true
  else
    fail "could not mount $dmg"
  fi
  rmdir "$mnt" 2>/dev/null || true
  if [[ $mode != adhoc ]]; then
    dinfo=$(codesign -dvvv "$dmg" 2>&1 || true)
    if codesign --verify --strict "$dmg" 2>/dev/null && grep -q '^Authority=Developer ID Application:' <<<"$dinfo"; then
      ok "DMG is Developer ID signed"
    else
      fail "DMG is not Developer ID signed"
    fi
  fi
  if [[ $mode == notarized ]]; then
    if xcrun stapler validate "$dmg" >/dev/null 2>&1; then ok "DMG ticket stapled"; else fail "DMG has no stapled ticket"; fi
    if spctl --assess --type open --context context:primary-signature -vvv "$dmg" 2>&1; then
      ok "Gatekeeper accepts the DMG"
    else
      fail "spctl rejects the DMG"
    fi
  fi
fi

echo "verify ($mode): $problems problem(s)"
(( problems == 0 ))
