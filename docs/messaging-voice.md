# Messaging and voice

Polling, batching, retries, and call state are tested in `comma_web` and `salix_voice`. This page keeps setup, external protocols, and security limits. [IM rules](tools-integrations.md#im-providers).

## Comma iMessage

Two transports: Willow Mac relay (BlueBubbles; text and images, private chats only) and [Photon shared lines](#photon-shared-lines) (also files, typing, and opt-in group replies (for dedicated-line projects; shared-pool lines are direct-only on Photon); phone lines may fall back to SMS). Settings › Channels shows iMessage only with Photon configured. Sends need the binding's exact sender and chat.
The relay sends once: no ack returns `imessage_delivery_unknown`, `retryable=false`; an ack is not Apple delivery. Three failed passes pause a process until restart.

### Photon shared lines

Configure `COMMA_PHOTON_ENABLED`, `COMMA_PHOTON_PROJECT_ID` (`pho_prj_…`, [Photon v2 Beta](https://app.beta.photon.codes)), `COMMA_PHOTON_API_KEY` (`pho_sk_`), `COMMA_PHOTON_WEBHOOK_SECRET`, and register the webhook for `message.received` and `message.failed`. One Photon project serves one Comma deployment.
Binding: dedicated projects take `transport=photon`; shared ones need a phone or email `handle` (else `imessage_handle_required`). The person sends the code or `bridgebot connect <code>` to the line; only then is the binding active.

`POST /v1/comma/integrations/imessage/photon/webhook` verifies [Standard Webhooks](https://www.standardwebhooks.com/) (HMAC-SHA256, timestamp within 5 min) or returns 401. For `message.received`, the body grants nothing; the receiver merges API-listed and verified pushed messages by ID, prefers listed copies, and still processes pushes if listing fails. For `message.failed`, the verified body logs failures and updates the per-Space delivery guard. Messages first listed after the 2-minute overlap are not received.
Sends: 408/502/503/504 retry under one idempotency key (3 requests, 20 s); 4xx returns `imessage_send_rejected` (`not_sent`); no ID returns `imessage_delivery_unknown` with a 24 h `resend_token`. `imessage.send_file` ≤ 100 MiB (`imessage_file_too_large`). Only 409 `SPACE_NOT_SENDABLE` (unsupported Space replies) or 422 `MESSAGE_TYPE_UNSUPPORTED` on a reply allows one plain resend; non-iMessage (SMS/RCS) targets omit `parentMessageId`; reactions then return `imessage_reaction_unsupported`. Messages within 2 s form one Router input.
Per-Space delivery guard (shared Redis, fail-open when unavailable): counts verified `message.failed` events with non-blank `message_id`, valid `createdAt`, non-auxiliary content type, and status `500..599`, `429`, or a delivery failure code. Three distinct failures in 2 h pause content sends (text, image, file, reaction; typing excluded) for 30 m (`imessage_delivery_paused`, `not_sent`). Failures during cooldown do not escalate. After expiry, sends resume; a qualifying failure created at or after expiry within 6 h escalates (`30 m -> 2 h -> 6 h`), while one processed >6 h after expiry resets to tier 0. Failures created before the last inbound, before expiry, or >2 h old are ignored. Unanswered sends cap at 20/h per Space (`imessage_outbound_rate_limited`, `not_sent`), reserved before upload and revalidated before dispatch/downgrade. Only unshared creators release slots on upload failure or `not_sent`; accepted, unknown, and same-key retries keep one slot. New verified non-self inbound text/attachment messages clear both guards, deduped by watermark timestamp and latest-millisecond Photon IDs (up to 600, one receiver pass).

Group replies (`COMMA_PHOTON_GROUP_REPLIES=true` or `comma.photon.group_replies: true`, default `false`): only bound non-guest users with a live paid personal subscription (`BillingCore.HostedModels.resolve/1`) trigger replies, and only on a Photon XML `<mention>` of the bot's `receivedBy.id` (plain text and `&lt;mention&gt;` never trigger), a reply to Comma's own message, or a reply inside a thread whose root message mentions Comma in the same Space. Each trigger runs a stateless in-memory bounded loop (`SalixAgent.BoundedToolLoop`, 4 steps, 4 calls/step) with public `web_search` and `web_read_pages`, read-only access to the requester's Router `/memory` (`memory_search`, `memory_get`, and `/memory/semantic/user.md` ≤ 4 KiB), anonymized group history (≤ 25 messages, 8 KiB, plus best-effort replied-parent context and up to 4 in-memory static image previews ≤ 2 MiB total), and zero writes to the user's Router Conversation, Session, or Task. Calls deduct workspace credits (`model_purpose: :imessage_group_reply`, `settlement: "deduct"`), publish typing signals on iMessage transport, send replies deterministically to the triggering Space (omitting `parentMessageId` on non-iMessage transports) under a SHA-256 idempotency key, and append a best-effort single-line Q&A trace to the requester's `/memory/episodes/YYYY-MM-DD.md`. Unpaid or credit-exhausted users stay silent in the group and receive at most one private-chat notice per day per kind (`subscription` or `credits`).

## Comma LINE

Set `COMMA_LINE_ENABLED`, `COMMA_LINE_CHANNEL_SECRET`, `COMMA_LINE_CHANNEL_ACCESS_TOKEN`, `COMMA_LINE_BASIC_ID`; in LINE set webhook `/v1/comma/integrations/line/webhook`, allow groups, no auto-replies ([code](../systems/apps/comma_web/lib/comma_web/line_integration.ex)). Users bind with a 10-minute `link <code>`, one LINE user per Workspace. Only the bound user's private messages and group mentions reach the Router.

## Telegram questions and replies

`question.request` sends a native question; the answer is a new input. References use Telegram IDs only; an ambiguous send is never retried.

## Comma WeChat ClawBot

Owners scan a 5-minute QR attempt; only the scanned account's private messages enter its Workspace, never groups. Browser responses omit tokens and forbid caching. Quotes grant no authority or unobserved history (64 KiB, 7 days). CDN URLs and keys stay private. Pending inputs survive restarts but older binaries cannot drain them (forward repair).

## Voice calls

Twilio and `comma.voice.v1` calls enter `salix_voice`; GPT-Live delegates to the Router. Team Workspace voice routes answer 403. Router tools: `im_api.voice.say` (only its call), `voice.note`, `voice.hang_up`, `voice.present_file`; text ≤ 16,000 B; an ended call returns `voice_call_ended`.
Limits: `max_calls_per_node` (`node_full`), `max_call_seconds`; pre-stop `SalixVoice.Drain.drain/0` ends calls within 8 s. `BillingCore.VoiceMetering` authorizes before the model starts and bills the Group's billing owner (`resource_kind: "voice"`); no voice prices are seeded.

### Personal computer access during calls

Only an authenticated Comma app WebSocket call (`voice_carrier=websocket`, `voice_caller_kind=api_key`, `api_key_principal` decoding to `{:api_key, _, {:comma_user, user_id}}`) may access personal computers during a voice turn (`SalixAgent.VoiceDevicePolicy`). Phone (PSTN), Signal, system-key, missing-principal, and mixed-origin batches fail closed with `voice_device_access_denied` across all device tools (`device.*`, `env.exec`, `env.process_*`, `env.computer_use`, `env.android`, `env.screen`, and remote `env.copy`). When a target device records a non-empty `owner_user_id`, it must match the caller's `user_id`. Denied voice contexts cannot create `runs_on: station` Tasks, and any Salix Worker Task created from a denied voice context carries `voice_device_access_denied` in its trusted origin so the Worker cannot bypass the gate.

Live call reminders give the Router the Group's Home Comma `conversation_id`. For local files, images, archives, or screenshots, the Router searches metadata with `device.find_files(device_id=...)`. It uses `voice_local_device_id` or `voice_cua_device_id` directly when available. These trusted hints grant no access. After authorization, the server selects the only non-VFS environment if the Router omits `environment`. If several exist, the Router must specify one. For one clear match, the Router calls `voice.present_file {device_id, path, label?, call_id?}` and speaks with `im_api.voice.say`. `device_id` matches `[A-Za-z0-9._:-]{1,128}`; `path` is UTF-8 ≤ 4,096 B with no control characters and starts with `/` or `~/`; `label` ≤ 160 B. The tool needs `VoiceDevicePolicy` to name one caller `user_id` (else `voice_device_access_denied`). The `CallActor` checks a live authenticated WebSocket call of that user. When the call's `local_device_id` equals `device_id`, it sends `call.file` and returns `{ok: true, presented: "desktop_card", delivery_id}` (accepted: sent to the socket, or replayed on resume): the desktop app shows the file at the focused window's bottom-right corner with no upload and no size limit. Otherwise (mobile, web, another computer, or a Quick CUA call that views a remote screen) it sends nothing and returns `{ok: false, presented: "different_device"}`; only then, or for a file not on a computer, the Router copies it with `env.copy` and sends it to the Home conversation as a single-attachment message with `im_api.internal.send_message`. The Router confirms ambiguous or truncated hits by voice and does not open files locally unless the caller asks. For multi-step GUI work (`env.computer_use`), the Router creates one Salix Worker Task with `computer_use: true` naming `device_id` and steps (`env.computer_use` without `environment` uses the device's one `computer_use_tool` environment and fails on zero or several; a Quick CUA call's trusted `voice_cua_device_id` reaches the Worker as a target hint that grants no access)—never calling `env.computer_use(action="start")` in the Router first—and immediately answers with `im_api.voice.say(task_id, task_title)` so the call stays unblocked; when the Task finishes, results or screenshots go to the Home conversation and the Router reports via `im_api.voice.say(call_id, task_id)`. Live screen requests use `device.screens` and post the `comma:screen` link to the Home conversation. When an authenticated WebSocket voice turn appends a message to the Home conversation, the server stamps `metadata.voice_call_id` from the unique trusted voice origin (never from tool arguments) so the desktop client holding that call can project delivered file cards.

## Twilio admission

`POST /v1/voice/twilio/{incoming,pin,status}` checks `X-Twilio-Signature` (else 403; over 16 KB 413). `From` must be bound on the `To` line. Only `TN-Validation-Passed-A` skips the PIN (4–8 digits, PBKDF2; lockout after `pin_max_failures`). Salix answers `<Connect><Stream>` to a 60 s HMAC stream token.

| Check | Threat | Authority | Verifier | Failure |
| --- | --- | --- | --- | --- |
| Twilio signature | Forged webhook starts paid calls | Twilio auth token | `TwilioWebhook` | 403 |
| Stream token | URL holder takes over a call | Signed webhook | `StreamToken`, `CallActor` | 404 or no attach |
| Voice key kind | Leaked inbound key opens paid sessions | Group API key store | `SalixWeb.Auth` | 401 |
| Resume token | Another socket takes over a call | `session.started` | `CallActor` | 4404 |
A Group's `voice` IM Connect lists up to 20 numbers verified by Twilio Verify SMS (10 per Group and 5 per number hourly). A number belongs to one Group per line (else 409 `voice_number_in_use`); removal ends its live call. `/v1/comma/workspaces/:workspace_id/integrations/voice` exposes no PIN hash or connect.

## WebSocket voice API

`GET /v1/agent-groups/{group_id}/voice` returns readiness, `busy`, formats, limits, `sessions_url`; `GET .../voice/sessions` upgrades to `comma.voice.v1`. Both need `Authorization: Bearer salix_vk_...` of that Group, never a URL key (pre-upgrade 401, 400 no subprotocol, 503 draining). Text frames are JSON ≤ 16 KB named by `type`; unknown fields and types are ignored; breaking changes ship as `comma.voice.v2`.

| From | Message |
| --- | --- |
| Client | `session.start {audio_format, client, display_name?, local_device_id?, text_only?}` (`pcmu_8k` or `pcm16_24k` LE mono; `client` = `name/version`; `text_only: true` is Quick Control Computer's text-only channel: admitted without the voice model key or voice-seconds admission; no voice model, greeting or speech; inbound audio ignored; no silence close; zero metered seconds; no call-end input to Home; the Router's whatever `router_calls` says, with instructions for a desktop control channel, and `voice.hang_up` refused; kept on resume) or `session.resume {resume_token, audio_format, client, local_device_id?}`. Only a desktop client sends `local_device_id`: its own station device, matching `[A-Za-z0-9._:-]{1,128}` (else 4400); it is not the `call.mode` device. Surrounding whitespace is trimmed; an empty string closes 4400. A resume that omits it or sends `null` keeps the call's value |
| Salix | `session.started {call_id, audio_format, max_duration_s, agent_name?, router_call?, resume_token, resumed}`, `call.identity` |
| Salix | `call.state {state}` (`listening`, `speaking`, `thinking`, `working`); `call.mode {mode, device_id?}` (`voice` or `cua`); `call.file {id, device_id, path, label?}` (show a local file; `id` is `vf_<n>`); `delegation.updated {delegation_id, status, summary?, task_id?, task_title?, client_request_id?}` (`started`, `progress`, `done`, `failed`; `client_request_id` echoes the `call.command` that made it, replays included; a command with `client_request_id` starts with no `summary`, and CUA `progress` repeats only a summary the Router gave, never the command's own words) |
| Client | `call.mode {mode, device_id?}` (`voice` or `cua`; `device_id` matches `[A-Za-z0-9._:-]{1,128}` when present); `call.local_device {local_device_id}` (late-binds the desktop client's own station device id once on a live call when unavailable at `session.start`; matches `[A-Za-z0-9._:-]{1,128}`, malformed values and repeated frames after `local_device_id` is already set are silently ignored); `call.command {text, device_id?, client_request_id?, active_app?}` (≤ 4,096 B, Router calls only, direct delegation bypassing voice LLM; `client_request_id` matches `[A-Za-z0-9._:-]{1,64}`, else the command is dropped; `active_app` is an optional frontmost app name ≤ 128 B with control characters and newlines normalized to spaces, ignored if malformed and preserved as `voice_active_app` on Router fallback; at most 8 commands are pending or handed to a Task at once; authenticated `text_only` calls with a device use the direct Worker described below); `call.task_cancelled {delegation_id, task_id}` (each ≤ 256 B; the client cancelled Task `task_id` of its command `delegation_id`: that command, pending or handed to the Task, ends `done` and frees its place; other commands of the Task, Router delegations, and unknown, ended or repeated ids are untouched; the client sends it again after a resume until that delegation ends) |
| Client | `client.metrics {underruns, jitter_ms, buffer_ms, rtt_ms}` every ≥ 5 s |
| Both | Binary audio ≤ 16 KB per frame |
| Salix | `output.clear`; `output.mark {name}` → client `output.played {name}`; `transcript {role, text, final}` |
| Both | `session.end` / `session.ended {reason, duration_s}`; Salix `error {code, message}` |

On a text-only Quick Control Computer call, the first command creates a direct Worker Task for the target device. Commands received during creation wait in order. If creation is definitely refused, the Router receives those commands in order. An uncertain creation outcome fails the waiting commands.
Direct QCC Tasks are omitted from workspace Inbox/Task lists, Workspace Activity, Task Feed, and device push notifications,
while remaining directly readable by Task ID (`get` and `task-summaries`) when opened from a step bubble.

Each follow-up on the same device supersedes the previous delegation and uses the same Task and Worker session. A follow-up reopens a Task in `ready_for_review` as `active`. Changing devices closes the previous Task. A command for a closed or missing Task starts a new one. At call end, a Task in review becomes `completed` and an active Task becomes `cancelled`. Hangup sends no command success notification.

The direct Worker can keep the physical screen session between commands on the same call.
One timer per idle Worker with a screen lease releases it after 90 seconds. The next activation cancels the timer.
Hangup, cancellation, a terminal error, or Worker shutdown releases the lease immediately.
Each turn checks the current tool permissions again.

The Worker reports the source message sequence (`source_seq`) it answered. The call matches each notification to its delegation and `turn_seq`.
Late replies and stops from an earlier turn cannot settle the current command.
The direct Worker uses `gpt-6.1-terra` (`low`) when policy and platform keys permit, or the static default otherwise.

The primary Worker keeps the compact tool prompt through cancellation. It can call tools with inline parameters directly.
For commands from the same sender in one Task, tool discovery and call provenance use the latest source message in the activation.
Only an active direct Task lets its Worker discover and call `voice.present_file` for the bound call, connect, and device.

Closes: 1000 normal; 4400 bad frame, order, or audio over 1.25× real time; 4401 key or Group gone; 4404 bad resume token; 4408 no start in 10 s, audio in 60 s (not for `text_only`), or pong in 45 s; 4409 busy; 4410 playback 10 s behind; 4503 unavailable. A socket lost without `session.end` (or closed 4408 pong / 4410) may resume on any node within 15 s; resume replays the current `call.mode` (`voice` or `cua`), the `call.file` frames among the call's newest 8 whose `device_id` is the current `local_device_id`, open delegations, and call state. Reference client: [`comma-voice`](../systems/voice/comma-voice/README.md); HTTPS transport: [Apple README](../clients/apps/apple/README.md#https-voice-transport).

## Voice agent API keys

`salix_vk_` keys (`Salix.Control.GroupApiKeys`, kind `voice`) open only voice readiness and sessions; `salix_gk_` inbound keys never do. 20 per Group per kind; hash-only storage, plaintext shown once. The Router's `inbound_api` tools cannot mint voice keys, so prompt injection gets no billable credential. Routes: `/v1/runtime/agent-groups/:group_id/voice/api-keys`, `/v1/comma/workspaces/:workspace_id/voice-api-keys`. Disable or delete ends live calls with 4401.
`ctl/system/voice.json`, managed at `/dash/voice` or `GET`/`PUT /v1/admin/voice/settings` (CAS). `openai_api_key` and `twilio_auth_token` are write-only (`<field>_configured`; `clear_secrets` removes).

## Voice profile

`SalixAgent.RouterDecision` reads the Router session's newest 12 texts (≤ 12 KiB) when `decide` is configured, metered as `voice_profile`; after 2.5 s or failure base instructions apply. No user or Jev text reaches GPT-Live and nothing is stored.

## Call preferences

`PUT .../voice/preferences` sets `voice`, `custom_voice`, `router_calls`. `POST .../voice/custom-voice` (5 per Group per day) replaces the old voice; `.../voice/preview` returns a WAV (30 per Group per hour).

### Router calls

`router_calls` defaults on: one-to-one calls speak as the Router (`RouterPersona`) with bounded memory, workspace facts, 5 open Tasks, and 20 Router messages. Calls of 2+ turns are archived to `/memory/calls/<date>-<call_id>.md`.

## Signal

Register at `/dash/signal/register`; shared number at `/dash/signal` or `PUT /v1/admin/signal/settings`. A `signal` IM Connect binds up to 50 peers via `comma connect XXXX-XXXX` (10-minute single-use codes stored as SHA-256 digests); unbound senders get no reply. Input enters at least once. `signal.*` tools reach only bound chats. Calls need one TURN-over-TLS relay; TLS failure stops startup. Routes: `/v1/runtime/agent-groups/:group_id/im-connects/signal`, `/v1/runtime/signal/number`, `/v1/comma/workspaces/:workspace_id/integrations/signal`.
