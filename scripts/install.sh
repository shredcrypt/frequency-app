#!/bin/zsh
# Builds Frequency and installs it to /Applications (one stable copy for macOS privacy permissions).
# --build-only: build and check it, install nothing. The app stays in build/DerivedData/Build/Products/Release.
set -euo pipefail
ROOT=${0:A:h:h}
cd $ROOT
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
# One build at a time: two at once break each other. The lock goes away with this script.
mkdir -p build; : >> build/install.lock
zmodload zsh/system
zsystem flock build/install.lock
# FQ_QUIET_BUILD=1: Frequency itself builds because of this note (App/Support/AppUpdate.swift).
NOTE="$ROOT/.frequency-rebuild-needed"
if [[ ${FQ_QUIET_BUILD:-} == 1 && ! -e $NOTE ]]; then print -r -- "already built by another install"; exit 0; fi
NOTE_DATE=$(stat -f %Fm "$NOTE" 2>/dev/null || true)
# Always rebuild the Go engine and regenerate the Xcode project so core/ and new Swift files are included.
[[ -x scripts/build-core.sh ]] && scripts/build-core.sh
[[ -x scripts/gen.sh ]] && scripts/gen.sh
# New build number every install: macOS caches the app icon (Dock, notifications) per build number.
BUILD=$(date +%Y%m%d%H%M)
# Notification Center only refreshes its saved copy of an app (icon, location) when the visible
# version changes, so every install gets a new one (e.g. 1.261117.2214).
VERSION=1.$(date +%y%m%d).$(date +%H%M)
# With your own Apple Development certificate (Xcode → Settings → Apple Accounts, a free account is enough) macOS
# recognises every new build as the same app. Without one it is signed on this Mac only, and macOS asks again
# for the Keychain and Full Disk Access after each update.
# FQ_SIGN_IDENTITY=- signs on this Mac only, whatever Xcode has.
IDENTITY=${FQ_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development/ { print $2; exit }' || true)}
[[ ${IDENTITY:=-} == - ]] && print -r -- "signing: on this Mac only" || print -r -- "signing: your Apple Development certificate"
LOG=build/install.log
if ! xcodebuild -project Frequency.xcodeproj -scheme Frequency -configuration Release -derivedDataPath build/DerivedData CODE_SIGN_IDENTITY="$IDENTITY" MARKETING_VERSION=$VERSION CURRENT_PROJECT_VERSION=$BUILD build > $LOG 2>&1; then
  grep -E "error:|BUILD FAILED" $LOG | sort -u | head -20
  print -r -- "The build failed. Everything it said is in $ROOT/$LOG"
  exit 1
fi
print -r -- "BUILD SUCCEEDED"
if [[ ${1:-} == --build-only ]]; then
  codesign --verify --deep --strict build/DerivedData/Build/Products/Release/Frequency.app
  print -r -- "built and checked, not installed: $ROOT/build/DerivedData/Build/Products/Release/Frequency.app"
  exit 0
fi
# A note written while this was building asks for another build: leave that one.
[[ "$(stat -f %Fm "$NOTE" 2>/dev/null || true)" == "$NOTE_DATE" ]] && rm -f "$NOTE"
# Deleting or replacing /Applications/Frequency.app while it is open unmaps the app the person
# is using. Pages go blank and it can crash. Leave the running copy completely alone.
# Looks at the program itself, not at command lines: a shell that only mentions the app isn't the app
# (that made an install miss its turn on 17 Dec 2026). awk reads the whole list on purpose: `grep -q` stops
# early, and with pipefail that counts as "not found", so the app was replaced while it was open.
if [[ ${FQ_QUIET_BUILD:-} == 1 ]] || ps -axo comm= | awk '$0 == "/Applications/Frequency.app/Contents/MacOS/Frequency" { found = 1 } END { exit !found }'; then
  # Park it instead: Frequency shows "Restart to Update", swaps itself once closed, and checks the
  # new copy after it opens again (App/Support/AppUpdate.swift). Quitting normally installs it too.
  clang -fobjc-arc -framework AppKit scripts/warm-icon.m -o build/warm-icon 2>/dev/null || true
  scripts/stage-update.sh build/DerivedData/Build/Products/Release/Frequency.app
  rm -rf build/DerivedData/Build/Products/*/Frequency.app
  print -r -- "Frequency is open, so it was NOT replaced. It now shows a Restart to Update card for this build."
  exit 0
fi
# Installed directly: any copy parked for Restart to Update is older than this one.
rm -rf ~/Library/Application\ Support/Frequency/Update.noindex/{ready.json,Frequency.app}
rm -rf /Applications/Frequency.app
ditto build/DerivedData/Build/Products/Release/Frequency.app /Applications/Frequency.app
codesign --verify --deep --strict /Applications/Frequency.app && echo "installed /Applications/Frequency.app"
# Refresh macOS's icon cache for the new build (Dock / ⌘Tab / Finder).
touch /Applications/Frequency.app
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Frequency.app
# Only one Frequency should exist: remove build-folder copies so Spotlight/Dock can't launch a stale one.
rm -rf build/DerivedData/Build/Products/*/Frequency.app
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u build/DerivedData/Build/Products/Debug/Frequency.app 2>/dev/null || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u build/DerivedData/Build/Products/Release/Frequency.app 2>/dev/null || true
# Spotlight must know the app too (Notification Center finds the app's icon through it).
mdimport /Applications/Frequency.app 2>/dev/null || true
# Build the icon in macOS's icon store (Notification Center never builds it itself → blank icon).
clang -fobjc-arc -framework AppKit scripts/warm-icon.m -o build/warm-icon 2>/dev/null && build/warm-icon local.frequency.app || true
# Make Notification Center pick up the current icon (it restarts itself instantly).
killall usernoted NotificationCenter 2>/dev/null || true
scripts/refresh-dock.sh /Applications/Frequency.app
