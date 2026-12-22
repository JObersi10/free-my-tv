#!/usr/bin/env bash
# universal.sh — one-shot setup for Amazon Fire TV devices (2022+ / Fire OS 7-8):
#   - debloat via `pm disable-user` (reversible: every change is recorded to a restore script)
#   - optionally disable the Fire TV system-update checker
#   - optionally uninstall (not just disable) a handful of streaming/social apps on request
#   - install your chosen apps (TizenTube Cobalt, PhairPlay, Stremio, Myspoti, NetGuard, FreeMyTV)
#   - optionally build & install a Home-redirect helper so pressing Home reopens FreeMyTV, or
#     install the third-party Home Redirect app instead (any launcher, Fire OS 7/8)
#
# Usage:
#   ./universal.sh                    interactive run against an already-adb-connected
#                                      device, or prompts for the TV's IP
#   TV_HOST=192.168.1.246 ./universal.sh   skip the IP prompt
#   ./universal.sh --restore          re-enable everything the most recent run disabled
#
# The debloat step above never uninstalls — every `pm disable-user` is logged to a per-run
# restore script under ~/.firetv-universal/, and re-running universal.sh is the "update checker" —
# it just re-does the installs/disables against whatever's current. The opt-in app uninstalls and
# the third-party Home Redirect app (both asked about separately, off by default) are the
# exceptions: those do run `pm uninstall`, each one only when you confirm it.

set -uo pipefail   # no -e: one failed `pm`/`adb` call should not kill the whole run

### ---------------------------------------------------------------- helpers
RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; BLU=$'\033[34m'; DIM=$'\033[2m'; BLD=$'\033[1m'; RST=$'\033[0m'
log()  { printf '%s\n' "${BLU}➜${RST}  $*"; }
ok()   { printf '%s\n' "${GRN}✔${RST}  $*"; }
warn() { printf '%s\n' "${YEL}⚠${RST}  $*" >&2; }
err()  { printf '%s\n' "${RED}✖${RST}  $*" >&2; }

# A boxen-style border around a short headline, e.g. box "Setup complete".
box() {
  local text=" $1 " pad dash
  pad=$((${#1} + 2))
  dash="$(printf '─%.0s' $(seq 1 "$pad"))"
  printf '%s╭%s╮%s\n' "$GRN" "$dash" "$RST"
  printf '%s│%s│%s\n' "$GRN" "$text" "$RST"
  printf '%s╰%s╯%s\n' "$GRN" "$dash" "$RST"
}

SPIN_FRAMES=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
# spin "message" -- cmd args...   Runs cmd in the background, animates a braille spinner next to
# "message" while it's alive (skipped when stdout isn't a terminal), then prints cmd's own
# stdout+stderr and returns its exit code — a stand-in for `ora` in a plain bash script.
spin() {
  local msg="$1"; shift
  [ "${1:-}" = "--" ] && shift
  local tmp="$WORKDIR/.spin.$$.$RANDOM.out" pid i=0 rc out
  "$@" >"$tmp" 2>&1 &
  pid=$!
  if [ -t 1 ]; then
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r  %s %s   ' "${SPIN_FRAMES[$((i % ${#SPIN_FRAMES[@]}))]}" "$msg"
      i=$((i + 1))
      sleep 0.1
    done
    printf '\r%*s\r' "$((${#msg} + 6))" ''
  fi
  wait "$pid"; rc=$?
  out="$(cat "$tmp" 2>/dev/null)"; rm -f "$tmp"
  printf '%s' "$out"
  return "$rc"
}

confirm() {   # confirm "question" [Y|N default]
  local q="$1" def="${2:-Y}" ans hint="[Y/n]"
  [ "$def" = "N" ] && hint="[y/N]"
  read -r -p "$q $hint " ans </dev/tty || ans=""
  ans="${ans:-$def}"
  [[ "$ans" =~ ^[Yy] ]]
}

require_cmd() { command -v "$1" >/dev/null 2>&1 || { err "$1 not found. $2"; exit 1; }; }

# multiselect "Title" outvar "d1,d2,..." "label1" "label2" ...
# An arrow-key checkbox list — the bash equivalent of @clack/prompts' multiselect, swapping a run
# of sequential y/n questions for one screen: ↑/↓ move, space toggles, a/n check/uncheck all,
# enter confirms. "d1,d2,..." is the starting 0/1 state per label (same defaults the old per-item
# [Y/n] prompts had). Sets outvar to a 0/1 array in the same order as the labels. Falls back to
# the given defaults untouched when stdin isn't a real terminal (e.g. piped input).
multiselect() {
  local title="$1" outvar="$2" defaults="$3"; shift 3
  local -a items=("$@") checked
  local n=${#items[@]} i cur=0 key seq cols maxlen
  IFS=',' read -r -a checked <<< "$defaults"

  if [ ! -t 0 ] || [ ! -r /dev/tty ]; then
    eval "$outvar=(\"\${checked[@]}\")"
    return
  fi

  # Truncate to the terminal's real width (minus the " X Y " prefix) so every item is guaranteed
  # exactly one terminal row: a wrapped line broke the up-by-n-lines redraw math below (each
  # redraw landed one row short, so the old list stayed on screen under the new one). A saved-
  # cursor-position redraw (\033[s/\033[u) was tried instead and has the opposite problem — once
  # the list is tall enough to scroll the terminal, the saved absolute position goes stale and
  # redraws drift downward, which is the actual duplicating seen after that attempt.
  cols="$(tput cols 2>/dev/null)"; [ -n "$cols" ] || cols=80
  maxlen=$((cols - 6))
  for ((i = 0; i < n; i++)); do
    [ "${#items[i]}" -gt "$maxlen" ] && items[i]="${items[i]:0:$((maxlen - 1))}…"
  done

  _ms_draw() {
    local j mark arrow
    for ((j = 0; j < n; j++)); do
      arrow=" "; [ "$j" -eq "$cur" ] && arrow="${BLU}❯${RST}"
      mark="${DIM}○${RST}"; [ "${checked[j]}" = 1 ] && mark="${GRN}◉${RST}"
      printf '\r\033[K %s %s %s\n' "$arrow" "$mark" "${items[j]}"
    done
    printf '\033[%dA' "$n"
  }

  printf '%s\n' "${BLD}${title}${RST}  ${DIM}(up/down move, space toggle, a all, n none, enter confirm)${RST}"
  printf '\033[?25l'
  _ms_draw
  while true; do
    IFS= read -rsn1 key </dev/tty
    case "$key" in
      $'\x1b')
        # -t needs a whole second here, not a fraction: macOS's stock /bin/bash is 3.2, whose
        # `read -t` only accepts integers and errors out (loudly, mid-redraw) on anything else.
        # Harmless for how this is used — a real arrow sequence's bytes arrive together anyway,
        # so this only ever actually waits out the full second for a bare, standalone Escape.
        seq=""; read -rsn2 -t 1 seq </dev/tty
        case "$seq" in
          '[A') cur=$(((cur - 1 + n) % n)) ;;
          '[B') cur=$(((cur + 1) % n)) ;;
        esac ;;
      '') break ;;
      ' ') [ "${checked[cur]}" = 1 ] && checked[cur]=0 || checked[cur]=1 ;;
      a|A) for ((i = 0; i < n; i++)); do checked[i]=1; done ;;
      n|N) for ((i = 0; i < n; i++)); do checked[i]=0; done ;;
    esac
    _ms_draw
  done
  printf '\033[%dB' "$n"
  printf '\033[?25h\n'
  eval "$outvar=(\"\${checked[@]}\")"
}

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_DIR="$HOME/.firetv-universal"
mkdir -p "$STATE_DIR"
TS="$(date +%Y%m%d-%H%M%S)"
WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/firetv-universal.XXXXXX")"
trap 'rm -rf "$WORKDIR"' EXIT
STATE_FILE="$STATE_DIR/restore-$TS.sh"
DEVICE=""
ARCH="arm64-v8a"

### ---------------------------------------------------------------- adb connect
require_adb() {
  require_cmd adb "Install it with: brew install android-platform-tools"
}

connect_device() {
  require_adb
  local existing
  existing="$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')"
  if [ -n "$existing" ]; then
    DEVICE="$existing"
    log "Using already-connected ADB device: $DEVICE"
    return
  fi

  local ip state last_state waited max_wait
  while true; do
    ip="${TV_HOST:-}"
    if [ -z "$ip" ]; then
      read -r -p "No ADB device connected. Enter the Fire TV's IP address: " ip </dev/tty
    fi
    TV_HOST=""   # only honor the env var / previous entry once; a retry always re-prompts
    if [ -z "$ip" ]; then
      err "No IP given."
      continue
    fi
    [[ "$ip" == *:* ]] || ip="$ip:5555"
    log "Connecting to $ip ..."
    log "First connection: the TV will show an 'Allow USB debugging?' prompt — accept it there; this waits for it instead of giving up right away."
    adb connect "$ip" >/dev/null 2>&1

    # Live debugging view: keep re-trying `adb connect` and show the device's actual adb state
    # (none/offline/unauthorized/device) each second, instead of one `sleep 1` then a flat failure.
    # Fire TV's own prompt can take several seconds to render and more for someone to walk over
    # and accept it — the old single-shot check treated all of that as "could not connect".
    waited=0; max_wait=45; last_state=""
    while [ "$waited" -lt "$max_wait" ]; do
      state="$(adb devices | awk -v ip="$ip" 'NR>1 && $1==ip {print $2; exit}')"
      if [ "$state" = "device" ]; then
        printf '\n'
        DEVICE="$ip"
        ok "Connected: $DEVICE"
        return
      fi
      if [ "$state" != "$last_state" ]; then
        printf '\n'
        case "$state" in
          unauthorized) log "Reached the TV — waiting for you to accept 'Allow USB debugging?' on screen ..." ;;
          offline)      log "Device showed up offline, retrying the connect ..." ;;
          *)            log "No response yet from $ip, retrying ..." ;;
        esac
        last_state="$state"
      fi
      printf '\r  %s waiting (%2ds/%ds, adb state: %s)   ' "${SPIN_FRAMES[$((waited % ${#SPIN_FRAMES[@]}))]}" "$waited" "$max_wait" "${state:-none}"
      sleep 1
      waited=$((waited + 1))
      adb connect "$ip" >/dev/null 2>&1
    done
    printf '\n'

    err "Could not connect to $ip after ${max_wait}s (adb state: ${state:-none})."
    err "Check: Settings > My Fire TV > Developer options > ADB debugging is ON, and accept the on-TV prompt."
    confirm "Try again (same or a different IP)?" Y || exit 1
  done
}

### ---------------------------------------------------------------- restore mode
if [ "${1:-}" = "--restore" ]; then
  connect_device
  latest="$(ls -t "$STATE_DIR"/restore-*.sh 2>/dev/null | head -1)"
  [ -n "$latest" ] || { err "No saved restore file in $STATE_DIR"; exit 1; }
  log "Restoring from $latest ..."
  bash "$latest" "$DEVICE"
  ok "Restore done."
  exit 0
fi
if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  sed -n '2,15p' "$0"
  exit 0
fi

### ---------------------------------------------------------------- device detection
detect_device() {
  local prop; prop() { adb -s "$DEVICE" shell getprop "$1" 2>/dev/null | tr -d '\r'; }
  MANUFACTURER="$(prop ro.product.manufacturer)"
  MODEL="$(prop ro.product.model)"
  BRAND="$(prop ro.product.brand)"
  FIREOS="$(prop ro.build.version.fireos)"
  ANDROID_VER="$(prop ro.build.version.release)"
  ABIS="$(prop ro.product.cpu.abilist)"

  # Pulled once here instead of per-package in disable_pkgs() below: on real hardware over Wi-Fi,
  # each `adb shell pm ...` round trip is the slow part, not the disable itself — ~60 packages at
  # 2-3 round trips each was the actual wait. One full present/disabled snapshot now, then every
  # disable_pkgs() check below is a local grep against it, and an already-disabled package (e.g. on
  # a re-run) costs nothing at all instead of 3 more round trips for a no-op.
  PKG_LIST_ALL="$(spin "Reading the device's installed-package list ..." -- adb -s "$DEVICE" shell pm list packages)"
  PKG_LIST_DISABLED="$(adb -s "$DEVICE" shell pm list packages -d 2>/dev/null | tr -d '\r')"
  PKG_LIST_ALL="$(printf '%s' "$PKG_LIST_ALL" | tr -d '\r')"
  HAS_LAUNCHER="$(printf '%s\n' "$PKG_LIST_ALL" | grep -qx 'package:com.amazon.tv.launcher' && echo yes)"

  echo
  log "Device: ${BLD}${MODEL:-unknown}${RST}  (brand: ${BRAND:-?}, manufacturer: ${MANUFACTURER:-?})"
  [ -n "$FIREOS" ] && log "Fire OS: $FIREOS  (Android $ANDROID_VER)"
  log "CPU ABIs: ${ABIS:-unknown}"

  if [[ "$MANUFACTURER" == *Amazon* ]] || [ -n "$FIREOS" ] || [ -n "$HAS_LAUNCHER" ]; then
    ok "Detected a Fire TV device."
  else
    warn "This does not look like a Fire TV (no Fire OS build property, no com.amazon.tv.launcher)."
    warn "universal.sh is written and tested for Fire TV only — package names below assume Fire OS."
    confirm "Continue anyway on this non-Fire-TV device?" N || { err "Aborted."; exit 1; }
  fi

  FIREOS_MAJOR=""
  if [ -n "$FIREOS" ]; then
    FIREOS_MAJOR="${FIREOS%%.*}"
    case "$FIREOS_MAJOR" in
      ''|*[!0-9]*) FIREOS_MAJOR="" ;;
      *) if [ "$FIREOS_MAJOR" -lt 7 ]; then
           warn "Fire OS $FIREOS detected — this script targets 2022-and-up Fire TV devices (Fire OS 7/8)."
           warn "Older Fire OS may refuse 'pm disable-user' outright (needs 'pm hide' + root instead),"
           warn "and some package names below may not exist on it."
           # Confirmed not a config/permission issue: Fire OS 6's AccessibilityManagerService silently
           # rejects enabled_accessibility_services writes no matter what's granted, even right after a
           # reboot. Independently confirmed by github.com/toolicious/home-on-fire (a well-tested,
           # purpose-built third-party tool using the same technique) listing Fire OS 6 and older as
           # "Not supported — tested ... and the redirect does not work there." The Home-redirect helper
           # below now works around it on a different mechanism entirely (a plain Service tailing the
           # system event log instead of an accessibility service, after github.com/dyascj/FireFrame's
           # own fix for the same wall), but that path is new and unverified on real Fire OS 6 hardware,
           # and is narrower than Fire OS 7/8's: no quick-app-button or keycode-based redirects there yet.
           warn "Note: the Home-redirect helper (Home button -> FreeMyTV) on Fire OS 6 uses a different,"
           warn "newer, less-tested mechanism (accessibility services never start there at all, confirmed"
           warn "independently by github.com/toolicious/home-on-fire) — just the Home button, not the"
           warn "quick-app remote buttons. Debloat and app installs below work the same either way."
           confirm "Continue anyway?" N || { err "Aborted."; exit 1; }
         fi ;;
    esac
  fi

  ARCH="arm64-v8a"
  [[ "$ABIS" == *arm64-v8a* ]] || ARCH="armeabi-v7a"
}

### ---------------------------------------------------------------- debloat engine
# Packages that are NEVER touched regardless of what's selected below. This is a safety net on
# top of Fire OS's own protected-package list (which already refuses the deepest system packages).
NEVER_TOUCH=(
  com.amazon.tv.launcher com.amazon.tv.settings com.amazon.tv.settings.v2
  com.amazon.venezia com.amazon.tigris com.amazon.tv.ime
  com.amazon.vizzini com.amazon.aria com.amazon.cardinal
  com.amazon.cast.sink com.amazon.dialservice com.amazon.ssdpservice
  com.amazon.whisperlink.core.sdk.android com.amazon.whisperplay.fling.receiver
  com.amazon.tv.oobe com.amazon.firebat com.amazon.tv.support com.amazon.logan
)
is_protected() {
  local pkg="$1" p
  for p in "${NEVER_TOUCH[@]}"; do [ "$p" = "$pkg" ] && return 0; done
  return 1
}

# pkg_present pkg1 [pkg2 ...] — true if any of these is actually on this device (against the
# PKG_LIST_ALL snapshot detect_device took once, no adb round trip here).
pkg_present() {
  local p
  for p in "$@"; do
    printf '%s\n' "$PKG_LIST_ALL" | grep -qx "package:$p" && return 0
  done
  return 1
}

# pkg_disabled pkg — true if that one package is currently disabled.
pkg_disabled() { printf '%s\n' "$PKG_LIST_DISABLED" | grep -qx "package:$1"; }

# category_done "pkg1 pkg2 ..." — true (nothing left to do) when every package in this
# space-separated list that's actually on the device is already disabled, including the trivial
# case where none of them are on the device at all. False as soon as it finds one present package
# that isn't disabled yet — the only case actually worth asking the user about.
category_done() {
  local pkg
  for pkg in $1; do
    pkg_present "$pkg" && ! pkg_disabled "$pkg" && return 1
  done
  return 0
}

echo '#!/usr/bin/env bash' > "$STATE_FILE"
echo "# Re-enables what this universal.sh run (at $TS) disabled. Usage: bash '$STATE_FILE' <adb-serial>" >> "$STATE_FILE"
chmod +x "$STATE_FILE"
DISABLED_COUNT=0

disable_pkgs() {   # disable_pkgs "label for log output" pkg1 pkg2 ...
  local label="$1"; shift
  local pkg present was_disabled out
  for pkg in "$@"; do
    if is_protected "$pkg"; then
      warn "skip (protected by universal.sh): $pkg"
      continue
    fi
    present="$(adb -s "$DEVICE" shell pm list packages "$pkg" 2>/dev/null | tr -d '\r')"
    [ -n "$present" ] || continue   # not on this device/model — skip quietly
    was_disabled="$(adb -s "$DEVICE" shell pm list packages -d "$pkg" 2>/dev/null | tr -d '\r')"
    out="$(adb -s "$DEVICE" shell pm disable-user --user 0 "$pkg" 2>&1 | tr -d '\r')"
    if [[ "$out" == *"disabled"* ]]; then
      echo "   disabled  $pkg   # $label"
      DISABLED_COUNT=$((DISABLED_COUNT + 1))
      if [ -z "$was_disabled" ]; then
        echo "adb -s \"\$1\" shell pm enable \"$pkg\" >/dev/null 2>&1 && echo re-enabled $pkg" >> "$STATE_FILE"
      fi
    else
      warn "could not disable $pkg (protected by Fire OS, or needs root): $out"
    fi
  done
}

### ---------------------------------------------------------------- package data
PKGS_TELEMETRY="com.amazon.client.metrics.api com.amazon.metrics.api com.amazon.tv.fw.metrics com.amazon.wirelessmetrics.service com.amazon.perfcollection com.amazon.dp.logger com.amazon.ceviche com.amazon.tv.developer.dataservice com.amazon.wifilocker com.amazon.device.telemetry.emitter"

PKGS_ADS="com.amazon.kso.blackbird com.amazon.sneakpeek com.amazon.hybridadidservice com.amazon.hedwig com.amazon.tv.easyupgrade com.amazon.device.sale.service com.amazon.shoptv.client com.amazon.shoptv.firetv.client com.amazon.minitv.android.app com.amazon.imdb.tv.android.app com.amazon.csm.htmlruntime"

# com.amazon.recess/naatyam/neodelegate: undocumented purpose even upstream, but cross-checked against
# github.com/Gathin23/cleanyourtv (a second real Fire OS 6 device, disabled 10+ days, nothing broke).
# com.android.printspooler: no printing on a TV, same source.
PKGS_BLOAT="com.amazon.tahoe com.amazon.bueller.music com.amazon.bueller.photos com.amazon.cloud9 com.amazon.tv.website_launcher com.imdb.livingroom.firetv com.amazon.tmm.tutorial com.amazon.storm.lightning.tutorial com.amazon.whad com.amazon.whasettings com.amazon.wha.mediabrowserservice com.amazon.whisperjoin.middleware.np com.amazon.whisperjoin.wss.wifiprovisioner com.amazon.tv.ffsprovisioneeclient com.amazon.ods.kindleconnect com.amazon.gamehub com.amazon.livedeviceservice com.amazon.franktvinput com.amazon.tv.livetv com.amazon.recess com.amazon.naatyam com.amazon.neodelegate com.android.printspooler"

PKGS_NOISE="com.amazon.privacypassservice com.amazon.providers.contentsupport com.amazon.systemnotices com.amazon.tv.releasenotes com.amazon.uxnotification"

PKGS_ALEXA_EXTRAS="com.amazon.tv.alexaalerts com.amazon.tv.alexanotifications com.amazon.alexa.externalmediaplayer.fireos com.amazon.alexamediaplayer.runtime.ftv com.amazon.aiondec"

# Everything above is the fallback when this can't reach github.com/Gathin23/cleanyourtv (a far larger,
# actively-maintained per-device debloat database — 300+ TV/box models — than anything hand-rolled here
# could keep up with). Called once from MAIN after detect_device sets $MODEL: finds that exact model's
# examples/*/debloat.txt via GitHub code search, and merges its package list into the categories above by
# matching each section's own comment header (so the y/n-per-category UX stays the same either way). A
# "Streaming apps not used" section is a personal pick, not a safe default, and is never pulled in.
fetch_cleanyourtv_debloat() {
  local model="$1" path url content section="" line pkg
  [ -n "$model" ] || return 1
  command -v gh >/dev/null 2>&1 || return 1
  path="$(gh api "search/code?q=${model}+repo:Gathin23/cleanyourtv" --jq \
    '.items[] | select(.path | test("^examples/.*/debloat\\.txt$")) | .path' 2>/dev/null | head -1)"
  if [ -z "$path" ]; then
    log "No cleanyourtv list found for $model — using the built-in debloat list."
    return 1
  fi
  url="https://raw.githubusercontent.com/Gathin23/cleanyourtv/main/$path"
  content="$(curl -sL "$url" 2>/dev/null)"
  if [ -z "$content" ]; then
    warn "Found $path on cleanyourtv but couldn't fetch it — using the built-in debloat list."
    return 1
  fi

  local telemetry="" ads="" bloat="" noise="" alexa=""
  while IFS= read -r line; do
    if [ -z "${line// /}" ]; then continue; fi
    case "$line" in
      \#*)
        if echo "$line" | grep -qi "telemetry\|metrics, logs"; then section=telemetry
        elif echo "$line" | grep -qi "^# ads,\|sponsored"; then section=ads
        elif echo "$line" | grep -qi "preloaded"; then section=bloat
        elif echo "$line" | grep -qi "alexa extras"; then section=alexa
        elif echo "$line" | grep -qi "system notices\|notices, releas"; then section=noise
        elif echo "$line" | grep -qi "streaming apps"; then section=skip
        fi
        continue
        ;;
    esac
    pkg="${line%%[[:space:]]*}"
    pkg="${pkg%%#*}"
    [ -z "$pkg" ] && continue
    case "$section" in
      telemetry) telemetry="$telemetry $pkg" ;;
      ads) ads="$ads $pkg" ;;
      bloat) bloat="$bloat $pkg" ;;
      alexa) alexa="$alexa $pkg" ;;
      noise) noise="$noise $pkg" ;;
    esac
  done <<<"$content"

  [ -n "$telemetry" ] && PKGS_TELEMETRY="$PKGS_TELEMETRY $telemetry"
  [ -n "$ads" ] && PKGS_ADS="$PKGS_ADS $ads"
  [ -n "$bloat" ] && PKGS_BLOAT="$PKGS_BLOAT $bloat"
  [ -n "$alexa" ] && PKGS_ALEXA_EXTRAS="$PKGS_ALEXA_EXTRAS $alexa"
  [ -n "$noise" ] && PKGS_NOISE="$PKGS_NOISE $noise"
  ok "Merged $model's package list from cleanyourtv ($path) into the categories above."
  return 0
}

# Fire TV's own OTA/system-update checker. Asked about in the app-installer section, next to NetGuard.
OTA_PACKAGES="com.amazon.device.software.ota"

# One-off extra packages to always disable on every run. Empty by default — add anything you find
# later (e.g. after a Fire OS update re-introduces something) and every future run clears it again.
EXTRA_DISABLE=""

### ---------------------------------------------------------------- github release helper
GH_API="https://api.github.com"

gh_pick_asset() {   # gh_pick_asset <owner/repo> <name-regex> [allow_prerelease: 0|1]
  local repo="$1" pattern="$2" allow_pre="${3:-0}"
  curl -fsSL "$GH_API/repos/$repo/releases?per_page=10" 2>/dev/null | python3 -I -c '
import json, re, sys
pattern, allow_pre = sys.argv[1], sys.argv[2] == "1"
try:
    releases = json.load(sys.stdin)
except Exception:
    sys.exit(0)
def find(allow_prerelease):
    for rel in releases:
        if rel.get("prerelease") and not allow_prerelease:
            continue
        for a in rel.get("assets", []):
            if re.search(pattern, a["name"]):
                return a["browser_download_url"]
    return None
url = find(allow_pre) or (find(True) if not allow_pre else None)
if url:
    print(url)
' "$pattern" "$allow_pre"
}

install_apk_from_url() {   # install_apk_from_url "label" "<url>"
  local label="$1" url="$2" file
  [ -n "$url" ] || { err "No download URL for $label."; return 1; }
  file="$WORKDIR/$(basename "${url%%\?*}")"
  log "Downloading $label ..."
  if ! curl -fL --progress-bar -o "$file" "$url"; then
    err "Download failed for $label ($url)"
    return 1
  fi
  install_local_apk "$label" "$file"
}

# queue_download "label" "<url>"  — starts the download right now, in the background, and returns
# immediately so the app-installer menu can move on to the next pick (resolving a GitHub release
# URL, asking a follow-up question, building FreeMyTV) while this one keeps downloading. Nothing
# here talks to the TV yet — adb install has to happen one at a time, so that part waits for
# process_queue below.
APK_Q_LABELS=(); APK_Q_URLS=(); APK_Q_FILES=(); APK_Q_PIDS=()
queue_download() {
  local label="$1" url="$2" file
  if [ -z "$url" ]; then
    err "No download URL for $label."
    return
  fi
  file="$WORKDIR/$(basename "${url%%\?*}")"
  curl -fsSL -o "$file" "$url" &
  APK_Q_LABELS+=("$label"); APK_Q_URLS+=("$url"); APK_Q_FILES+=("$file"); APK_Q_PIDS+=("$!")
  log "Queued $label for download (running in the background) ..."
}

# process_queue — waits out whatever queue_download jobs are still running (showing all of them at
# once instead of one at a time), then installs each in turn. Call this once, after the last
# queue_download, when there's nothing left to ask the menu before installing.
process_queue() {
  local n=${#APK_Q_LABELS[@]} i alive status frame=0
  [ "$n" -eq 0 ] && return
  if [ -t 1 ]; then
    while true; do
      alive=0; status=""
      for ((i = 0; i < n; i++)); do
        kill -0 "${APK_Q_PIDS[i]}" 2>/dev/null && { alive=1; status+="${APK_Q_LABELS[i]} … "; }
      done
      [ "$alive" = 0 ] && break
      printf '\r  %s downloading: %s  ' "${SPIN_FRAMES[$((frame % ${#SPIN_FRAMES[@]}))]}" "$status"
      frame=$((frame + 1))
      sleep 0.15
    done
    printf '\r\033[K'
  fi
  for ((i = 0; i < n; i++)); do
    wait "${APK_Q_PIDS[i]}" 2>/dev/null
    if [ -s "${APK_Q_FILES[i]}" ]; then
      install_local_apk "${APK_Q_LABELS[i]}" "${APK_Q_FILES[i]}"
    else
      err "Download failed for ${APK_Q_LABELS[i]} (${APK_Q_URLS[i]:-no URL})"
    fi
  done
  APK_Q_LABELS=(); APK_Q_URLS=(); APK_Q_FILES=(); APK_Q_PIDS=()
}

install_local_apk() {   # install_local_apk "label" "/path/to/file.apk"
  local label="$1" file="$2" out
  [ -f "$file" ] || { err "$label: file not found: $file"; return 1; }
  out="$(spin "Installing $label on the TV ..." -- adb -s "$DEVICE" install -r -g "$file")"
  LAST_INSTALL_FAIL_REASON=""
  if printf '%s' "$out" | grep -qi success; then
    ok "$label installed."
    return 0
  fi
  # Classify the failure so callers (e.g. the uninstall-and-retry below) don't waste a retry on a
  # reason retrying can't fix — only a signing-key clash is actually worth a clean reinstall.
  case "$out" in
    *INSTALL_FAILED_OLDER_SDK*)
      LAST_INSTALL_FAIL_REASON="older_sdk"
      err "$label needs a newer Android version than this TV has (Android ${ANDROID_VER:-?}). Not a"
      err "signing issue — retrying the same file won't help; there's no older-SDK build to fall back to."
      ;;
    *INSTALL_FAILED_NO_MATCHING_ABIS*)
      LAST_INSTALL_FAIL_REASON="abi"
      err "$label has no native code for this TV's CPU (${ABIS:-unknown}). Wrong architecture, not a"
      err "signing issue — retrying the same file won't help."
      ;;
    *INSTALL_FAILED_UPDATE_INCOMPATIBLE*|*INSTALL_FAILED_VERSION_DOWNGRADE*|*signatures*do*not*match*)
      LAST_INSTALL_FAIL_REASON="signature"
      warn "$label: a different signing key than what's already on the TV (e.g. switching sources)."
      ;;
    *)
      LAST_INSTALL_FAIL_REASON="other"
      warn "$label install may have failed:"
      ;;
  esac
  printf '%s\n' "$out" >&2
  return 1
}

### ---------------------------------------------------------------- Home-redirect helper
# Fire OS hardcodes the physical Home button to Amazon's launcher — no app can become the real
# default home. The actual trick (same one fire-tv-cleanup's launcher uses): a tiny accessibility
# service watches for Amazon's home screen coming to the foreground and instantly reopens a chosen
# app instead. This builds that helper locally from the vendored project in extras/home-redirect
# (patched to redirect into FreeMyTV) and installs + enables it over adb — no manual taps needed.
ensure_build_tools() {
  local d jh="" sdk=""
  for d in "${JAVA_HOME:-}" "/Applications/Android Studio.app/Contents/jbr/Contents/Home" \
           "$(/usr/libexec/java_home 2>/dev/null)" \
           /opt/homebrew/opt/openjdk@17 /opt/homebrew/opt/openjdk /usr/local/opt/openjdk@17; do
    [ -n "$d" ] && [ -x "$d/bin/javac" ] && { jh="$d"; break; }
  done
  if [ -z "$jh" ]; then
    err "No JDK found (checked Android Studio's bundled JBR, \$JAVA_HOME, java_home, Homebrew)."
    return 1
  fi
  export JAVA_HOME="$jh"
  export PATH="$JAVA_HOME/bin:$PATH"

  for d in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" \
           "$HOME/Library/Android/sdk" "$HOME/Android/Sdk" \
           /opt/homebrew/share/android-commandlinetools /usr/local/share/android-commandlinetools; do
    [ -n "$d" ] && [ -d "$d/build-tools" ] && { sdk="$d"; break; }
  done
  if [ -z "$sdk" ]; then
    err "No Android SDK found (checked \$ANDROID_HOME/\$ANDROID_SDK_ROOT and common install locations)."
    return 1
  fi
  export ANDROID_HOME="$sdk"
  export ANDROID_SDK_ROOT="$sdk"
  log "Using JDK: $JAVA_HOME"
  log "Using Android SDK: $ANDROID_HOME"
}

### ---------------------------------------------------------------- FreeMyTV (built from local source)
# Kept as a local, customized source tree (freemytv-src/) next to this script instead of fetching the generic
# GitHub release: that's the only way to carry our own config.properties (location, theme, temperature, the
# crypto ticker off, the extra shelf apps, the Unsplash background) and the shelf/HomeApps.java edits forward.
build_and_install_freemytv() {
  local src_dir="$SCRIPT_DIR/freemytv-src" apk url
  if [ ! -d "$src_dir" ]; then
    err "freemytv-src/ not found next to universal.sh — skipping FreeMyTV."
    return 1
  fi
  apk="$src_dir/FreeMyTV.apk"
  # The fork's dev-release CI rebuilds on every push, so it's always at least as fresh as anything
  # built locally — try it first, every time, rather than assuming a local JDK/SDK is set up (it
  # usually isn't, and where to look for one shouldn't be guessed either — don't hardcode a path
  # to a specific external drive/dock here again).
  log "Trying the fork's dev release (github.com/JObersi10/free-my-tv) first ..."
  url="$(gh_pick_asset JObersi10/free-my-tv "\\.apk$" 1)"
  if [ -n "$url" ]; then
    install_apk_from_url "FreeMyTV (fork dev release)" "$url"
    return $?
  fi
  warn "Fork's dev release wasn't reachable — trying a local build instead."
  if ensure_build_tools; then
    [ -f "$src_dir/config.properties" ] || cp "$src_dir/config.example.properties" "$src_dir/config.properties"
    log "Building FreeMyTV from the local source (first build can take a minute) ..."
    if ! (cd "$src_dir" && ./build.sh); then
      err "FreeMyTV build failed — see its output above."
      return 1
    fi
  elif [ -f "$apk" ]; then
    warn "No local JDK/SDK either — installing the FreeMyTV.apk already sitting in freemytv-src/"
    warn "instead. That's whatever was last built there; it may predate recent fixes."
  else
    warn "No dev release reachable, no local JDK/SDK, and no FreeMyTV.apk already built locally —"
    warn "falling back to the generic upstream release (github.com/simbasjungles/free-my-tv). That build"
    warn "won't have our customizations (Curaçao location, dark theme, Celsius, crypto ticker off, the"
    warn "extra shelf apps, Unsplash)."
    url="$(gh_pick_asset simbasjungles/free-my-tv "\\.apk$" 0)"
    install_apk_from_url "FreeMyTV (generic release)" "$url"
    return $?
  fi
  [ -f "$apk" ] || { err "Build did not produce $apk"; return 1; }
  if ! install_local_apk "FreeMyTV" "$apk"; then
    if [ "$LAST_INSTALL_FAIL_REASON" != "signature" ]; then
      return 1   # older_sdk/abi/other: the same file will fail the same way, no point retrying
    fi
    # A different signing key than what's on the TV now (e.g. switching from the old generic release) — the
    # only fix is a clean reinstall; FreeMyTV's own "Original" mode state resets, same as its own docs warn.
    warn "Install failed (signing-key mismatch with what's on the TV) — uninstalling and retrying once ..."
    adb -s "$DEVICE" uninstall io.freemytv >/dev/null 2>&1
    install_local_apk "FreeMyTV" "$apk" || return 1
  fi
  return 0
}

build_and_install_home_redirect() {   # build_and_install_home_redirect [replace_home=1]
  local replace_home="${1:-1}"
  local launcher_dir="$SCRIPT_DIR/extras/home-redirect" apk url
  if [ -n "$FIREOS_MAJOR" ] && [ "$FIREOS_MAJOR" -lt 7 ]; then
    warn "Fire OS 6: using the newer, less-tested fallback (HomeWatcherService) — its own"
    warn "accessibility service never starts there at all (confirmed via github.com/toolicious/"
    warn "home-on-fire's own compatibility testing). Just the Home button, not the quick-app"
    warn "remote buttons or the keycode watcher below."
  fi
  if [ ! -d "$launcher_dir" ]; then
    err "extras/home-redirect not found next to universal.sh — skipping."
    return 1
  fi
  apk="$launcher_dir/app/build/outputs/apk/debug/app-debug.apk"
  # Same fork+CI pattern as FreeMyTV: this helper is built on every push to
  # github.com/JObersi10/free-my-tv (extras/home-redirect/) and published as HomeRedirect.apk on
  # that same rolling "dev" release — try it first, every time, rather than assuming a local
  # JDK/SDK is set up.
  log "Trying the fork's dev release (github.com/JObersi10/free-my-tv) first ..."
  url="$(gh_pick_asset JObersi10/free-my-tv "^HomeRedirect\\.apk$" 1)"
  if [ -n "$url" ]; then
    install_apk_from_url "Home-redirect helper (fork dev release)" "$url" || return 1
    apk=""   # already installed above; skip the shared install_local_apk call below
  else
    warn "Fork's dev release wasn't reachable — trying a local build instead."
    if ensure_build_tools; then
      log "Building the Home-redirect helper (first build downloads Gradle + deps, can take a few minutes) ..."
      echo "sdk.dir=$ANDROID_HOME" > "$launcher_dir/local.properties"
      if ! (cd "$launcher_dir" && ./gradlew assembleDebug -q --console=plain); then
        err "Build failed — see Gradle's output above."
        return 1
      fi
    elif [ -f "$apk" ]; then
      warn "No local JDK/SDK either — installing the app-debug.apk already sitting in"
      warn "extras/home-redirect/ instead. That's whatever was last built there; it may predate recent fixes."
    else
      err "No dev release reachable, no local JDK/SDK, and no app-debug.apk already built locally —"
      err "skipping the Home-redirect helper."
      return 1
    fi
  fi
  if [ -n "$apk" ]; then
    [ -f "$apk" ] || { err "Build did not produce $apk"; return 1; }
    install_local_apk "Home-redirect helper" "$apk" || return 1
  fi
  adb -s "$DEVICE" shell pm grant com.gathin.tvhome android.permission.WRITE_SECURE_SETTINGS >/dev/null 2>&1
  # READ_LOGS: lets the button-redirect's keycode watcher see "Remote button pressed" lines, for buttons
  # whose app isn't installed/enabled (window-watch alone can't catch that case at all).
  adb -s "$DEVICE" shell pm grant com.gathin.tvhome android.permission.READ_LOGS >/dev/null 2>&1
  adb -s "$DEVICE" shell settings put secure enabled_accessibility_services com.gathin.tvhome/com.gathin.tvhome.HomeRedirectService
  adb -s "$DEVICE" shell settings put secure accessibility_enabled 1
  echo "adb -s \"\$1\" shell pm uninstall com.gathin.tvhome >/dev/null 2>&1 && echo removed home-redirect helper" >> "$STATE_FILE"
  adb -s "$DEVICE" shell "run-as com.gathin.tvhome mkdir -p files" >/dev/null 2>&1
  if [ "$replace_home" = 1 ]; then
    adb -s "$DEVICE" shell "run-as com.gathin.tvhome sh -c 'rm -f files/home_redirect_off'" >/dev/null 2>&1
    ok "Home-redirect helper installed and enabled."
    log "Escape hatch: FreeMyTV's Shortcuts row has a 'Fire TV Home' button that pauses the redirect for 45s."
    log "Testing it — sending a Home keypress in 3s (gives the accessibility service a moment to finish registering) ..."
    sleep 3
    adb -s "$DEVICE" shell input keyevent KEYCODE_HOME
  else
    adb -s "$DEVICE" shell "run-as com.gathin.tvhome sh -c 'touch files/home_redirect_off'" >/dev/null 2>&1
    ok "Home-redirect helper installed and enabled (Home button left alone — only used for remapping app buttons below)."
  fi
}

# install_home_redirect_thirdparty — github.com/Home-Redirect/firetv-home-redirect: a separately
# maintained, more full-featured alternative to the custom helper above. Launcher-agnostic (you
# pick which installed launcher Home opens — FreeMyTV included, since it registers its own home
# activity), self-updating, and handles things the custom helper doesn't: VPN-aware instant Home,
# a "hold Back 10s" escape hatch if the remote gets stuck, and its own Live TV + preset app-button
# remapping built in (no logcat-keycode hack needed). Per its README's compatibility table, Fire OS
# 7 is well-tested (Stick 4K Max 1st gen, Stick 3rd gen, Stick Lite, Cube 3rd gen, Fire TV 4-Series
# — all user-reported Fire OS 7), Fire OS 8 by the developer's own device; it doesn't claim Fire OS
# 6 or older. Never offered alongside the custom helper above (see the confirm() in MAIN below):
# both grab Home through the same accessibility-service mechanism, so running both is a fight over
# "enabled_accessibility_services", not a combination.
install_home_redirect_thirdparty() {
  local url
  log "Installing Home Redirect (github.com/Home-Redirect/firetv-home-redirect) ..."
  url="$(gh_pick_asset Home-Redirect/firetv-home-redirect "^home-redirect\\.apk$" 0)"
  install_apk_from_url "Home Redirect (third-party)" "$url" || return 1
  log "Running its own setup command (grants the permissions its README lists: WRITE_SECURE_SETTINGS,"
  log "READ_LOGS, SYSTEM_ALERT_WINDOW, the deviceidle whitelist, REQUEST_INSTALL_PACKAGES) ..."
  adb -s "$DEVICE" shell "content read --uri content://app.homeredirect.tv/setup | sh" >/dev/null 2>&1
  echo "adb -s \"\$1\" shell \"content read --uri content://app.homeredirect.tv/undo | sh\" >/dev/null 2>&1; adb -s \"\$1\" shell pm uninstall app.homeredirect.tv >/dev/null 2>&1 && echo removed Home Redirect (third-party)" >> "$STATE_FILE"
  ok "Home Redirect installed and set up. Open it on the TV once — it'll ask which launcher Home should open (pick FreeMyTV, or whatever you're using) and offers Live TV/preset-button remapping from its own settings screen."
  return 0
}

# configure_button_redirects — lets the remote's dedicated quick-launch app buttons (Netflix,
# Prime Video, Disney+, Peacock, ...) open something else instead, or just bounce back to the
# Home-redirect launcher. Needs HomeRedirectService already installed+enabled (same service,
# extended): Fire OS never hands these buttons to accessibility's onKeyEvent either (confirmed
# live, same as the Home key above), so there's no way to block the press itself — instead this
# watches for the real app's window appearing and jumps away before the user settles on it. That
# means it fires the same way whether the app was opened by its remote button or its home-screen
# icon, since Fire OS gives no event data to tell those apart.
#
# Both which apps are installed AND which physical button opens which app differ per device/
# remote model, so nothing here is hardcoded: it detects each button live (press it, we read the
# foreground app) and offers only apps actually installed on THIS TV as redirect targets.
configure_button_redirects() {
  echo
  confirm "Remap the remote's dedicated app-launch buttons (Netflix/Prime Video/Disney+/Peacock/Live TV/etc. — whichever ones your remote actually has, not every remote has all of them) to open something else, or turn them off?" N || return 0
  log "When a remapped button's app is actually installed, a brief on-screen notice (e.g. \"Netflix ->"
  log "Disney+\") shows for about 2s before the redirect — press Enter/center on the remote to skip it"
  log "right away. Buttons whose app isn't installed redirect silently (there's no app window to name)."

  if [ "$INSTALLED_HOME_REDIRECT" != 1 ]; then
    log "This needs the same small Home-redirect helper app (just the Home button itself stays alone,"
    log "since you said no to replacing it — only the app-button remapping below uses it)."
    build_and_install_home_redirect 0 || { err "Couldn't install it — skipping button remapping."; return 1; }
  fi

  # Live TV's button works through the same generic "press it, see what opens" detection loop
  # below as any other quick-launch button — but com.amazon.tv.livetv is one of the "bloat"
  # category's packages above, so a device that was already debloated has it disabled, and a
  # disabled app opens nothing to detect. Catch that specific case and offer to undo it, since the
  # fix is just one adb call, rather than make the person retrace which earlier menu did it.
  if pkg_present com.amazon.tv.livetv && pkg_disabled com.amazon.tv.livetv; then
    warn "Your remote may have a dedicated Live TV button — it's currently disabled (from the debloat"
    warn "menu above), so pressing it won't open anything to detect. Skip this if your remote has no"
    warn "Live TV button, or you don't want it back."
    if confirm "Re-enable Live TV (com.amazon.tv.livetv) so its button can be detected and remapped below?" Y; then
      adb -s "$DEVICE" shell pm enable com.amazon.tv.livetv >/dev/null 2>&1
    fi
  fi

  log "Fetching the apps actually installed on this TV ..."
  local -a app_pkgs=()
  local pkg_line
  # mapfile/readarray isn't in macOS's stock bash 3.2 — a plain read loop works on both.
  while IFS= read -r pkg_line; do
    [ -n "$pkg_line" ] && app_pkgs+=("$pkg_line")
  done < <(adb -s "$DEVICE" shell "cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.LEANBACK_LAUNCHER" 2>/dev/null \
    | tr -d '\r' | grep -E '^ *[A-Za-z0-9_.]+/[A-Za-z0-9_.]+$' | sed 's/^ *//' | cut -d/ -f1 | sort -u)
  if [ "${#app_pkgs[@]}" -eq 0 ]; then
    err "Couldn't read this TV's installed-app list — skipping button remapping."
    return 1
  fi
  ok "Found ${#app_pkgs[@]} openable app(s) on this TV."

  warn "Heads up: if the button's app is actually installed, remapping it means that app stops opening"
  warn "entirely — not just from this button. Fire OS can't tell 'pressed the button' from 'tapped the"
  warn "app's own icon', so this redirect fires either way. Only remap an app you're OK losing access to"
  warn "(or that isn't installed in the first place)."

  log "Button layout differs by remote, so press each one you want to remap (one at a time) — I'll"
  log "detect what it currently opens. If its app is installed, I detect it by what opens; if the app"
  log "isn't installed, pressing it just opens the Amazon Appstore page for it — I can still remap that"
  log "button by reading the raw keypress from the log instead, no need to install the app first. Press"
  log "Enter with nothing pressed when you're done."
  local -a detected=()
  local n pkg already dup keycode
  while [ "${#detected[@]}" -lt 8 ]; do
    read -r -p "Press a quick-launch button now, then Enter here (blank Enter to stop): " n </dev/tty
    [ -z "$n" ] && break
    pkg="$(adb -s "$DEVICE" shell dumpsys activity activities 2>/dev/null | grep -m1 'mResumedActivity' | sed -E 's/.*u0 ([^ /]+)\/.*/\1/')"
    if [ -z "$pkg" ]; then
      warn "Couldn't read what's in front right now — try again."
      continue
    fi
    if [ "$pkg" = "com.amazon.venezia" ]; then
      # The app isn't installed/enabled, so there's no window to match by package - but Fire OS's own
      # key policy logs the raw press first (KeyPressReceiver), which the Home-redirect helper's keycode
      # watcher can act on instead (needs READ_LOGS, granted above). Grab that keycode now.
      keycode="$(adb -s "$DEVICE" shell "logcat -d | grep -m1 'Remote button pressed'" 2>/dev/null \
        | grep -oE 'keyCode: [0-9]+' | grep -oE '[0-9]+')"
      if [ -z "$keycode" ]; then
        warn "That opened the Amazon Appstore (app not installed) and I couldn't read the keycode from the"
        warn "log — either install the app and press the button again, or try pressing it again now."
        continue
      fi
      pkg="KEY$keycode"
      ok "Detected: button sends keycode $keycode (its app isn't installed, so it opens the Appstore)"
      if ! confirm "Reprogram this button?" Y; then
        log "Skipping it — press a different button, or blank Enter to stop."
        continue
      fi
      dup=0
      for already in "${detected[@]}"; do [ "$already" = "$pkg" ] && dup=1; done
      if [ "$dup" = 1 ]; then
        warn "keycode $keycode was already detected from an earlier button — press a different one, or blank Enter to stop."
        continue
      fi
      detected+=("$pkg")
      continue
    fi
    if [ "$pkg" = "com.amazon.tv.launcher" ]; then
      warn "That opened Amazon's own home screen, not a separate app — can't remap this one via"
      warn "window-watching, skipping it. Two different things cause this, in order of likelihood:"
      warn "  1. Live TV (com.amazon.tv.livetv) is disabled — the actual root cause in a real report"
      warn "     (github.com/toolicious/home-on-fire/issues/12). If you declined re-enabling it above,"
      warn "     go back and do that, then try this button again."
      warn "  2. Rarer: some Fire OS 8 'tab bar' home screens route Live TV to a highlighted tab inside"
      warn "     the launcher itself (distinguishable only by which nav tab has accessibility focus, not"
      warn "     by package) instead of opening a separate window at all — still unconfirmed and"
      warn "     unresolved even upstream as of github.com/toolicious/home-on-fire/issues/10, so this"
      warn "     isn't handled here."
      continue
    fi
    if [ "$pkg" = "io.freemytv" ] || [ "$pkg" = "com.gathin.tvhome" ]; then
      warn "That opened $pkg (your own launcher/helper) — that's not a quick-launch app button, skipping it."
      continue
    fi
    dup=0
    for already in "${detected[@]}"; do [ "$already" = "$pkg" ] && dup=1; done
    if [ "$dup" = 1 ]; then
      warn "$pkg was already detected from an earlier button — press a different one, or blank Enter to stop."
      continue
    fi
    ok "Detected: $pkg"
    if ! confirm "Reprogram this button?" Y; then
      log "Skipping $pkg — press a different button, or blank Enter to stop."
      continue
    fi
    detected+=("$pkg")
  done

  if [ "${#detected[@]}" -eq 0 ]; then
    log "No buttons detected — nothing remapped."
    return 0
  fi

  local -a lines=()
  local src i choice target label
  for src in "${detected[@]}"; do
    echo
    case "$src" in
      KEY*) label="the button that opened the Appstore (keycode ${src#KEY}, app not installed)" ;;
      *) label="$src" ;;
    esac
    log "What should ${BLD}$label${RST}'s button open instead?"
    for ((i = 0; i < ${#app_pkgs[@]}; i++)); do
      printf '  %2d) %s\n' "$((i + 1))" "${app_pkgs[i]}"
    done
    read -r -p "Number, 'off' to disable it, or Enter to leave it alone: " choice </dev/tty
    target=""
    case "$choice" in
      '') continue ;;
      off | OFF) target="OFF" ;;
      *)
        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#app_pkgs[@]}" ]; then
          target="${app_pkgs[$((choice - 1))]}"
        else
          warn "Not a valid choice — leaving $src alone."
          continue
        fi
        ;;
    esac
    lines+=("$src=$target")
    ok "$label -> $target"
  done

  if [ "${#lines[@]}" -eq 0 ]; then
    log "No buttons remapped."
    return 0
  fi

  local cfg="$WORKDIR/button_redirects.txt"
  {
    echo "# Written by universal.sh - source.package=target.package, or source.package=OFF."
    printf '%s\n' "${lines[@]}"
  } >"$cfg"
  adb -s "$DEVICE" shell "run-as com.gathin.tvhome mkdir -p files" >/dev/null 2>&1
  if ! adb -s "$DEVICE" shell "run-as com.gathin.tvhome sh -c 'cat > files/button_redirects.txt'" <"$cfg" 2>/dev/null; then
    err "Couldn't push the config into com.gathin.tvhome's storage — button remapping not applied."
    return 1
  fi
  ok "Button remapping applied — takes effect immediately, no restart needed."
  ok "Remember: a remapped installed app's button shows a skippable on-screen notice first (Enter/center skips it)."
  echo "adb -s \"\$1\" shell \"run-as com.gathin.tvhome sh -c 'rm -f files/button_redirects.txt'\" >/dev/null 2>&1" >>"$STATE_FILE"
}

### =================================================================== MAIN
printf '%s\n' "${BLU}${BLD}"
cat <<'BANNER'
   _____ _          _______      __
  |  ___(_)_ __ ___|_   _\ \    / /
  | |_  | | '__/ _ \ | |  \ \  / /
  |  _| | | | |  __/ | |   \ \/ /
  |_|   |_|_|  \___| |_|    \__/   universal.sh
BANNER
printf '%s\n' "$RST"
log "Debloats, installs apps, and (optionally) replaces the Home button — all reversible with ${BLD}--restore${RST}."
echo
connect_device
detect_device
fetch_cleanyourtv_debloat "$MODEL"

[ -n "$EXTRA_DISABLE" ] && disable_pkgs "extra (your one-off list)" $EXTRA_DISABLE

echo
log "${BLD}Debloat menu${RST} — each category only disables packages (nothing is uninstalled), and every"
log "change is reversible with: ./universal.sh --restore"

# ask_category "question" default "$PKGS" "label" — skips the question entirely (no adb round
# trip either, category_done checks the PKG_LIST_ALL/_DISABLED snapshot) when every package in
# it that's actually on this device is already disabled, or none of them are on it at all.
ask_category() {
  local q="$1" def="$2" pkgs="$3" label="$4"
  if category_done "$pkgs"; then
    ok "$label: already disabled (or not on this device) — skipping."
  else
    confirm "$q" "$def" && disable_pkgs "$label" $pkgs
  fi
}
ask_category "Disable telemetry, crash & usage reporting?" Y "$PKGS_TELEMETRY" "telemetry"
ask_category "Disable ads, sponsored rows & upsell promos?" Y "$PKGS_ADS" "ads"
ask_category "Disable unused preloaded Amazon apps (Kids/FreeTime, Music, Photos, Silk browser, IMDb, whole-home audio, device-pairing helpers)?" Y "$PKGS_BLOAT" "bloat"
ask_category "Disable system notices, release notes & UX popups?" Y "$PKGS_NOISE" "system noise"
ask_category "Disable Alexa EXTRAS — alarms/timers/notifications/Alexa-controlled music? (voice search itself stays on either way, it's not in this list)" N "$PKGS_ALEXA_EXTRAS" "Alexa extras"

echo
# Only ever asks about streaming apps actually on this device (pkg_present, against the
# PKG_LIST_ALL snapshot) — most of these 13 aren't preinstalled on any given Fire TV, and asking
# about ones that aren't there was just dead questions to click through.
stream_item() {
  local label="$1"; shift
  pkg_present "$@" || return 0
  if category_done "$*"; then
    ok "  $label: already disabled — skipping."
  else
    confirm "  Disable $label?" Y && disable_pkgs "$label" "$@"
  fi
}
STREAM_PKGS_ALL="com.hulu.plus com.hbo.hbonow com.peacock.peacockfiretv com.tubitv.ott tv.pluto.android com.cbs.ott com.espn.gtv com.foxsports.videogo com.fox.fts.android com.fubo.firetv.screen com.nbcuni.telemundostation.houston.firetv com.amazon.webapps.nbc.telemundo com.univision.android com.adultswim.firetv com.amazon.rialto.cordova.webapp.webapp855cc15add08457a8a1fe62312eab585"
if pkg_present $STREAM_PKGS_ALL && confirm "Go through the preinstalled streaming apps on this device you don't use?" Y; then
  stream_item "Hulu" com.hulu.plus
  stream_item "Max (HBO)" com.hbo.hbonow
  stream_item "Peacock" com.peacock.peacockfiretv
  stream_item "Tubi" com.tubitv.ott
  stream_item "Pluto TV" tv.pluto.android
  stream_item "Paramount+" com.cbs.ott
  stream_item "ESPN" com.espn.gtv com.foxsports.videogo
  stream_item "FOX" com.fox.fts.android
  stream_item "fuboTV" com.fubo.firetv.screen
  stream_item "Telemundo" com.nbcuni.telemundostation.houston.firetv com.amazon.webapps.nbc.telemundo
  stream_item "Univision" com.univision.android
  stream_item "Adult Swim" com.adultswim.firetv
  stream_item "Fox News web app" com.amazon.rialto.cordova.webapp.webapp855cc15add08457a8a1fe62312eab585
fi

# uninstall_pkgs — unlike disable_pkgs above, this actually removes the app for the current user
# (`pm uninstall --user 0`), not just disables it. Not logged to $STATE_FILE: --restore only ever
# runs `pm enable` (disable_pkgs's job), which can't bring an uninstalled app back — reinstalling
# from the Amazon Appstore is the only way back. Opt-in, off by default, used only for the handful
# of apps below that people asked to remove outright rather than just disable.
uninstall_pkgs() {   # uninstall_pkgs "label" pkg1 [pkg2 ...]
  local label="$1"; shift
  local pkg present out
  for pkg in "$@"; do
    if is_protected "$pkg"; then
      warn "skip (protected by universal.sh): $pkg"
      continue
    fi
    present="$(adb -s "$DEVICE" shell pm list packages "$pkg" 2>/dev/null | tr -d '\r')"
    [ -n "$present" ] || continue
    out="$(adb -s "$DEVICE" shell pm uninstall --user 0 "$pkg" 2>&1 | tr -d '\r')"
    if [[ "$out" == *"Success"* ]]; then
      echo "   uninstalled  $pkg   # $label"
    else
      warn "could not uninstall $pkg (protected by Fire OS, or needs root): $out"
    fi
  done
}

uninstall_item() {   # uninstall_item "label" pkg1 [pkg2 ...]
  local label="$1"; shift
  pkg_present "$@" || return 0
  confirm "  Uninstall $label? (removed outright, not just disabled — reinstall from the Appstore if you change your mind)" N && uninstall_pkgs "$label" "$@"
}

UNINSTALL_PKGS_ALL="com.amazon.avod.thirdpartyclient com.disney.disneyplus com.instagram.android com.microsoft.xcloud com.amazon.luna com.netflix.ninja"
if pkg_present $UNINSTALL_PKGS_ALL; then
  echo
  if confirm "Go through streaming/social apps you'd rather uninstall outright than just disable (Prime Video, Disney+, Instagram, Xbox, Luna, Netflix)?" N; then
    uninstall_item "Prime Video" com.amazon.avod.thirdpartyclient
    uninstall_item "Disney+" com.disney.disneyplus
    uninstall_item "Instagram" com.instagram.android
    uninstall_item "Xbox" com.microsoft.xcloud
    uninstall_item "Luna" com.amazon.luna
    uninstall_item "Netflix" com.netflix.ninja
  fi
fi

echo
log "Debloat done — $DISABLED_COUNT package(s) newly disabled this run."

### ---------------------------------------------------------------- app installer
require_cmd python3 "Needed to read GitHub's release API; macOS ships it by default."

echo
log "${BLD}App installer${RST}"

# add_app_item key label default [pkg...] — leaves this off the menu (one quiet note instead)
# when a given package is already on the device, rather than asking about it again every run.
APP_ITEMS=(); APP_KEYS=(); APP_DEFAULTS=()
add_app_item() {
  local key="$1" label="$2" def="$3"; shift 3
  if [ $# -gt 0 ] && pkg_present "$@"; then
    ok "${label%% —*}: already installed — skipping."
    return
  fi
  APP_KEYS+=("$key"); APP_ITEMS+=("$label"); APP_DEFAULTS+=("$def")
}
# is_picked key — true only if that key made it into the menu AND ended up checked (false for
# anything add_app_item left out as already-done, same as for an unchecked item).
is_picked() {
  local k="$1" i
  for i in "${!APP_KEYS[@]}"; do
    [ "${APP_KEYS[i]}" = "$k" ] && { [ "${APP_SEL[i]}" = 1 ]; return; }
  done
  return 1
}

add_app_item tizentube "TizenTube Cobalt — ad-free/SponsorBlock YouTube (Cobalt, reisxd's fork; real TizenTube is Tizen-only)" 1 io.gh.reisxd.tizentube.cobalt
add_app_item phairplay "PhairPlay — your AirPlay 2/DLNA receiver" 1 com.phairplay.firetv
add_app_item stremio "Stremio — media center" 1 com.stremio.one
add_app_item myspoti "Myspoti — Spotify client for Fire TV/Android TV" 0 app.myspoti.stable
add_app_item applemusictv "Apple Music TV — your app" 0 com.applemusicktv
add_app_item netguard "NetGuard — no-root, per-app firewall" 1 eu.faircode.netguard
if category_done "$OTA_PACKAGES"; then
  ok "System-update checker: already disabled — skipping."
else
  add_app_item ota "Disable updates — disables the Fire TV system-update checker" 1
fi
add_app_item freemytv "FreeMyTV — clean, ad-free home screen (built from the local customized source)" 1 io.freemytv
add_app_item aerial "AerialViews — Apple-TV-style aerial drone video screensaver" 1 com.neilturner.aerialviews

if [ "${#APP_ITEMS[@]}" -eq 0 ]; then
  log "Everything in the app installer is already set up — nothing to ask."
  APP_SEL=()
else
  defaults_csv="$(IFS=,; echo "${APP_DEFAULTS[*]}")"
  multiselect "Pick what to install/do:" APP_SEL "$defaults_csv" "${APP_ITEMS[@]}"
fi

# Everything that's just a plain APK gets its download started now, in the background, so it's
# running while we resolve the next URL / build FreeMyTV / ask follow-ups below — adb install
# still happens one at a time (process_queue, once there's nothing left to ask first).
if is_picked tizentube; then
  cobalt_arch="arm64"; [ "$ARCH" = "armeabi-v7a" ] && cobalt_arch="arm"
  queue_download "TizenTube Cobalt" "$(gh_pick_asset reisxd/TizenTubeCobalt "cobalt-${cobalt_arch}\\.apk$" 0)"
fi

if is_picked phairplay; then
  url="$(gh_pick_asset JObersi10/PhairPlay "[Ff]ire[Tt][Vv].*\\.apk$|firetv.*\\.apk$" 0)"
  [ -z "$url" ] && url="$(gh_pick_asset JObersi10/PhairPlay "firetv.*\\.apk$" 1)"
  queue_download "PhairPlay" "$url"
fi

if is_picked stremio; then
  page="$(curl -fsSL -A 'Mozilla/5.0' https://www.stremio.com/downloads 2>/dev/null)"
  url="$(printf '%s' "$page" | grep -oE "https://dl\.strem\.io/android/v[0-9][^\"' ]*-androidTV/[^\"' ]*${ARCH}\.apk" | sort -V | tail -1)"
  if [ -z "$url" ]; then
    warn "Couldn't scrape stremio.com/downloads — using a known-good build as fallback (check stremio.com/downloads if this is stale)."
    if [ "$ARCH" = "arm64-v8a" ]; then
      url="https://dl.strem.io/android/v1.12.1-androidTV/com.stremio.one-1.12.1-53145729-arm64-v8a.apk"
    else
      url="https://dl.strem.io/android/v1.12.1-androidTV/com.stremio.one-1.12.1-51048577-armeabi-v7a.apk"
    fi
  fi
  queue_download "Stremio" "$url"
fi

if is_picked myspoti; then
  url="$(gh_pick_asset kota-zo/myspoti "TV\\.apk$" 0)"
  [ -z "$url" ] && url="https://github.com/kota-zo/myspoti/releases/download/v2.4.0/Myspoti-2.4.0-TV.apk"
  queue_download "Myspoti" "$url"
fi

is_picked applemusictv && queue_download "Apple Music TV" "$(gh_pick_asset JObersi10/apple-music-tv "AM-TV.*\\.apk$|Apple-Music-TV\\.apk$" 0)"

NETGUARD_PICKED=0; is_picked netguard && NETGUARD_PICKED=1
[ "$NETGUARD_PICKED" = 1 ] && queue_download "NetGuard" "$(gh_pick_asset M66B/NetGuard "release\\.apk$" 0)"

AERIAL_PICKED=0; is_picked aerial && AERIAL_PICKED=1
[ "$AERIAL_PICKED" = 1 ] && queue_download "AerialViews" "$(gh_pick_asset theothernt/AerialViews "aerial-views.*\\.apk$" 0)"

if is_picked ota; then
  disable_pkgs "system update checker" $OTA_PACKAGES
  warn "Note: community reports are mixed on whether this fully blocks OTA installs vs. just the manual"
  warn "check in Settings — treat it as best-effort, and expect to re-run this after any update that slips through."
fi

INSTALLED_FREEMYTV=0
if is_picked freemytv && build_and_install_freemytv; then
  INSTALLED_FREEMYTV=1
  adb -s "$DEVICE" shell am start -n io.freemytv/.SettingsActivity >/dev/null 2>&1
  if confirm "Also replace Amazon's screensaver with FreeMyTV's (same idea as the Home redirect, just for idle timeout — skip this if you'd rather use AerialViews below, which looks better)?" N; then
    saver_class=".Screensaver"
    saver_major="${ANDROID_VER%%.*}"
    case "$saver_major" in
      11|12) saver_class=".ScreensaverAlone" ;;   # FreeMyTV runs the dream alone on Android 11-12L
    esac
    adb -s "$DEVICE" shell settings put secure screensaver_components "io.freemytv/${saver_class}"
    adb -s "$DEVICE" shell settings put secure screensaver_enabled 1
    ok "Screensaver set to FreeMyTV ($saver_class for Android $ANDROID_VER)."
  fi
fi

process_queue   # pick up whatever's still downloading and install each one, now that nothing's
                # left to ask before them

INSTALLED_NETGUARD=0
if [ "$NETGUARD_PICKED" = 1 ] && [ -n "$(adb -s "$DEVICE" shell pm list packages eu.faircode.netguard 2>/dev/null | tr -d '\r')" ]; then
  INSTALLED_NETGUARD=1
  log "Granting NetGuard VPN permission (best-effort — Fire OS may refuse this without root) ..."
  if adb -s "$DEVICE" shell appops set eu.faircode.netguard ACTIVATE_VPN allow >/dev/null 2>&1; then
    ok "VPN permission pre-granted."
  else
    warn "Could not pre-grant it — you'll need to open NetGuard on the TV once and accept the 'VPN connection request' prompt yourself."
  fi
  adb -s "$DEVICE" shell am start -n eu.faircode.netguard/.ActivityMain >/dev/null 2>&1
fi

if [ "$AERIAL_PICKED" = 1 ] && [ -n "$(adb -s "$DEVICE" shell pm list packages com.neilturner.aerialviews 2>/dev/null | tr -d '\r')" ]; then
  if confirm "Set AerialViews as the screensaver (overrides any other screensaver choice above)?" Y; then
    adb -s "$DEVICE" shell settings put secure screensaver_components com.neilturner.aerialviews/.ui.screensaver.DreamActivity
    adb -s "$DEVICE" shell settings put secure screensaver_default_component com.neilturner.aerialviews/.ui.screensaver.DreamActivity
    adb -s "$DEVICE" shell settings put secure screensaver_enabled 1
    adb -s "$DEVICE" shell settings put secure contextual_screen_off_timeout 300000
    adb -s "$DEVICE" shell settings put secure amazon_ambient_enabled 0
    adb -s "$DEVICE" shell appops set com.neilturner.aerialviews SYSTEM_ALERT_WINDOW allow
    ok "Screensaver set to AerialViews."
  fi
fi

HAS_FREEMYTV="$(adb -s "$DEVICE" shell pm list packages io.freemytv 2>/dev/null | tr -d '\r')"
[ -z "$HAS_FREEMYTV" ] && warn "FreeMyTV isn't installed — the helper below would fall back to its own plain screen instead of FreeMyTV."
INSTALLED_HOME_REDIRECT=0
INSTALLED_HOME_REDIRECT_3P=0
if confirm "Actually replace Fire TV's Home-button behavior — build & install a tiny helper that reopens FreeMyTV the instant Amazon's home screen appears?" Y; then
  build_and_install_home_redirect && INSTALLED_HOME_REDIRECT=1
elif confirm "Use Home Redirect instead (github.com/Home-Redirect/firetv-home-redirect) — a more full-featured third-party alternative: any launcher, self-updating, and it remaps the Live TV + preset app buttons itself. Tested working on Fire OS 7 and 8." N; then
  install_home_redirect_thirdparty && INSTALLED_HOME_REDIRECT_3P=1
fi
if [ "$INSTALLED_HOME_REDIRECT_3P" = 1 ]; then
  log "Skipping this script's own app-button remapping below — Home Redirect remaps the Live TV and"
  log "preset app buttons itself (open it on the TV to set that up)."
elif [ "$INSTALLED_HOME_REDIRECT" = 1 ] && [ -n "$FIREOS_MAJOR" ] && [ "$FIREOS_MAJOR" -lt 7 ]; then
  log "Skipping this script's own app-button remapping below — it's built on the same accessibility"
  log "service as the Home redirect, which doesn't run on Fire OS 6 (Home-only fallback above)."
else
  configure_button_redirects
fi

### ---------------------------------------------------------------- local cache cleanup
# --restore only ever reads the single newest restore-*.sh (`ls -t ... | head -1`, in the
# --restore block above), so older ones in $STATE_DIR are pure buildup on this Mac with no further
# use. Keep the newest few as a safety margin (in case this run's own restore is ever needed
# alongside the one before it) and clear the rest.
KEEP_RESTORE_FILES=5
old_restores=()
while IFS= read -r f; do old_restores+=("$f"); done < <(ls -t "$STATE_DIR"/restore-*.sh 2>/dev/null | tail -n "+$((KEEP_RESTORE_FILES + 1))")
if [ "${#old_restores[@]}" -gt 0 ]; then
  rm -f "${old_restores[@]}"
  ok "Cleared ${#old_restores[@]} old restore file(s) from $STATE_DIR (kept the newest $KEEP_RESTORE_FILES)."
fi

### ---------------------------------------------------------------- summary
echo
box "Setup complete"
echo "  Restore script: $STATE_FILE"
echo "  Undo this run's disables with:  ./universal.sh --restore"

if [ "$INSTALLED_FREEMYTV" = 1 ] && [ "$INSTALLED_HOME_REDIRECT" != 1 ] && [ "$INSTALLED_HOME_REDIRECT_3P" != 1 ]; then
  echo
  warn "FreeMyTV: its Settings screen should now be open on the TV. Fire OS always keeps Amazon's"
  warn "launcher bound to the physical Home button (no app can replace that) — FreeMyTV instead"
  warn "switches itself into 'Free My TV mode' from inside the app over its own local ADB connection."
  warn "On the TV: accept the 'Allow USB debugging?' prompt if it pops up, then turn on Free My TV"
  warn "mode from the Settings screen."
fi
if [ "$INSTALLED_HOME_REDIRECT" = 1 ]; then
  echo
  ok "Home button -> FreeMyTV is wired up: pressing Home now reopens FreeMyTV automatically,"
  ok "even though Amazon's launcher still technically answers it first (that redirect happens in"
  ok "well under a second). To go back to Amazon's real home screen at any point, either uninstall"
  ok "the helper (./universal.sh --restore undoes this run, including it) or turn off accessibility"
  ok "services for it in Settings > Accessibility on the TV."
fi
if [ "$INSTALLED_HOME_REDIRECT_3P" = 1 ]; then
  echo
  ok "Home Redirect (third-party) is installed. Open it on the TV once to pick which launcher Home"
  ok "should open and to set up Instant Home (needs the two on-TV prompts its own setup walks through)."
  ok "If the remote ever gets stuck, hold Back for 10s to release it and turn the redirect off; redo"
  ok "that from inside the app. ./universal.sh --restore undoes this run (runs its own 'Undo setup'"
  ok "step, then uninstalls it)."
fi
if [ "$INSTALLED_NETGUARD" = 1 ]; then
  warn "NetGuard: if the VPN permission wasn't pre-granted above, accept the one-time 'VPN connection"
  warn "request' prompt on the TV, then flip it on from NetGuard's own screen."
fi

echo
log "Re-run ./universal.sh any time — it reuses this same flow to pick up newer app releases or"
log "disable one more package later. No separate update-checker app needed."
