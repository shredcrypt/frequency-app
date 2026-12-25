#!/bin/zsh
# Builds the Frequency iPhone app and installs it on your iPhone (same Wi-Fi as this Mac, or a cable).
# With a free Apple account the app stops opening after 7 days — run this again to renew it.
# It only says "Done" after checking the app really is on the phone with a fresh 7-day signature.
set -uo pipefail
ROOT=${0:A:h:h}
cd "$ROOT" || { echo "❌ Can't find $ROOT"; exit 1; }
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
BUNDLE="local.frequency.phone"
LOG="$ROOT/build/install-iphone.log"
mkdir -p "$ROOT/build"; : > "$LOG"

say() { print -r -- "$1"; }
fail() { say "❌ $1"; say "   (details: $LOG)"; exit 1; }

# 1. Your Apple account's team (Xcode → Settings → Apple Accounts).
TEAM=$(defaults export com.apple.dt.Xcode - 2>/dev/null | python3 -c '
import plistlib, sys
d = plistlib.loads(sys.stdin.buffer.read())
teams = [t for ts in d.get("IDEProvisioningTeamByIdentifier", {}).values() for t in ts]
print(teams[0]["teamID"] if teams else "")' 2>/dev/null)
[[ -n "$TEAM" ]] || fail "No Apple account in Xcode. Open Xcode → Settings → Apple Accounts → + and sign in, then run this again."

# 2. Find the iPhone and wait (up to 90 s) until it's reachable.
find_phone() {
  local j=$(mktemp)
  xcrun devicectl list devices --json-output "$j" >/dev/null 2>&1
  python3 - "$j" <<'PY'
import json, sys
try: devs = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception: devs = []
ph = [d for d in devs if d.get("hardwareProperties", {}).get("deviceType") == "iPhone"
      and d.get("hardwareProperties", {}).get("reality") == "physical"]
ph.sort(key=lambda d: 0 if d.get("connectionProperties", {}).get("tunnelState") == "connected" else 1)
if ph:
    d = ph[0]
    print(d["hardwareProperties"]["udid"], d.get("connectionProperties", {}).get("tunnelState", "?"),
          d.get("deviceProperties", {}).get("developerModeStatus", "?"), d.get("deviceProperties", {}).get("name", "iPhone").replace(" ", "_"))
PY
  rm -f "$j"
}
say "Looking for your iPhone… (unlock it; same Wi-Fi as this Mac, or plug it in)"
DEVICE=""; STATE=""; DEVMODE=""; NAME=""
for i in {1..30}; do
  read -r DEVICE STATE DEVMODE NAME <<< "$(find_phone)"
  [[ -n "$DEVICE" && "$STATE" == "connected" ]] && break
  # Waking the tunnel: asking for the phone's details makes macOS connect to it.
  [[ -n "$DEVICE" ]] && xcrun devicectl device info details --device "$DEVICE" >/dev/null 2>&1
  sleep 3
done
[[ -n "$DEVICE" ]] || fail "No iPhone paired with this Mac. Plug it in with a cable once, unlock it and tap 'Trust'."
[[ "$STATE" == "connected" ]] || fail "Can't reach ${NAME//_/ }. Unlock it and keep it on the same Wi-Fi as this Mac (or plug it in), then run this again."
[[ "$DEVMODE" != "disabled" ]] || fail "Developer Mode is off on the iPhone: Settings → Privacy & Security → Developer Mode → On (it restarts), then run this again."
say "iPhone: ${NAME//_/ }"

# 3. Build. Delete cached signing profiles for this app first: Xcode would otherwise reuse one that
#    expires in hours, and the "renewal" would renew nothing (the old script's bug).
for dir in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" "$HOME/Library/MobileDevice/Provisioning Profiles"; do
  [[ -d "$dir" ]] || continue
  for p in "$dir"/*.mobileprovision(N); do
    security cms -D -i "$p" 2>/dev/null | grep -q "$BUNDLE" && rm -f "$p"
  done
done
say "Building (about a minute)…"
./scripts/gen.sh >>"$LOG" 2>&1 || fail "Couldn't prepare the project."
xcodebuild -project Frequency.xcodeproj -scheme FrequencyPhone -configuration Release \
  -destination "id=$DEVICE" -derivedDataPath build/PhoneRelease \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Automatic build >>"$LOG" 2>&1 || fail "Build failed. If it mentions signing, open Xcode once and sign in again under Settings → Apple Accounts."
APP="build/PhoneRelease/Build/Products/Release-iphoneos/Frequency.app"
[[ -d "$APP" ]] || fail "Build produced no app."

# The new signature must be fresh (about 7 days), or the app would die again soon.
EXP=$(security cms -D -i "$APP/embedded.mobileprovision" 2>/dev/null | plutil -extract ExpirationDate raw -o - - 2>/dev/null)
DAYS=$(python3 -c "import datetime,sys; e=datetime.datetime.fromisoformat(sys.argv[1].replace('Z','+00:00')); print(int((e-datetime.datetime.now(datetime.timezone.utc)).total_seconds()//86400))" "$EXP" 2>/dev/null || echo 0)
(( DAYS >= 5 )) || fail "Xcode signed it for only $DAYS more day(s). Open Xcode → Settings → Apple Accounts, select your account, click 'Download Manual Profiles', then run this again."

# 4. Install, then check it's really there.
say "Installing…"
xcrun devicectl device install app --device "$DEVICE" "$APP" >>"$LOG" 2>&1 || fail "Install failed (iPhone locked? Unlock it and run this again)."
xcrun devicectl device info apps --device "$DEVICE" --bundle-id "$BUNDLE" 2>/dev/null | grep -q "$BUNDLE" || fail "The iPhone doesn't list the app after installing. Run this again with the iPhone unlocked."

if xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE" >>"$LOG" 2>&1; then
  say "✅ Done. Frequency is on your iPhone and open, signed until $(date -j -f %Y-%m-%dT%H:%M:%SZ "$EXP" "+%A %-d %B" 2>/dev/null || echo "$EXP") — run this again before then."
else
  say "✅ Installed and signed for $DAYS days."
  say "   First time only: iPhone Settings → General → VPN & Device Management → your Apple ID → Trust. Then open Frequency."
fi
# Remember when, so the Mac can remind you before it runs out.
defaults write local.frequency.app phone.signedUntil "$EXP" 2>/dev/null
