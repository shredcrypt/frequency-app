#!/bin/zsh
# refresh-dock.sh <App.app>: the Dock keeps old logos in memory AND in its own cache file, so a restart alone
# still shows the old one. Clear that file (the Dock rebuilds it), then restart the Dock.
# Only when that app's logo really changed, because the restart makes the Dock blink.
APP=$1; SEEN=${0:A:h:h}/build/dock-logo-${APP:t:r}
LOGO=$(cat $APP/Contents/Resources/{Assets.car,AppIcon*.icns} | md5 -q)
[[ "$LOGO" == "$(cat $SEEN 2>/dev/null)" ]] && exit 0
mkdir -p ${SEEN:h}; print -r -- "$LOGO" > $SEEN
rm -f "$(getconf DARWIN_USER_CACHE_DIR)com.apple.dock.iconcache"
killall Dock 2>/dev/null && echo "Dock restarted to show the new logo"
exit 0
