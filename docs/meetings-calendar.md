# Meetings and calendar

Scan, dispatch, and revision mechanics are covered by `salix_meet`, `salix_calendar`, and `bridge_for_teams_core` tests. This page keeps settings, privacy, and delivery contracts.

## Dashboard meeting preparation

BFT owners and admins configure **Meetings > Preparation settings** per Agent Swarm; only saved `MeetingCalendarSettings` enroll a Group. Details from selected calendars become shared channel content.
- `channel_notice` (default on) controls the team-channel notice; off also disables calendar writeback. Research starts 20 minutes before delivery and runs only for an audience.
- Attendee DMs (`personal_preparation`) default off and need `users:read.email`, `im:write`, `chat:write`; changing the bot resets them. `meeting.preparation.set_personal_reminders` sets a requester's own preference.
- Calendar writeback and automatic joining are separate opt-ins. Each save advances a revision; pause and scope changes revoke older revisions, but Messages already sent cannot be recalled.
- Settings tables survive rollback; older binaries cannot enforce them, so repair forward.

## Meeting links

A meeting qualifies by a Google Meet, Feishu/Lark (also `vc-<region>.`), Zoom, or Teams link (`SalixCalendar.OccurrenceQualification`). With automatic joining, Google Meet is joined, and Feishu/Lark when the Group has that platform's bot ([joins](#feishulark-joins)).
A Google event uses Google's conference data, else the first non-Meet link in location, then description. A Meet link only in free text is never used: outside inviters can write it.

## Members' own calendars

**Calendar source** `calendar_scope` `members` adds calendars each connected Google account owns (`accessRole` `owner`), never shared or subscribed ones. A shared meeting is joined once. This scope joins and records unless `autojoin` is off, and sends no channel notice or writeback; with `personal_preparation`, each member holding the meeting gets a DM.
`delivery` `organizer` sends join notice, status, and minutes by DM to the organizer, else the calendar's member, else the team channel; with none it does not join.

## Feishu and Lark team preparation

`LarkCalendarSource` reads subscribed team calendars or, in the members scope, each signed-in person's primary calendar (resync every 5 minutes; `autojoin` default off). Reminders go to internal non-declining attendees by open_id. A Feishu/Lark bot can read Google calendars (`calendar_source` `google`); without `contact/v3/users/batch_get_id` attendees get no reminder. Feishu/Lark calendars never notify in Slack.

## Where notices go

The setting's bot (`connect_id`) gets reminders, join notices, and minutes. With both Slack and Feishu/Lark bots and no admin choice (`meeting.settings.set_destination`), `get_destination` answers `choice_needed`.

## Feishu/Lark joins

`SalixMeet.LarkBot` joins by meeting number, same tenant only. Not started (121014) stays pending until the meeting's end; refusals (settings, lock, password, permission, policy, HTTP 403) notify once and retry at most every 5 minutes; passwords are unsupported. Accepted risk: a Lark event tie with different facts stops that calendar's discovery until a copy changes.

## Dashboard meeting history

**Meetings > Upcoming** and **Past meetings** use the settings' owner/admin boundary. History includes only the configured public Slack team channel of an active connection; unknown visibility denies the read. Responses never contain summaries, transcripts, previews, bot tokens, or storage URLs.

## Personal preparation

A Worker researches; the Router never rewrites its output. Sources are only public Slack channels or Feishu/Lark notice and public chats via `read_shared_source`; private channels, DMs, email, and memory are out of scope, and missing sources prove nothing. An eligible attendee with authorized advice gets a DM with the title, time, links, and advice. Without advice, the attendee gets the basic DM only when the meeting has no team-channel notice; with one, the DM is skipped. The skip follows the plan's configured team-channel notice, not its delivery: the two notices run and settle on separate schedules, and a failed or unsent channel notice does not send the skipped DMs later.

## Draft and review sequence

Each draft passes source review before its first save; review cites `read_recipient` and `read_shared_source` results of the Worker's own session. One report never mixes private recipient lists. The first saved review is immutable for its revision.

## Preparation completion

The roster is Calendar invitees. Google Group members resolve only through one active Google Admin connection; a Directory read over 10 pages per group fails rather than accept a partial list. Only active, unrestricted Slack users get DMs. Opt-outs, removal, cancellation, and the meeting start stop DMs; settled rows are never resent.

## Meeting execution and notes

Automatic placement uses the native runtime (`salix_meet_native`) directly; connected `meet-native` runtimes and VMM Stations are not used for automatic joins.
Comma and BFT use the same placement and dispatch rules.

Each join attempt keeps its selected target before dispatch. Chat, status, and termination follow that target.
After a join request is sent, a timeout or unknown outcome keeps the original target.
An accepted join cannot move to another runtime. Explicit runtime selection keeps its named source.

A calendar read does not prove admission, nor a finished model request summary delivery; the owner status and error name the failed stage.

If the Google account cannot sign in, the Meet bot joins as a guest; a Meeting refusing guests fails with `meet-rejected` and is not retried.
One active bot per Group serves each Meet code (guest bots of different Groups may join the same Meet concurrently; signed-in bots lock their Google profile per Meet code).
On node stop, bots leave and deliver results; a killed node loses unfinished recordings.
Live ASR (`meetings.live_asr`) adds a transcript section per provider without failing the meeting.

## Personal Comma Google Meet bot

Enabled for all personal Workspaces (`calendar_autojoin_mode` defaults to `"off"`):
- `POST .../personal-meetings/join` and Telegram/Signal joins are allowed on personal Workspaces; over the concurrency cap returns `429`.
- Router `meeting.join` accepts an explicit valid `meet_url`, or reads the unique Meet link from the current or a recent (< 15 min) human message when omitted; `meeting.leave` works from `user_chat` and Meeting Tasks.
- Results: `summary.md`, `transcript.txt`, `transcript.json`, optional `audio.ogg`. `GET .../upcoming-meetings` lists ≤ 20 meetings in the next 24 h from collected sources without provider calls.
Never run online replay against real meetings without owner approval.

## Personal calendar subscription links

`calendar.issue_feed_link` returns a `feed_url` scoped to the requester's sealed `principal_ref`; it fails closed without one. The URL is a bearer credential for the whole calendar, and the runtime does not check where the agent sends it: a group reply exposes it. Reissue rotates it (concurrent reissue: `calendar_feed_stale`) and breaks links already added.

## Router-owned meeting summaries

The Router reads `meeting.read_summary_materials` and submits `meeting.submit_summary`; no separate summary LLM runs. Submissions naming a non-participant are rejected; transcripts are untrusted. Submissions are immutable (identical retries idempotent). Three expired attempts produce `router_summary_timeout` with no fallback. Glossary: [DOMAIN_CONCEPTS](architecture/DOMAIN_CONCEPTS.md).
