---
name: instagram
description: "Instagram: download Instagram Reels, videos, or posts, read post details, and browse Instagram."
activation: per-message
---

Shared procedure: `/.runtime/skills/service-access/SKILL.md`.

Instagram challenges datacenter IPs and often serves Reels HD video as VP9-in-MP4
(`vp09`), which iOS AVFoundation and Safari cannot decode. Run `yt-dlp` on the
user's device with `env.exec` and always verify/transcode to H.264 + AAC MP4 in
the same command.

## Download Reels and videos

Run one combined command (add `--cookies-from-browser chrome` if Instagram asks
for login):

```bash
f=$(yt-dlp -S "vcodec:h264,res,acodec:m4a" --merge-output-format mp4 \
  --print after_move:filepath -o "%(id)s.%(ext)s" "<instagram url>" | tail -n 1)
vc=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$f")
ac=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$f")
out="${f%.*}.mp4"; tmp="${out}.tmp.mp4"
if [ "$vc" != "h264" ] || { [ -n "$ac" ] && [ "$ac" != "aac" ]; }; then
  ffmpeg -y -i "$f" -c:v libx264 -crf 20 -pix_fmt yuv420p -c:a aac -movflags +faststart "$tmp" && mv "$tmp" "$out"
elif [ "${f##*.}" != "mp4" ]; then
  ffmpeg -y -i "$f" -c copy -movflags +faststart "$tmp" && mv "$tmp" "$out"
fi
```

Follow the download delivery rule in `service-access/SKILL.md` (save to
`~/Downloads` or the user's chosen folder when keeping on their device; copy
with `env.copy` when delivering to mobile or IM within that channel's limit;
never split into parts).

## Browse and account actions

Open `https://www.instagram.com` in the Comma in-app browser with the user's
login. Download only content the user has the right to save. Likes, comments,
follows, and DMs are public or permanent; confirm before acting.
