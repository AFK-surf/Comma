# Messaging and voice

[IM rules](tools-integrations.md#im-providers).

## Comma iMessage

Comma iMessage has two transports per binding. The Willow Mac relay shares one iMessage account via BlueBubbles. [Photon shared lines](#photon-shared-lines) give each person a pooled line.
Comma owns Workspace bindings. Salix owns provider connections and Router delivery.
Private text/images use either transport. Files and typing need Photon. No groups, SMS, or other destinations. The relay has no Settings entry. Settings › Channels shows iMessage only with Photon configured.
For the relay, the API makes a ten-minute claim command binding its sender and chat to the user's default Workspace. Authenticated calls cancel attempts and disconnect bindings.

Only the configured origin gets the bearer (no redirects). Sends need the binding's exact sender and chat.

Malformed values and groups get no private-chat authority.
Limits: 1 MiB per event, ten attachments per message (relay images 20 MiB), 1,000 expired claims pruned and a 120 s checkout per pass, bounded HTTP waits.
Three failed passes without a success pause a process; restore the dependency and restart to resume from the saved cursor. Lock contention prevents a fixed total time bound.

The relay sends once. No acknowledgement returns `imessage_delivery_unknown`, `retryable=false`. The Agent ends the turn, then answers the next message. An acknowledgement is not Apple delivery. No cross-call deduplication.

Accept with a separate relay origin and database, after confirming the shared Apple identity and stopping any old consumer; keep old configuration and data. Check binding, chat, text and image replies, disconnect and rebind with a test contact. Rollback disables the receiver and keeps binding tables.

### Photon shared lines

[PhotonIMessage](../systems/apps/salix_im/lib/salix_im/photon_imessage.ex) calls the Photon REST API. Photon has no Elixir SDK.
Create a project (ID `pho_prj_…`) in the [Photon v2 Beta dashboard](https://app.beta.photon.codes).
Free/Pro pooled lines send only to project Users with active assignments who messaged the line first.

1. A dedicated project takes `transport=photon` at connect: its ten-minute attempt uses an active line, no handle. A shared project returns `imessage_handle_required`; it needs a phone number or Apple Account email as `handle`, registers a User, and assigns a pooled line.
2. The person sends the code, or `bridgebot connect <code>`, to that line. A named handle must send it; otherwise the first sender binds.
3. Only then is the binding active. A welcome says what they can send; a contact card names the line Comma.

Replies go only to the bound Space. Unbound senders get a daily guide (link replays the last 5), or [IM guest preview](architecture/DOMAIN_CONCEPTS.md#guest-mode) on dedicated lines when `im_enabled`. Bad codes get a reply.
Settings shows line, code, `sms:` link, QR code and time left, read every 3 s.
The [receiver](../systems/apps/comma_web/lib/comma_web/imessage_photon_runtime.ex) lists received Messages from the Photon API, oldest first, at most five pages of 100 per pass.
A verified webhook's Message starts a pass at once. A 60-second timer recovers missed webhooks.
Photon lists are eventually consistent: each pass rereads a two-minute overlap; the text cursor keeps its handled IDs. A Message visible only after the overlap is not received.

`POST /v1/comma/integrations/imessage/photon/webhook` verifies [Standard Webhooks](https://www.standardwebhooks.com/): each `v1,<base64>` in `webhook-signature` is HMAC-SHA256 of `<id>.<timestamp>.<raw body>` under the decoded `whsec_` secret; the timestamp is within five minutes.
It verifies raw bytes locally (the Elixir library re-encodes JSON). A failed check returns 401 and starts no pass. The body grants nothing: the receiver reads Messages from the API.

A send with no answer, 408, 502, 503, 504 or key in progress repeats under its idempotency key: three requests, 20 s. A 4xx returns `imessage_send_rejected`, `delivery_status=not_sent`, with diagnostics; else no Message ID returns `imessage_delivery_unknown`. Unknown text returns `resend_token`: for 24 h a resend sends only if Photon lists no such text.
An image or file is an upload and one attachment send; an upload failure sends nothing.
`imessage.send_file` streams up to 100 MiB, else `imessage_file_too_large` before a request (stage error `size_limit`). The relay refuses files.
Agent discovery exposes text, image, and file sends with `reply_to_message_id`. Existing callers can call `imessage.react`. Targets must belong to the bound Space.
Untargeted Photon sends answering an inbound message with a parent ID reply inline to it, except `resend_token` retries.
Only 409 `SPACE_NOT_SENDABLE` (`Replies are not supported for this Space`) permits one plain resend under a new key (`reply_fallback=ordinary_message`).
For reactions, that refusal or 422 `UNSUPPORTED_CONTENT` returns `imessage_reaction_unsupported`; removals return it with no request. Nothing else falls back.
An inbound parent ID adds `[Replying to message <id> by …]` (≤500 chars); missing originals stay explicit. Without one, input marks it unavailable and the Agent asks for quoted text.
While the Agent works, Comma repeats the typing indicator every 10 s per chat, within Photon's five requests per second.

A bound person's Messages within 2 s of each other (media and its text) form one Router input, sent 2 s after the last is seen, at most 10 s. A waiting burst is not checkpointed; a crash replays it.
Its source ID names all its Messages. A Message that appears late makes a new input, never a lost one.

On a shared project, disconnect releases the assignment when no binding or open attempt uses the handle, and timer passes release unused ones older than 15 minutes, so a Photon project serves one Comma deployment.
Set `COMMA_PHOTON_ENABLED`, `COMMA_PHOTON_PROJECT_ID`, `COMMA_PHOTON_API_KEY` (a `pho_sk_` project key), and `COMMA_PHOTON_WEBHOOK_SECRET`. Register the webhook in Photon by hand.

## Comma LINE

One Comma LINE Official Account ([code](../systems/apps/comma_web/lib/comma_web/line_integration.ex)): set `COMMA_LINE_ENABLED`, `_CHANNEL_SECRET`, `_CHANNEL_ACCESS_TOKEN`, `_BASIC_ID`. In LINE, set webhook `/v1/comma/integrations/line/webhook`, allow groups, no auto-replies.
Settings makes a ten-minute code to send privately as `link <code>`; binding follows Telegram's order, one LINE user per Workspace.
`X-Line-Signature` is checked once per request; events route by sender. Only the bound user's private messages and group mentions enter the Router.
`line.send_message` spends the event's free reply token within 50 s, then pushes. Private chats show LINE's loading animation while the Router works.

## Comma WeChat ClawBot

Owners create five-minute QR attempts (new IDs, optional pairing codes). Channels polls every 3 s, 15 s timeouts.
Refresh retries activation. Cancel and reconnect invalidate attempts; retirement keeps only previously active records.
Comma owns references; Salix owns credentials, peers, cursors, lifecycle. Setup locks the Workspace; HTTP holds no database checkout.
Activation rechecks authorization and references. Disconnect retires current and pending connections; CAS fences stale releases.
Tencent's SDK needs the OpenClaw Node runtime, so Elixir uses Req and OTP AES. QR URLs need approved WeChat HTTPS origins, without redirects.
Browser responses omit tokens, forbid caching. Only the scanned account's private messages enter its Workspace, never groups.

IM Connect stores one batch (≤100 messages, ≤1 MiB) before staging; oversized batches cannot advance the cursor.
Revision CAS advances after Router admission or a product-command reply; the final head commits the cursor.
A 30 s lease reduces concurrency but grants no delivery authority; stale workers may replay but not advance newer state.
Passes repeat 5 s after completion. Pending inputs survive restarts; older binaries cannot drain them (forward repair).

Current text and transcripts supply authority, never quotes. Quotes parse once, not recursively.
ID-only quotes resolve observed inputs and replies within one connect and peer: 10 direct items, 4 exact reads, no scans.
Quotes have a 64 KiB limit and seven-day logical expiry; missing originals stay explicit, unsummarized. Quotes grant no delivery authority or unobserved history.

Downloads share a 15 s soft budget (one transient retry included; wall time unbounded). CDN connections time out after 5 s, without credentials or redirects.
CDN URLs and keys stay private. Peer authorization precedes staging and Session admission.
Raw voice and video need tools; receipts prove neither transcription nor understanding.

Video accepts mp4, mov, webm, mkv, and avi paths, without transcoding or playback guarantees. Captions are separate; media can fail after one succeeds.
No drafts or status text leave; presentation failure cannot reject input.
Each peer actor keeps typing tickets and 32 source IDs, refreshes at most every 4 s, stops after 30 min or 60 s idle; requests time out after 2 s, no retries.

## Telegram questions and replies

`question.request` sends a native question in the current authorized Telegram chat. Choices use inline buttons. Otherwise the user replies in text.
Delivery ends the activation; the answer is a new input. A chosen card shows the answer without buttons; repeated callbacks enqueue nothing.

Untargeted replies and questions quote the source message; explicit targets stay.
References use Telegram IDs, never Salix or guessed ones. Comma never retries an ambiguous send without its reference.

## Voice calls

Twilio and `comma.voice.v1` calls enter `salix_voice`; GPT-Live delegates to the Router. Team Workspace voice routes answer 403.

- **CallActor.** `SalixVoice.CallActor` keeps call state in memory. It greets without waking the Router. Delegations carry the last 6 turns (3 KB); `voice.call_ended`, reason and open ones.
- **Router tools.** `im_api.voice.say` speaks, `voice.note` adds quiet context; both take `task_id`, `task_title` (256 B). A `say` answers the turn's pending request or, naming a Task, hands it over (`progress`); else all the Task's. `voice.hang_up` ends it 10 s after any farewell. Text ≤ 16,000 B, to its Group and connect's call; ended: `voice_call_ended`, no retry.
- **Authority.** `voice.say` reaches only its call. Callers: phone, voice connect provider users; WebSocket, the key's principal.

### Limits, drain and billing

- Over `max_calls_per_node`: `node_full`. `max_call_seconds` ends calls after a notice.
- The carrier attaches in 20 s (Twilio) or 5 s (WebSocket), and GPT-Live within 15 s of the [profile](#voice-profile), or the call ends.
- Pod pre-stop runs `SalixVoice.Drain.drain/0` after readiness is withdrawn: new calls get `draining`, live ones a notice and an end in 5 s, all by 8 s.

`BillingCore.VoiceMetering` authorizes at admission and model start; refused, no model starts. Ended calls charge the Group's billing owner (`resource_kind: "voice"`, key `voice:<carrier>:<carrier call ID>`, model and carrier seconds). Transport loss bills at least model time.
No voice prices are seeded; charges pend until backfilled. A Group without billing owner pays nothing.
`salix.voice.*` metrics label only `transport`, `reason`, `outcome`.

## Twilio admission

1. `POST /v1/voice/twilio/{incoming,pin,status}` checks `X-Twilio-Signature` over public URL and exact POST parameters: else 403, no TwiML. Over 16 KB: 413.
2. `To` is a platform line, `From` a number bound on it.
3. Full STIR/SHAKEN attestation (`TN-Validation-Passed-A`) passes. Others enter the number's PIN at `POST /v1/voice/twilio/pin`; no PIN, no call.
4. `SalixVoice.admit/1` checks drain, enablement, OpenAI key, capacity, the Group's call.
5. Salix answers `<Connect><Stream>` to `/v1/voice/twilio/stream/<token>`.

Past the signature check, refusals are spoken, then hung up.
PINs (4 to 8 digits) are salted PBKDF2-SHA256 hashes. `pin_max_failures` failures lock the number for `pin_lockout_seconds`; success or a new PIN resets.

Stream tokens are HMAC-SHA256 of call, connect, Group, `CallSid` and a 60 s expiry, keyed by the deployment credential root; invalid: 404 before the upgrade.
At Twilio's `start` frame the actor refuses a wrong or missing `callSid` and a second socket. The end sends a best-effort Calls API hangup.

| Check | Threat | Authority | Verifier | Failure |
| --- | --- | --- | --- | --- |
| Twilio signature | Forged webhook starts paid calls, skips caller checks | Twilio auth token | `TwilioWebhook` | 403 |
| Stream token | Stream URL holder takes over or hears a call | Signed webhook (sole minter) | `StreamToken`, `CallActor` | 404 or no attach |
| Voice key kind | Leaked inbound key opens paid sessions | Group API key store | `SalixWeb.Auth` | 401 |
| Resume token | Another socket takes over a call | `session.started` of the call | `CallActor` | 4404 |

Twilio and OpenAI have no Elixir SDK: `Carrier.Twilio`, `TwilioClient`, `Model.GptLive`, `OpenAIVoices` isolate them.

## Caller numbers

Each voice Group has one `voice` IM Connect (`ProviderIdentity` reservation `voice:group:<group_id>`) listing up to 20 verified numbers; it delivers all calls.

A number binds once Twilio Verify approves an SMS code (hourly 10 a Group, 5 a number).
Each binding reserves `voice:<carrier>:<line>:<e164>`: one connect per number and line. Another Group's number gets 409 `voice_number_in_use`.
Removal ends its live call (`revoked`). A dropped number routes nothing; another Group may take it 60 s later.
Comma's `/v1/comma/workspaces/:workspace_id/integrations/voice` shows the default Group, no connect, PIN hash or custom voice ID; `call_readiness` needs no line.

## WebSocket voice API

`GET /v1/agent-groups/{group_id}/voice` gives readiness, `busy`, formats, limits, `sessions_url`. `GET .../voice/sessions` upgrades to a `comma.voice.v1` session.
Both need `Authorization: Bearer salix_vk_...` of the path Group, never a URL key. Pre-upgrade: 401 bad key, 400 no subprotocol, 503 draining.
Text frames: JSON objects ≤16 KB, named by `type`. Both sides ignore unknown fields and types. Breaking changes ship as `comma.voice.v2`.
`state`: `listening` `speaking` `thinking` `working`; `status`: `started` `progress` `done` `failed`.

| From | Message |
| --- | --- |
| Client | `session.start {audio_format, client, display_name?}` first. Format `pcmu_8k`/`pcm16_24k` (LE mono); `client` is `name/version` |
| Client | Or `session.resume {resume_token, audio_format, client}` |
| Salix | `session.started {call_id, audio_format, max_duration_s, agent_name?, router_call?, resume_token, resumed}`, later `call.identity` |
| Salix | `call.state {state}`, `delegation.updated {delegation_id, status, summary?, task_id?, task_title?}` |
| Client | `client.metrics {underruns, jitter_ms, buffer_ms, rtt_ms}`, 5 s apart; `underruns` cumulative |
| Both | Binary audio, ≤16 KB a frame |
| Salix | `output.clear` drops queued playback; `output.mark {name}` gets `output.played {name}` once played |
| Salix | `transcript {role, text, final}`, role `caller`/`agent` |
| Both | Client `session.end`; Salix `session.ended {reason, duration_s}`, then the close |
| Salix | `error {code, message}`, `code` the close code |

Closes: 1000 normal end (reason in `session.ended`); 4400 bad frame or order, or caller audio over 1.25x real time past a 5 s burst; 4401 key disabled, deleted or expired, or Group deleted; 4404 bad or expired resume token; 4408 no `session.start` in 10 s, audio in 60 s or pong in 45 s; 4409 Group busy; 4410 playback 10 s behind; 4503 draining, disabled, unconfigured, node full, GPT-Live down.
A socket lost without `session.end` or close frame, or closed 4408 (pong)/4410, may resume on any node in 15 s, replaying open and 8 last requests; speech waits; a new Group call ends it.

[`comma-voice`](../systems/voice/comma-voice/README.md) is the reference client and E2E driver. HTTPS uses the same session and CallActor ([routes and bounds](../clients/apps/apple/README.md#https-voice-transport)).

## Voice agent API keys

A voice agent key is the `voice` kind of the Agent Group API Key record (`Salix.Control.GroupApiKeys`): hash-only storage, one-time plaintext, status, expiry, creator and principal rules.

A `salix_vk_` key opens only voice readiness and sessions (`salix_gk_` inbound: Router post-message, Loop events); 20 per Group, counted apart. The prefix selects the kind before the hash lookup; the stored kind must match. Comma, dashboard and tenant API mint both; Router `inbound_api` tools only inbound ones: prompt injection gets no billable credential.
Rows default to `inbound`. Routes: Salix `/v1/runtime/agent-groups/:group_id/voice/api-keys`, Comma `/v1/comma/workspaces/:workspace_id/voice-api-keys`.
Disable, delete and Group deletion reach live calls via `:pg`: a notice, then 4401; expiry ends calls. A session start sets `last_used_at`.

## Voice settings

Platform settings: one JSON object at `ctl/system/voice.json`, managed at `/dash/voice` or admin `GET`/`PUT /v1/admin/voice/settings` (CAS). `openai_api_key` and `twilio_auth_token` are write-only: reads show `<field>_configured`; blank keeps, `clear_secrets` removes.

## Voice profile

An answer counts at its uncalibrated field threshold (70-80% win probability); its fixed sentence extends the instructions and sets the greeting language. No user or Jev text reaches GPT-Live. Nothing is stored.

`SalixAgent.RouterDecision` sends the Router session's newest 12 user and assistant texts, 1,500 bytes each, within 12 KiB.
It runs when `decide` is configured, metered as `voice_profile`; after 2.5 s or failure, base instructions apply.

## Call preferences

The voice connect's `voice_preferences` (`PUT .../voice/preferences`) hold `voice` (preset, `custom` or null), `custom_voice`, `router_calls`. `POST .../voice/custom-voice` makes a voice from a description (5 per Group a day) and deletes the old one: OpenAI keeps 100. `.../voice/preview` makes a WAV sample the client keeps; 30 per Group an hour, custom ones billed.
`router_calls` defaults on (stored `false` stays): one-to-one calls (not Signal groups) speak as the Router once its name and instructions load (`RouterPersona`), adding in the profile budget, each bounded and isolated: `/memory/semantic/{user,agent,people,glossary}.md`, today's episode tail, workspace facts, 5 open Tasks, 20 Router messages. 2+ turn calls are archived to `/memory/calls/<date>-<call_id>.md`, named in `voice.call_ended`.

## Signal

Register at `/dash/signal/register`. Keys persist before startup. Failures stay `registering`. A verified session resumes `registering` accounts for that number and service. Active numbers are refused.
Shared tenant number: `/dash/signal`, `PUT /v1/admin/signal/settings`; a tenant's active account overrides it for new claims.
A `signal` IM Connect binds up to 50 ACI or `group:<id>` peers. `signal:peer:<account>:<peer>` routes each peer to one Group.
Bind with `comma connect XXXX-XXXX`. Codes show once, expire in 10 minutes, work once. Store only SHA-256 digests (`signal:claim:<account>:<digest>`). Unbound senders get no reply.
Bound messages, files, voice notes, reactions, edits, and deletes enter the Router at least once as `im_provider:signal:<connect>:<sender>:<timestamp>`. Permanent refusals drop only that one.
Accounts accept ACI and PNI invitations. Joining initializes missing profiles and keeps named profiles. Membership does not bind chats.
`signal.*` tools reach only bound chats. Replies and failure notices use `signal.send_message`. Bound peers' calls are Voice Calls. Unbinding ends them.
Routes: `/v1/runtime/agent-groups/:group_id/im-connects/signal`, `/v1/runtime/signal/number`, Comma `/v1/comma/workspaces/:workspace_id/integrations/signal`.
Calls need one TURN-over-TLS relay, no UDP or direct ICE paths. TLS failure stops startup.
