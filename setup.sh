#!/bin/zsh
# One command from a fresh clone to a working Frequency in /Applications. Safe to run again: it skips what is done.
#   ./setup.sh               check this Mac, install the missing tools, build, install, open
#   ./setup.sh --build-only  the same, but installs and opens nothing
set -euo pipefail
ROOT=${0:A:h}
cd $ROOT
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
export HOMEBREW_NO_ASK=1 # Homebrew asks y/n before it adds a package's dependencies; this script never asks.
# Everything printed here is also kept in build/setup.log.
if [[ -z ${FQ_SETUP_LOGGED:-} ]]; then
  mkdir -p build
  export FQ_SETUP_LOGGED=1
  set +e
  $ROOT/setup.sh "$@" 2>&1 | tee build/setup.log
  exit $pipestatus[1]
fi
stop() { print -r -- ""; print -r -- "STOPPED: $1"; exit 1; }

[[ $(uname -m) == arm64 ]] || stop "Frequency needs a Mac with an Apple chip (M1 or newer)."
xcodebuild -version >/dev/null 2>&1 || stop "Xcode isn't ready. Install Xcode 27 or newer from the App Store (it needs macOS 26.6 or newer) and open it once. If it is installed already, run:
  sudo xcode-select -s /Applications/Xcode.app
  sudo xcodebuild -license accept
Then run ./setup.sh again. (The small 'Command Line Tools' are not enough.)"
XCODE=$(xcodebuild -version | awk 'NR == 1 { print int($2) }')
# Xcode 26 doesn't know some of the macOS 27 names in the code, so the build would only fail later.
(( XCODE >= 27 )) || stop "Xcode $XCODE is too old. Update it to 27 or newer in the App Store, then run ./setup.sh again.
If the App Store doesn't offer it, first update macOS to 26.6 or newer in System Settings → General → Software Update."

xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1 || stop "Xcode hasn't finished setting itself up. Open Xcode once and let it finish, or run:
  sudo xcodebuild -license accept
  sudo xcodebuild -runFirstLaunch
Then run ./setup.sh again."

command -v brew >/dev/null || stop "Homebrew is missing. Install it from https://brew.sh, then run ./setup.sh again."
MISSING=()
for tool in go xcodegen opus rust cmake protobuf mpv ffmpeg yt-dlp; do
  [[ -d /opt/homebrew/opt/$tool ]] || MISSING+=($tool)
done
NEED=2
[[ -f third_party/libsignal/target/release/libsignal_ffi.a ]] || NEED=8
(( $#MISSING )) && (( NEED += 4 ))
FREE=$(df -g $ROOT | awk 'NR == 2 { print $4 }')
(( FREE >= NEED )) || stop "only $FREE GB free on this disk. This needs about $NEED GB."
for tool in $MISSING; do
  print -r -- "installing $tool…"
  brew install --quiet $tool </dev/null || stop "Homebrew couldn't install $tool. Its message is above. Fix that, then run ./setup.sh again."
done

print -r -- "building Frequency (the first time takes 10 to 30 minutes, later about 2)…"
scripts/install.sh "$@" || stop "the build didn't finish. The reason is above and in build/setup.log (Xcode's own full output: build/install.log)."
[[ ${1:-} == --build-only ]] && exit 0
[[ -d /Applications/Frequency.app ]] || stop "the build finished but /Applications/Frequency.app isn't there."
open -a /Applications/Frequency.app
print -r -- ""
print -r -- "Frequency is installed and open. What to do next is in README.md, under \"First start\"."
