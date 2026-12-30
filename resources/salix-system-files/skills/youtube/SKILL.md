---
name: youtube
description: "YouTube: search videos and channels, read metadata, playlists, and comments, get transcripts or subtitles, and download videos."
activation: per-message
---

Shared procedure: `/.runtime/skills/service-access/SKILL.md`.

## Public discovery without OAuth

Start with public search in an allowed browser. Try local aliases.
Search local category terms without the brand. Check Shorts and regular
videos separately. Even if the title omits the name, open relevant videos
with many views. Expand the description. Verify the official domain, app ID
or other identifying evidence. Record the video ID, publication date,
visible counts and observation time. At a sign-in or verification prompt,
stop that check. Report the coverage gap.

`web.http_request` caps responses at 256 KiB. A successful response can omit
results or the description. Use these endpoints only for known IDs. A channel
feed can omit older videos that have gained views recently.

- `https://www.youtube.com/oembed?url=<video-url>&format=json` (title, author,
  thumbnail).
- `https://www.youtube.com/feeds/videos.xml?channel_id=<UC...>` (latest
  uploads, XML).

## Data API

If available, use the Composio `youtube` toolkit (Google OAuth) for
additional results. It supports search (`YOUTUBE_SEARCH_YOU_TUBE`), video and
channel details, playlists (`YOUTUBE_CREATE_PLAYLIST`), comments, caption
lists and uploads.

By default, `search.list` has a [separate daily quota](https://developers.google.com/youtube/data/determine_quota_cost)
of 100 calls per project. Each page uses one call. The quota resets at
midnight Pacific time. Users of the same managed OAuth project share
this quota. Avoid duplicate searches.

## Downloads and transcripts

Run `yt-dlp` with `env.exec` on the user's device. YouTube asks datacenter IPs
to sign in, so do not run it on Salix servers.
- Transcript: `yt-dlp --skip-download --write-auto-subs --sub-langs "zh.*,en.*" --sub-format vtt <url>`.
- Video: `yt-dlp -S "vcodec:h264,res,acodec:m4a" --merge-output-format mp4 -o "%(title)s.%(ext)s" <url>`
  (H.264 and AAC, so it plays on any device; YouTube offers H.264 up to 1080p).
  Add `--cookies-from-browser chrome` for age-restricted or members-only videos.
Install `yt-dlp` if missing (`brew install yt-dlp` on macOS,
`winget install yt-dlp.yt-dlp` on Windows). Follow the download delivery rule
in `service-access/SKILL.md` (save to `~/Downloads` or the user's chosen folder
when keeping on their device; copy with `env.copy` when delivering to another
device or IM within that channel's limit; never split into parts).

## Web

For account actions that the API does not cover, use the Comma in-app browser
on youtube.com with the user's login.

Uploading, deleting, commenting, and privacy changes are public or permanent.
Confirm them first. Download only content the user has the right to save.
