#!/bin/zsh
# Real download check for Frequency's YouTube downloader.
# Uses the same yt-dlp arguments (format strings, output template, ffmpeg) the app uses,
# on a short public video, then throws the files away. Prints what actually happened,
# including the resolution/codec ffprobe finds in the saved file.
#
# Usage: scripts/verify-youtube.sh [video-url]
set -u

YTDLP=/opt/homebrew/bin/yt-dlp
[[ -x $YTDLP ]] || YTDLP=$(command -v yt-dlp 2>/dev/null || true)
if [[ -z ${YTDLP:-} || ! -x $YTDLP ]]; then
  print -r -- "yt-dlp is not installed (looked in /opt/homebrew/bin and PATH)"
  exit 1
fi

FF=""
for d in /opt/homebrew/bin /usr/local/bin /usr/bin; do
  [[ -x $d/ffmpeg ]] && FF=$d && break
done

VER=$("$YTDLP" --version 2>&1 | head -1)
URL=${1:-https://www.youtube.com/watch?v=jNQXAC9IVRw}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/frequency-yt.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

print -r -- "yt-dlp: $YTDLP ($VER)"
print -r -- "ffmpeg folder: ${FF:-not found (audio conversion needs it)}"
print -r -- "video: $URL"
# YouTube changed its player in Nov 2026; yt-dlp 2026.10.26 then offers only 240p.
# Fixed upstream in stable 2026.11.23: https://github.com/yt-dlp/yt-dlp/issues/18123
if [[ $VER < "2026.11.23" ]]; then
  print -r -- "NOTE: this yt-dlp is older than the YouTube player fix. Run: brew upgrade yt-dlp"
fi
print -r -- ""

common=(--no-playlist --newline --progress --no-quiet --no-mtime --print after_move:filepath)
[[ -n $FF ]] && common+=(--ffmpeg-location "$FF")
out="$TMP/%(title).200B [%(id)s].%(ext)s"
fail=0
quality=""

probe() { # file, "video" or "audio"
  [[ -x "$FF/ffprobe" ]] || return
  if [[ $2 == video ]]; then
    "$FF/ffprobe" -v error -select_streams v:0 \
      -show_entries stream=codec_name,width,height -of csv=p=0 "$1" 2>/dev/null | head -1
  else
    "$FF/ffprobe" -v error -select_streams a:0 \
      -show_entries stream=codec_name -of csv=p=0 "$1" 2>/dev/null | head -1
  fi
}

print -r -- "1) Video, MP4 up to 720p (H.264 preferred)"
if "$YTDLP" "$URL" "${common[@]}" -o "$out" \
    -f 'bv*[vcodec^=avc1][height<=720]+ba[acodec^=mp4a]/b[ext=mp4]/bv*[height<=720]+ba/b' \
    --merge-output-format mp4 > "$TMP/video.log" 2>&1; then
  files=("$TMP"/*.mp4(N))
  if (( ${#files} )); then
    info=$(probe "${files[1]}" video)
    print -r -- "   file: ${files[1]:t}  ($(du -h "${files[1]}" | awk '{print $1}'))  stream: ${info:-unknown}"
    quality=$info
    if [[ -n $info && $info != *,* ]]; then
      height=${info##*,}
      if (( height < 700 )); then
        if [[ $VER < "2026.11.23" ]]; then
          print -r -- "   WARNING: only ${height}p came back. Upgrade yt-dlp: brew upgrade yt-dlp"
        else
          print -r -- "   NOTE: only ${height}p came back. This video may not offer a higher format; check with 'yt-dlp -F $URL' in your Terminal."
        fi
      fi
    fi
  else
    print -r -- "   yt-dlp said it worked, but no .mp4 is in the folder"
    fail=1
  fi
else
  print -r -- "   yt-dlp failed (last lines):"
  tail -8 "$TMP/video.log" | sed 's/^/     /'
  fail=1
fi
print -r -- ""

print -r -- "2) Audio, MP3 (ffmpeg conversion)"
rm -f "$TMP"/*.mp4(N)
if "$YTDLP" "$URL" "${common[@]}" -o "$out" -x --audio-format mp3 --audio-quality 0 > "$TMP/audio.log" 2>&1; then
  files=("$TMP"/*.mp3(N))
  if (( ${#files} )); then
    info=$(probe "${files[1]}" audio)
    print -r -- "   file: ${files[1]:t}  ($(du -h "${files[1]}" | awk '{print $1}'))  stream: ${info:-unknown}"
    [[ $info == mp3 ]] || fail=1
  else
    print -r -- "   yt-dlp said it worked, but no .mp3 is in the folder"
    fail=1
  fi
else
  print -r -- "   yt-dlp failed (last lines):"
  tail -8 "$TMP/audio.log" | sed 's/^/     /'
  fail=1
fi

print -r -- ""
(( fail )) && print -r -- "RESULT: at least one download did not work" || print -r -- "RESULT: both downloads worked"
exit $fail
