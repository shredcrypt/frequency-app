#!/bin/zsh
# stage-update.sh <built App.app> [--auto]: parks a new copy next to the running app, for "Restart to Update" (or live auto-apply with --auto).
# The app being used is never touched. Frequency sees the folder change and offers the button; the
# swap happens only after it has closed (App/Support/AppUpdate.swift). Works for Frequency and FrequencyTest.
set -euo pipefail
ROOT=${0:A:h:h}
SRC=${1:A}
AUTO_APPLY=false
if [[ "${2:-}" == "--auto" ]]; then AUTO_APPLY=true; fi
[[ -d $SRC/Contents ]] || { print -r -- "stage-update: no app at $SRC"; exit 1; }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$SRC/Contents/Info.plist" }
ID=$(plist CFBundleIdentifier); BUILD=$(plist CFBundleVersion); VERSION=$(plist CFBundleShortVersionString); EXE=$(plist CFBundleExecutable)
case $ID in
  local.frequency.app) FOLDER=Frequency ;;
  local.frequency.testapp) FOLDER=FrequencyTest ;;
  *) print -r -- "stage-update: $ID is not Frequency"; exit 1 ;;
esac
# .noindex keeps Spotlight from listing the parked copy as a second Frequency.
DIR=~/Library/Application\ Support/$FOLDER/Update.noindex
mkdir -p $DIR
codesign --verify --deep --strict $SRC
# The note goes last, so the app never sees a half-copied app: old note first, then the copy, then the note.
rm -f $DIR/ready.json
rm -rf $DIR/incoming.app $DIR/${SRC:t}
ditto $SRC $DIR/incoming.app
mv $DIR/incoming.app $DIR/${SRC:t}
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u $DIR/${SRC:t} 2>/dev/null || true
SHA=$(shasum -a 256 $DIR/${SRC:t}/Contents/MacOS/$EXE | cut -d' ' -f1)
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
print -r -- "{\"build\": \"$BUILD\", \"version\": \"$VERSION\", \"sha256\": \"$SHA\", \"bundle_id\": \"$ID\", \"staged_at\": \"$NOW\", \"repo\": \"$ROOT\", \"auto_apply\": $AUTO_APPLY}" > $DIR/ready.json.tmp
mv $DIR/ready.json.tmp $DIR/ready.json
print -r -- "parked $ID version $VERSION (build $BUILD) auto_apply=$AUTO_APPLY"
