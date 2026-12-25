#!/bin/zsh
# Builds the empty Frequency Test app and installs it to /Applications/FrequencyTest.app.
# Never touches /Applications/Frequency.app and never quits Frequency.
set -euo pipefail
ROOT=${0:A:h:h}
cd $ROOT
[[ -x scripts/gen.sh ]] && scripts/gen.sh
xcodebuild -project Frequency.xcodeproj -scheme FrequencyTest -configuration Release -derivedDataPath build/DerivedDataTestApp build 2>&1 | grep -E "error:|BUILD (SUCCEEDED|FAILED)"
if pgrep -f "FrequencyTest.app/Contents/MacOS/FrequencyTest" >/dev/null 2>&1; then
  print -r -- "Frequency Test is open. Installing in place; restart that app yourself when you're ready."
fi
rm -rf /Applications/FrequencyTest.app
ditto build/DerivedDataTestApp/Build/Products/Release/FrequencyTest.app /Applications/FrequencyTest.app
codesign --verify --deep --strict /Applications/FrequencyTest.app && echo "installed /Applications/FrequencyTest.app"
# Only one Frequency Test should exist: remove the build-folder copy so Spotlight can't show a second one.
BUILT=$ROOT/build/DerivedDataTestApp/Build/Products/Release/FrequencyTest.app
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u $BUILT 2>/dev/null || true
rm -rf $BUILT
# Same icon steps as install.sh, so the test app's notifications show its own TEST logo.
touch /Applications/FrequencyTest.app
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/FrequencyTest.app
clang -fobjc-arc -framework AppKit scripts/warm-icon.m -o build/warm-icon 2>/dev/null && build/warm-icon local.frequency.testapp || true
scripts/refresh-dock.sh /Applications/FrequencyTest.app
print -r -- "Frequency.app was not changed."
