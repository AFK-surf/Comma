---
name: douyin
description: "抖音 Douyin: download Douyin videos, read video details, and browse or search Douyin content."
activation: per-message
---

Shared procedure: `/.runtime/skills/service-access/SKILL.md`.

Douyin has no public agent API, and it shows slider challenges to datacenter
browsers. Work on the user's Mac.

## Download

Run `yt-dlp` with `env.exec` on the user's device:
`yt-dlp -S "vcodec:h264,res,acodec:m4a" --merge-output-format mp4 --cookies-from-browser chrome -o "%(title)s.%(ext)s" "<douyin url>"`
(H.264 and AAC in MP4 so the video plays on iPhone and Safari; verify with
`ffprobe` and remux/transcode per `service-access/SKILL.md` if needed).
- Douyin needs fresh cookies, even without login. If yt-dlp reports
  "Fresh cookies are needed", ask the user to open douyin.com in Chrome once,
  then retry.
- Share links (`v.douyin.com/...`) work; yt-dlp follows the redirect.
- `yt-dlp -J <url>` returns metadata (title, author, counts) without a
  download.
Follow the download delivery rule in `service-access/SKILL.md` (save to
`~/Downloads` or the user's chosen folder when keeping on their device; copy
with `env.copy` when delivering to another device or IM within that channel's
limit; never split into parts).

## Browse and search

Open `https://www.douyin.com` or `https://www.douyin.com/search/<q>` in the
Comma in-app browser. The user logs in with the Douyin app QR code if the
page asks.

Download only content the user has the right to save. Comments, likes, and
follows are public. Confirm them first. Shop purchases are done by the user.
