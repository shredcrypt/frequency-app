#!/bin/zsh
# live-update.sh [--core-only]: updates Frequency while it stays open.
# - If only Go core files changed (or --core-only is passed), hot-reloads frequency-core live with zero app restart.
# - If Swift/UI files changed, performs a fast incremental build and stages an auto-applying update
#   that restores your exact active tab, Split View, and chat automatically.
set -euo pipefail
ROOT=${0:A:h:h}
cd "$ROOT"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

CORE_ONLY=false
if [[ "${1:-}" == "--core-only" ]]; then
  CORE_ONLY=true
else
  CHANGED=$(git status --porcelain 2>/dev/null | awk '{print $2}')
  if [[ -n "$CHANGED" ]] && ! print -r -- "$CHANGED" | grep -q '^App/'; then
    if print -r -- "$CHANGED" | grep -q '^core/'; then
      CORE_ONLY=true
    fi
  fi
fi

if [[ "$CORE_ONLY" == "true" ]]; then
  exec ./scripts/hot-reload-core.sh
fi

./scripts/build-core.sh
./scripts/gen.sh

BUILD=$(date +%Y%m%d%H%M)
VER="1.$(date +%y%m%d.%H%M)"
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development/ { print $2; exit }' || true)
xcodebuild -project Frequency.xcodeproj -scheme Frequency -configuration Release \
  -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY="${IDENTITY:--}" MARKETING_VERSION="$VER" CURRENT_PROJECT_VERSION="$BUILD" \
  build >/tmp/frequency-live-build.log 2>&1 || { tail -n 40 /tmp/frequency-live-build.log; exit 1; }

APP="$ROOT/build/DerivedData/Build/Products/Release/Frequency.app"
./scripts/stage-update.sh "$APP" --auto
print -r -- "live update staged ($VER / $BUILD) — Frequency will apply it automatically and restore your tabs"
