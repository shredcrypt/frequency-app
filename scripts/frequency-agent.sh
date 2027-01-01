#!/bin/zsh
# Ask the running Frequency app for something without bringing it forward.
# Ops: ping | accounts | mail | read | handoff | outbox-add | outbox | outbox-remove | outbox-settle
#   mail    [--account EMAIL] [--query WORDS] [--since-ms EPOCH_MS] [--until-ms EPOCH_MS] [--limit 1..100] [--message-id ID] [--no-body]
#           (read-only search across synced Gmail/IMAP mail; account matches email/display name; up to 8 query tokens; returns unhydratedCount)
#   read    --site web|profile3|profile4|profile2|fansly|instagram --url https://… [--step …] [--click …] [--script …] [--shot] [--wait SECONDS]
#   handoff --site profile3|profile4 --url https://… --message "Log into X here, then press Done" [--wait SECONDS]
#   read … --file /abs/video.mp4   (the page's file chooser gets this file; photos/videos only)
#   --click 'wait:TEXT' | 'until:JS' | 'js:JS'   (steps between clicks; each wait gives up after 45 s, or 5 min with --file)
#   --step-wait SECONDS   (your own limit for each wait:/until: step, 5 to 300)
#   --click 'type:SELECTOR|TEXT'   (clicks that box and types, replacing what was in it; never a password box)
#   outbox-add --site instagram --account 1 --do follow|message --to USERNAME [--message "one line"] [--again]
#       (nothing happens on Instagram until the person presses Send in Frequency's toolbar)
#       --again: only after checking on Instagram that the earlier one really didn't go out
#   read --site instagram --account 1 --chat USERNAME [--shot]   (opens that chat and reads it; sends nothing)
#   outbox   (what is waiting, sent, skipped or failed)      outbox-remove --item ID
#   outbox-settle --item ID --as sent|failed   (an unsure one, after looking at it on Instagram)
#   self-send --site signal|whatsapp [--to "group name"] --file /abs/file [--message "caption"]
#       (a real send through the app's own send code, only ever to a chat with nobody in it but the person:
#        Signal's Note to Self, or a WhatsApp group they are alone in. The engine asks the network each time.)
#   self-check --site … --item ID [--again]   (status, how far it is; --again downloads it back and compares)
#   self-stop | self-unsend --site … --item ID
# FrequencyTest: scripts/frequency-agent.sh --test ping
set -euo pipefail
testapp=0
if [[ ${1:-} == --test ]]; then
  testapp=1
  shift
fi
if (( testapp )); then
  home="$HOME/Library/Application Support/FrequencyTest/agent"
  running=/FrequencyTest.app/Contents/MacOS/FrequencyTest
else
  home="$HOME/Library/Application Support/Frequency/agent"
  running=/Frequency.app/Contents/MacOS/Frequency
fi
mkdir -p "$home"

fail() {
  python3 -c 'import json,sys; print(json.dumps({"ok": False, "error": sys.argv[1]}))' "$1"
  exit 1
}

# Looks at the program itself, not at command lines: a shell that only mentions the app is not the app.
app_open() {
  ps -axo comm= | awk -v r="$running" 'length($0) >= length(r) && substr($0, length($0) - length(r) + 1) == r { found = 1 } END { exit !found }'
}

if ! app_open; then
  if (( testapp )); then
    open -g -j -a /Applications/FrequencyTest.app
  else
    fail "Frequency is not running. It was not opened, so the screen stays as it is."
  fi
fi

if [[ ! -f "$home/ready" ]]; then
  # Give a just-launched test app a moment to write ready.
  for _ in {1..25}; do
    [[ -f "$home/ready" ]] && break
    sleep 0.2
  done
fi
if [[ ! -f "$home/ready" ]]; then
  fail "Frequency is open, but this copy can't take a background ask yet. Quit it when you can and run scripts/install.sh."
fi

op=${1:-ping}
shift || true
id=$(python3 -c 'import uuid; print(uuid.uuid4())')
# Frequency writes 2 in "ready" when it can take several asks at once, each with its own files.
many=0
[[ $(<"$home/ready") == 2 ]] && many=1
tmp="$home/request-$id.tmp"
trap 'rm -f "$tmp"' EXIT
if ! python3 - "$id" "$op" $$ "$@" <<'PY' > "$tmp"
import json, sys
def fail(msg):
    print(json.dumps({"ok": False, "error": msg}))
    sys.exit(2)
def require_val(flag, args, idx):
    if idx >= len(args):
        fail(f"Missing value for {flag}")
    return args[idx]
def parse_int(flag, val):
    try:
        return int(val)
    except ValueError:
        fail(f"Invalid integer for {flag}: {val}")
i = 1
req = {"id": sys.argv[1], "op": sys.argv[2], "pid": int(sys.argv[3])}
args = sys.argv[4:]
steps = []
clicks = []
files = []
while i <= len(args):
    a = args[i - 1]
    if a == "--site":
        req["site"] = require_val(a, args, i); i += 2; continue
    if a == "--account":
        req["account"] = require_val(a, args, i); i += 2; continue
    if a == "--url":
        req["url"] = require_val(a, args, i); i += 2; continue
    if a == "--step":
        steps.append(require_val(a, args, i)); i += 2; continue
    if a == "--script":
        req["script"] = require_val(a, args, i); i += 2; continue
    if a == "--file":
        files.append(require_val(a, args, i)); i += 2; continue
    if a == "--click":
        clicks.append(require_val(a, args, i)); i += 2; continue
    if a == "--wait-text":
        req["waitText"] = require_val(a, args, i); i += 2; continue
    if a == "--hold":
        req["hold"] = parse_int(a, require_val(a, args, i)); i += 2; continue
    if a == "--step-wait":
        req["stepWait"] = parse_int(a, require_val(a, args, i)); i += 2; continue
    if a == "--again":
        req["again"] = True; i += 1; continue
    if a == "--chat":
        req["chat"] = require_val(a, args, i); i += 2; continue
    if a == "--shot":
        req["shot"] = True; i += 1; continue
    if a == "--seconds":
        req["seconds"] = parse_int(a, require_val(a, args, i)); i += 2; continue
    if a == "--message":
        req["message"] = require_val(a, args, i); i += 2; continue
    if a == "--do":
        req["action"] = require_val(a, args, i); i += 2; continue
    if a == "--to":
        req["to"] = require_val(a, args, i); i += 2; continue
    if a == "--as":
        req["as"] = require_val(a, args, i); i += 2; continue
    if a == "--item":
        req["item"] = require_val(a, args, i); i += 2; continue
    if a == "--wait":
        req["wait"] = parse_int(a, require_val(a, args, i)); i += 2; continue
    if a == "--query":
        req["query"] = require_val(a, args, i); i += 2; continue
    if a == "--since-ms":
        req["sinceMS"] = parse_int(a, require_val(a, args, i)); i += 2; continue
    if a == "--until-ms":
        req["untilMS"] = parse_int(a, require_val(a, args, i)); i += 2; continue
    if a == "--limit":
        req["limit"] = parse_int(a, require_val(a, args, i)); i += 2; continue
    if a == "--message-id":
        req["messageID"] = parse_int(a, require_val(a, args, i)); i += 2; continue
    if a == "--no-body":
        req["includeBody"] = False; i += 1; continue
    if a.startswith("--"):
        fail(f"Unknown flag: {a}")
    i += 1
if steps:
    req["steps"] = steps
if clicks:
    req["clicks"] = clicks
if files:
    req["files"] = files
json.dump(req, sys.stdout)
PY
then
  cat "$tmp"
  exit 1
fi
seconds=150
# An ask that may stop for the person (handoff, or any profile3 or profile4 read) waits as long as the app does.
seconds=$(python3 -c '
import json, sys
req = json.load(open(sys.argv[1]))
waits = req.get("op") == "handoff" or (req.get("op") == "read" and str(req.get("site", "")).lower() in ("profile3", "profile4"))
wait = min(max(int(req.get("wait", 600)), 10), 1800)
# A read with clicks can stop twice: before them and after.
# The same limit for each wait:/until: step as AgentJob.stepLimit: 45 s, 5 minutes with a file (an upload), or what the caller asked for.
own = int(req.get("stepWait", 0))
limit = min(max(own, 5), 300) if own > 0 else 300 if req.get("files") else 45
slow = sum(1 for c in req.get("clicks", []) if c.startswith(("wait:", "until:")))
# 6 more seconds for each press (scrolling, the mouse on its way there, short pauses, "Take it slow") and 15 more
# for typing letter by letter (Settings, AI on Websites). The same sum as AgentJob.patience.
print((wait * (2 if req.get("clicks") else 1) + 180 if waits else 150) + slow * limit + 6 * (len(req.get("steps", [])) + len(req.get("clicks", []))) + 15 * sum(c.startswith("type:") for c in req.get("clicks", [])))
' "$tmp" 2>/dev/null || echo 150)
if (( many )); then
  reply="$home/replies/$id.json"
  state="$home/replies/$id.state"
  mv "$tmp" "$home/requests/$id.json"
  trap 'rm -f "$tmp" "$reply" "$state" "$home/requests/$id.json"' EXIT
else
  reply="$home/reply.json"
  rm -f "$reply"
  mv "$tmp" "$home/request.json"
fi

n=0
checks=0
while (( n < seconds * 2 )); do
  if [[ -f $reply ]]; then
    got=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("id",""))' "$reply" 2>/dev/null || true)
    if [[ $got == $id ]]; then
      cat "$reply"
      echo
      exit 0
    fi
  fi
  sleep 0.5
  # Waiting in line, paused by the person, or waiting for them (a bot check can come up on any site; the app ends
  # that wait itself after --wait seconds): it isn't counted.
  now=""
  (( many )) && [[ -f $state ]] && now=$(cat "$state" 2>/dev/null || true)
  [[ $now == queued || $now == paused || $now == waiting ]] || n=$(( n + 1 ))
  checks=$(( checks + 1 ))
  if (( many && checks % 20 == 0 )) && ! app_open; then
    fail "Frequency was closed before it answered. Check what was already done before asking again."
  fi
done
fail "Frequency didn't answer. If you haven't restarted since background asks were added, quit Frequency when you can and run scripts/install.sh."
