#!/bin/zsh
# Memory actually in use by Frequency: the app, its helpers, and the WebKit pages they own.
# WebKit helpers are handed to launchd when they start, so their parent PID is 1 — matching on
# parent (as this script used to) silently left out every YouTube/Instagram/mail page.
#
# Usage: scripts/measure-ram.sh [AppName] [BundleID]
#   scripts/measure-ram.sh                      → the real Frequency app
#   scripts/measure-ram.sh FrequencyTest local.frequency.testapp
setopt null_glob
APP=${1:-Frequency}
BUNDLE=${2:-local.frequency.app}
total=0
webkit_total=0
freq_webkit_total=0
unattributed=0

mb() { # footprint in MB, falling back to resident size
  local kb
  kb=$(footprint -p "$1" 2>/dev/null | awk '/phys_footprint:/ {v=$2; u=$3; if (u=="MB") v*=1024; else if (u=="GB") v*=1048576; print int(v); exit}')
  [[ -n $kb ]] || kb=$(ps -o rss= -p "$1" 2>/dev/null | xargs)
  print -r -- "${kb:-0}"
}

show() {
  local pid=$1 label=$2 kb
  kb=$(mb "$pid")
  printf "  %-26s %8.1f MB\n" "$label" $((kb/1024.0))
}

typeset -A profileNames
while read -r uuid name; do
  if [[ -n $uuid ]]; then
    lower=${uuid:l}
    profileNames[${lower:0:8}]="$name"
  fi
done < <(FREQ_BUNDLE="$BUNDLE" python3 - <<'PY' 2>/dev/null
import json, os, plistlib
p = os.path.expanduser('~/Library/Preferences/' + os.environ.get('FREQ_BUNDLE', 'local.frequency.app') + '.plist')
try:
    with open(p, 'rb') as f:
        raw = plistlib.load(f).get('ig.profiles')
    for x in json.loads(raw or b'[]'):
        print(x.get('id', ''), x.get('name', ''))
except Exception:
    pass
PY
)

print -r -- "$APP memory ($(date '+%H:%M:%S')):"
for pid in $(ps -ax -o pid=,comm= | awk -v app="$APP" 'index($2, app ".app/Contents/MacOS/" app) == 1 || index($2, app ".app/Contents/Helpers/") == 1 {print $1}'); do
  show "$pid" "$(ps -o comm= -p "$pid" | xargs basename)"
  total=$((total + $(mb "$pid")))
done

# A WebKit helper belongs to Frequency if it has any file open in Frequency's WebKit sandbox
# (data store, cookies, compiled content rules). Helpers from other apps are listed separately.
print -r -- "  WebKit pages (YouTube, Instagram, mail):"
for pid in $(ps -ax -o pid=,comm= | awk '$2 ~ /com.apple.WebKit.(WebContent|GPU|Networking)/ {print $1}'); do
  kb=$(mb "$pid")
  webkit_total=$((webkit_total + kb))
  opened=$(lsof -p "$pid" 2>/dev/null)
  if print -r -- "$opened" | grep -q -m1 "$HOME/Library/WebKit/$BUNDLE"; then
    store=$(print -r -- "$opened" | grep -o -m1 'WebsiteDataStore/[0-9a-fA-F-]\{36\}' | cut -d/ -f2 | tr 'A-Z' 'a-z')
    case $store in
      b7c2a5e8-*) store="YouTube" ;;
      3c1b5b7e-*) store="Local site" ;;
      "") store="Browser" ;;
      *) store=${profileNames[${store:0:8}]:-$store} ;;
    esac
    show "$pid" "$(ps -o comm= -p "$pid" | xargs basename) #$pid $store"
    total=$((total + kb))
    freq_webkit_total=$((freq_webkit_total + kb))
  else
    unattributed=$((unattributed + 1))
  fi
done

printf "  %-26s %8.1f MB\n" "${APP:u} TOTAL" $((total/1024.0))
if (( unattributed )); then
  printf "  %-26s %8.1f MB\n" "other WebKit ($unattributed procs)" $(((webkit_total - freq_webkit_total) / 1024.0))
  print -r -- "  (Those helpers belong to other apps; they are not in Frequency's total.)"
fi
