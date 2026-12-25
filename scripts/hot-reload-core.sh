#!/bin/zsh
# hot-reload-core.sh: rebuilds only frequency-core and hot-reloads it inside the running Frequency
# without closing or restarting the app (zero window blink, all tabs stay open).
set -euo pipefail
ROOT=${0:A:h:h}
cd "$ROOT"

./scripts/build-core.sh
BIN="$ROOT/build/frequency-core"
[[ -x "$BIN" ]] || { print -r -- "hot-reload-core: missing $BIN"; exit 1; }

ID="local.frequency.app"
DIR=~/Library/Application\ Support/Frequency/Update.noindex
mkdir -p "$DIR"

cp -f "$BIN" "$DIR/frequency-core.new.tmp"
chmod +x "$DIR/frequency-core.new.tmp"
mv -f "$DIR/frequency-core.new.tmp" "$DIR/frequency-core.new"

SHA=$(shasum -a 256 "$DIR/frequency-core.new" | cut -d' ' -f1)
BUILD=$(date +%Y%m%d%H%M%S)
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
print -r -- "{\"build\": \"$BUILD\", \"sha256\": \"$SHA\", \"bundle_id\": \"$ID\", \"staged_at\": \"$NOW\"}" > "$DIR/core-ready.json.tmp"
mv -f "$DIR/core-ready.json.tmp" "$DIR/core-ready.json"
print -r -- "hot-reloaded frequency-core live (build $BUILD) — no app restart needed"
