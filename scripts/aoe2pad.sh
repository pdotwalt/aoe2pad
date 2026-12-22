#!/bin/zsh
# AoE2Pad — Native M4 iPad Pro builder & manager (runs on MacBook Neo)
# Usage:
#   scripts/aoe2pad.sh check     Verify Xcode, Steam AoE2:DE, iPad USB, signing profile
#   scripts/aoe2pad.sh build     Build, sign (with increased-memory-limit) & install on iPad
#   scripts/aoe2pad.sh sync      Incremental USB-C sync of AgeOfEmpires2Data (~20 GB)
#   scripts/aoe2pad.sh pair      Write MacBook Neo LAN/Tailscale relay config to iPad
#   scripts/aoe2pad.sh relay     Start optional Stock Mac Steam Relay on MacBook Neo
#   scripts/aoe2pad.sh bench     Run automated 1.0x/1.5x/2.0x FPS, RAM & thermal benchmark matrix on iPad
set -euo pipefail
ROOT=${0:A:h:h}
cd "$ROOT"

BUNDLE=${AOE2PAD_BUNDLE_ID:-com.aoe2pad.game}
GAME_DIR=${AOE2PAD_GAME_DIR:-"$HOME/Library/Application Support/Steam/steamapps/common/AoE2DE"}
STEAM_DIR=${AOE2PAD_STEAM_DIR:-"$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS"}
STATE="$HOME/Library/Application Support/AoE2Pad"
RELAY_PORT=61343

ok()   { print -P "  %F{green}✓%f $1"; }
bad()  { print -P "  %F{red}✗%f $1"; print "      -> $2"; FAILED=1; }

find_udid() {
  [[ -n ${AOE2PAD_UDID:-} ]] && { print "$AOE2PAD_UDID"; return; }
  local tmp=$(mktemp)
  xcrun devicectl list devices --json-output "$tmp" >/dev/null 2>&1 || true
  python3 - "$tmp" <<'PY'
import json, sys
try:
    devs = json.load(open(sys.argv[1]))["result"]["devices"]
    print(next((d["hardwareProperties"]["udid"] for d in devs
                if d["hardwareProperties"].get("reality") == "physical"
                and d["hardwareProperties"].get("deviceType") == "iPad"
                and d["connectionProperties"].get("pairingState") == "paired"), ""))
except Exception:
    print("")
PY
  rm -f "$tmp"
}

cmd_check() {
  FAILED=0
  print "AoE2Pad MacBook Neo preflight check (bundle: $BUNDLE)"
  xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1 && ok "Xcode + iPhoneOS SDK" \
    || bad "Xcode iPhoneOS SDK missing" "Install Xcode from the App Store and open it once."
  [[ -f "$GAME_DIR/Age Of Empires II.app/Contents/MacOS/Age Of Empires II" ]] && ok "Mac AoE2:DE installed in Steam" \
    || bad "Mac AoE2:DE not found" "Install Age of Empires II: DE in Steam for Mac."
  [[ -f "$STEAM_DIR/steamclient.dylib" ]] && ok "Steam for Mac libraries found" \
    || bad "Steam for Mac not found" "Open Steam for Mac once so it downloads its arm64 client."
  pkg-config --exists libimobiledevice-1.0 2>/dev/null && ok "libimobiledevice (fast USB sync)" \
    || print "  · Optional: brew install libimobiledevice pkgconf (or drag AgeOfEmpires2Data in Finder -> Files)"
  local UDID=$(find_udid)
  if [[ -n "$UDID" ]]; then
    ok "iPad connected ($UDID)"
    python3 scripts/find_signing.py "$BUNDLE" "$UDID" >/dev/null 2>&1 \
      && ok "Paid signing profile with Increased Memory Limit" \
      || bad "Signing profile missing/incomplete" "$(python3 scripts/find_signing.py "$BUNDLE" "$UDID" 2>&1 || true)"
  else
    bad "No paired iPad detected" "Connect your M4 iPad Pro via USB-C, unlock, tap Trust, and enable Developer Mode."
  fi
  (( FAILED == 0 )) && print "\nAll set! Run: scripts/aoe2pad.sh build" || return 1
}

cmd_build() {
  local UDID=$(find_udid)
  [[ -n "$UDID" ]] || { print "Connect your M4 iPad Pro via USB-C first."; return 1; }
  local FOUND=$(python3 scripts/find_signing.py "$BUNDLE" "$UDID")
  local PROFILE=${FOUND%%$'\n'*}
  local IDENTITY=${FOUND##*$'\n'}
  local OUT="$ROOT/build/AoE2Pad.app"
  mkdir -p "$ROOT/build"
  python3 tools/build_app.py \
    --game-dir "$GAME_DIR" \
    --steam-dir "$STEAM_DIR" \
    --bundle-id "$BUNDLE" \
    --profile "$PROFILE" \
    --identity "$IDENTITY" \
    --output "$OUT"
  print "Installing $OUT onto iPad $UDID (in-place; saves & game data preserved)…"
  xcrun devicectl device install app --device "$UDID" "$OUT"
}

cmd_sync() {
  local UDID=$(find_udid)
  [[ -n "$UDID" ]] || { print "Connect your M4 iPad Pro via USB-C first."; return 1; }
  [[ -d "$GAME_DIR/AgeOfEmpires2Data" ]] || { print "AgeOfEmpires2Data not found in $GAME_DIR"; return 1; }
  if command -v afcclient >/dev/null 2>&1; then
    print "Syncing AgeOfEmpires2Data via AFC… (or drag the folder onto AoE2Pad in Finder -> Files)"
    xcrun devicectl device copy to --device "$UDID" --domain-type appDataContainer \
      --domain-identifier "$BUNDLE" --source "$GAME_DIR/AgeOfEmpires2Data" --destination "Documents/AgeOfEmpires2Data"
  else
    print "Copying AgeOfEmpires2Data via devicectl…"
    xcrun devicectl device copy to --device "$UDID" --domain-type appDataContainer \
      --domain-identifier "$BUNDLE" --source "$GAME_DIR/AgeOfEmpires2Data" --destination "Documents/AgeOfEmpires2Data"
  fi
}

cmd_pair() {
  local UDID=$(find_udid)
  [[ -n "$UDID" ]] || { print "Connect your M4 iPad Pro via USB-C first."; return 1; }
  mkdir -p "$STATE"; chmod 700 "$STATE"
  [[ -s "$STATE/relay.token" ]] || { openssl rand -hex 32 > "$STATE/relay.token"; chmod 600 "$STATE/relay.token"; }
  local HOSTS=() IP
  for IF in en0 en1; do IP=$(ipconfig getifaddr "$IF" 2>/dev/null || true); [[ -n "$IP" ]] && HOSTS+="$IP"; done
  HOSTS+="$(scutil --get LocalHostName 2>/dev/null || hostname).local"
  for TS in tailscale /Applications/Tailscale.app/Contents/MacOS/Tailscale; do
    IP=$($TS ip -4 2>/dev/null | head -1 || true)
    [[ -n "$IP" ]] && { HOSTS+="$IP"; break; }
  done
  local LIST=${(j:,:)HOSTS}
  local TMP=$(mktemp)
  print -l \
    "AOE2PAD_RELAY_HOST=$LIST" \
    "AOE2PAD_RELAY_PORT=$RELAY_PORT" \
    "AOE2PAD_RELAY_TOKEN=$(cat "$STATE/relay.token")" > "$TMP"
  xcrun devicectl device copy to --device "$UDID" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --source "$TMP" --destination "Documents/AoE2PadRelay.env"
  rm -f "$TMP"
  print "Paired iPad with MacBook Neo relay hosts: $LIST"
  print "Start relay with: scripts/aoe2pad.sh relay"
}

cmd_relay() {
  [[ -s "$STATE/relay.token" ]] || { print "Run scripts/aoe2pad.sh pair first."; return 1; }
  exec python3 scripts/host_relay.py --port "$RELAY_PORT" --token-file "$STATE/relay.token"
}

cmd_bench() {
  local UDID=$(find_udid)
  [[ -n "$UDID" ]] || { print "Connect your M4 iPad Pro via USB-C first."; return 1; }
  python3 scripts/benchmark_ipad.py --udid "$UDID" --bundle-id "$BUNDLE" "$@"
}

case "${1:-check}" in
  check) cmd_check ;;
  build) cmd_build ;;
  sync)  cmd_sync ;;
  pair)  cmd_pair ;;
  relay) cmd_relay ;;
  bench) shift; cmd_bench "$@" ;;
  *)     sed -n '2,9p' "$0"; exit 2 ;;
esac
