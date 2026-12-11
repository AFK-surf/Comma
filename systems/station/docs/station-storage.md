# Station storage and change notifications

- **One place for every message.** Everything said in a conversation (Slack, Comma's page, an agent) is one appended entry in its thread's log; an edit is a new entry and nothing is taken back (no delete; Slack deletes are ignored). Clients read "entries after n" and keep what they read.
- **No polling inside Comma.** Stations and still.fail cloud push changes; the client core refetches nothing on a timer. Station timers only sample what cannot notify (host load, quotas while someone looks) or run deadlines and backoff.

Session = one agent runtime conversation; Thread = a place people talk (Slack thread or Comma chat); Message = something said in a thread.

## Tables (station.db)

[Schema](../src/store/schema.ts). Thread IDs never repeat; entry numbers are gapless and taken in the same transaction as the write. Viewer-supplied Slack identities are unverified. A mismatched schema version refuses startup.

### Writing

A Slack message is recorded and delivered to every session of the thread before Slack is acked; duplicates `(thread, ts)` are ignored. Joining mid-thread records earlier replies without deliveries. Agent posts are recorded (`author_kind = agent`) and never delivered to other sessions. `-stop` stops each session it reaches. Slack edits append `edit` entries.

### Reading

- `GET /threads[?session=…]`, `GET /threads/:id`: threads with sessions, people, `last`, `lastMessage`, read position, unread count (`runsOn` for Tasks on another station, [tasks.md](tasks.md)).
- `GET /threads/:id/entries?after=n` | `?before=n&limit=` | `?from=a&to=b` → `{ last, entries }`.
- `PUT /threads/:id/read {n}` (forward only); `POST /threads/:id/messages {text, attachments, quotes, client?}` → `{ n }` (attachments must be uploaded via `POST /uploads` or already in a session's upload directory).
- `PUT /threads/:id/status {status}` (`done`, `cancelled`, `in_progress`); `POST /threads {session, title?}`; `POST /threads/:id/sessions {session}`; `POST /sessions` → `{ key, thread }` (`clientKey` echoed).
- Transcripts only via `/events?live=<key>&from=<n>&last=<m>`.
- `GET /chats[?archived=1]`; `PUT|DELETE /me/slack/:user` (unchecked self-claim); `GET /sessions[/:key]`.

### The sidebar

One item per shown agent with its internal chat (shape: `chats` in [`src/read/views.ts`](../src/read/views.ts)), built per viewer. Slack threads are not chats. `GET /events` sends `chat` and `chat-removed`.

### Housekeeping

`POST|DELETE /sessions/:key/archive` and `/threads/:id/archive` hide and show; hourly auto-archive after `autoArchiveDays` (config.json). `DELETE /sessions/:key` deletes its rows, orphaned threads, workspace, and transcript copy, but never the runtime's own transcript in the profile's home (it may be a person's).

## Append-only threads

Entries change only by disappearing with their whole thread (`thread-removed`). Archived threads move to `<data>/archive/threads/<id>.jsonl.zst` and transcripts to `<data>/archive/transcripts/<session>.jsonl.zst`; reads go through the same API, and new activity loads them back.

### In the client core

Merging lives in `client/core-ts/src/entries.ts`. Kept entries use 256-entry chunks (`thread/<station>/<thread>/<chunk>`, `transcript/<station>/<session>/<chunk>`), evicted least-recently-opened past 50 MB, and dropped for unreachable stations, at sign-out, and on `thread-removed`/`session-removed`.

## Notifications

### Station → clients: `GET /events`

| event | data |
| --- | --- |
| `session` | the session summary (row, state warm/cold/running, last turn, creator, participants) |
| `session-removed` | `{ key }` |
| `thread` | `{ id, entries: [appended entries, contiguous] }` |
| `thread-removed` | `{ id }`: it went with every entry (a deleted session took it along) |
| `read` | `{ viewer, thread, n }` (only to that viewer) |
| `chat` | an item of the viewer's sidebar, new or changed (only to that viewer) |
| `chat-removed` | `{ id }`: an item gone from the viewer's sidebar |
| `overview` | the whole overview, with the viewer and their Slack users (`slackUsers`), when any of it changes |
| `host` | host info, sampled **only while some client asks for it** (`/events?host=1`) and sent when it changed |
| `live` | a watched session's transcript entries (`?live=<key>`) |

### still.fail cloud → devices: `GET /v1/events` (WebSocket)

Auth via subprotocols `["ember-events", "ember-token." + accessToken]` (no query strings; 401 before upgrade; checked at connect only). Text `ping` gets `pong`. Nothing is replayed; refetch after reconnect.

| event | when | to |
| --- | --- | --- |
| `{"type":"workspaces"}` | the account's workspace list or its invitations changed (a workspace created, renamed, deleted, joined or left, a role, member or station counts, or an invitation to it arrived, went or had its inviter renamed) | that account |
| `{"type":"workspace","id"}` | the workspace view changed: members, roles, stations, names, invitations (the managers' list) | its members, and a member who just left or was removed |

### Station control channel: `GET /v1/stations/connect` (WebSocket)

`src/cloud/presence.ts`. Auth headers per prefix (`stillfail`, then `ember`): `x-<prefix>-station`, `x-<prefix>-ts` (within 5 minutes), `x-<prefix>-signature` (Ed25519 over `<prefix>-station-connect-v1:<origin>:<station>:<ts>`), `x-<prefix>-version`; not enrolled → 404 (retry every 10 minutes). The cloud sends `state` (`workspace`, `workspace_name`, `name`, `grant_keys`, 31 days of `revocations` `{kind: "sub"|"sid", id, at}`) and `revoke`. Close codes: 4000 replaced, 4004 removed, 4008 silent. `ping` every 30 s; reconnect backoff 1 s doubling to a minute. Stations work without this socket. Comma's control plane: [cloud.md](cloud.md).

### The client core

One `/events` stream per station and one `/v1/events` socket per account; a write returns only after the topics it touches are current.
