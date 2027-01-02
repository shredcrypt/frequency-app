#!/bin/zsh
# copy-samples.sh <folder>: makes one small real file of every kind a message can hold, for `--check-copy`.
set -euo pipefail
D=$1; mkdir -p $D; cd $D
Q=(-hide_banner -loglevel error -y)
ffmpeg $Q -f lavfi -i "testsrc2=size=800x600:rate=1" -frames:v 1 photo.png
ffmpeg $Q -i photo.png -q:v 3 photo.jpg
sips -s format heic photo.png --out photo.heic >/dev/null
cwebp -quiet -resize 320 240 photo.png -o sticker.webp
ffmpeg $Q -f lavfi -i "testsrc2=size=240x180:rate=8" -t 1 fun.gif
ffmpeg $Q -f lavfi -i "testsrc2=size=320x240:rate=15" -t 1 -pix_fmt yuv420p clip.mp4
ffmpeg $Q -f lavfi -i "sine=frequency=440" -t 2 -c:a aac voice.m4a
cupsfilter -m application/pdf -i text/plain =(print "One page") > paper.pdf 2>/dev/null
ls -l $D
