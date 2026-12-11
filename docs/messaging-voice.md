# Messaging and voice

Polling, batching, retries, and call state are tested in `comma_web` and `salix_voice`. This page keeps setup, external protocols, and security limits. [IM rules](tools-integrations.md#im-providers).

## Comma iMessage

Two transports: Willow Mac relay (BlueBubbles; text and images) and [Photon shared lines](#photon-shared-lines) (also files and typing; phone lines may fall back to SMS). No group chats. Settings › Channels shows iMessage only with Photon configured. Sends need the binding's exact sender and chat.
The relay sends once: no ack returns `imessage_delivery_unknown`, `retryable=false`; an ack is not Apple delivery. Three failed passes pause a process until restart.

### Photon shared lines

Configure `COMMA_PHOTON_ENABLED`, `COMMA_PHOTON_PROJECT_ID` (`pho_prj_…`, [Photon v2 Beta](https://app.beta.photon.codes)), `COMMA_PHOTON_API_KEY` (`pho_sk_`), `COMMA_PHOTON_WEBHOOK_SECRET`, and register the webhook by hand. One Photon project serves one Comma deployment.
Binding: dedicated projects take `transport=photon`; shared ones need a phone or email `handle` (else `imessage_handle_required`). The person sends the code or `bridgebot connect <code>` to the line; only then is the binding active.

`POST /v1/comma/integrations/imessage/photon/webhook` verifies [Standard Webhooks](https://www.standardwebhooks.com/) (HMAC-SHA256, timestamp within 5 min) or returns 401; the body grants nothing, the receiver reads from the API. Messages first listed after the 2-minute overlap are not received.
Sends: 408/502/503/504 retry under one idempotency key (3 requests, 20 s); 4xx returns `imessage_send_rejected` (`not_sent`); no ID returns `imessage_delivery_unknown` with a 24 h `resend_token`. `imessage.send_file` ≤ 100 MiB (`imessage_file_too_large`). Only 409 `SPACE_NOT_SENDABLE` allows one plain resend; reactions then return `imessage_reaction_unsupported`. Messages within 2 s form one Router input.

## Comma LINE

Set `COMMA_LINE_ENABLED`, `COMMA_LINE_CHANNEL_SECRET`, `COMMA_LINE_CHANNEL_ACCESS_TOKEN`, `COMMA_LINE_BASIC_ID`; in LINE set webhook `/v1/comma/integrations/line/webhook`, allow groups, no auto-replies ([code](../systems/apps/comma_web/lib/comma_web/line_integration.ex)). Users bind with a 10-minute `link <code>`, one LINE user per Workspace. Only the bound user's private messages and group mentions reach the Router.

## Telegram questions and replies

`question.request` sends a native question; the answer is a new input. References use Telegram IDs only; an ambiguous send is never retried.

## Comma WeChat ClawBot

Owners scan a 5-minute QR attempt; only the scanned account's private messages enter its Workspace, never groups. Browser responses omit tokens and forbid caching. Quotes grant no authority or unobserved history (64 KiB, 7 days). CDN URLs and keys stay private. Pending inputs survive restarts but older binaries cannot drain them (forward repair).

## Voice calls

Twilio and `comma.voice.v1` calls enter `salix_voice`; GPT-Live delegates to the Router. Team Workspace voice routes answer 403. Router tools: `im_api.voice.say` (only its call), `voice.note`, `voice.hang_up`; text ≤ 16,000 B; an ended call returns `voice_call_ended`.
Limits: `max_calls_per_node` (`node_full`), `max_call_seconds`; pre-stop `SalixVoice.Drain.drain/0` ends calls within 8 s. `BillingCore.VoiceMetering` authorizes before the model starts and bills the Group's billing owner (`resource_kind: "voice"`); no voice prices are seeded.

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
| Client | `session.start {audio_format, client, display_name?}` (`pcmu_8k` or `pcm16_24k` LE mono; `client` = `name/version`) or `session.resume {resume_token, audio_format, client}` |
| Salix | `session.started {call_id, audio_format, max_duration_s, agent_name?, router_call?, resume_token, resumed}`, `call.identity` |
| Salix | `call.state {state}` (`listening`, `speaking`, `thinking`, `working`); `delegation.updated {delegation_id, status, summary?, task_id?, task_title?}` (`started`, `progress`, `done`, `failed`) |
| Client | `client.metrics {underruns, jitter_ms, buffer_ms, rtt_ms}` every ≥ 5 s |
| Both | Binary audio ≤ 16 KB per frame |
| Salix | `output.clear`; `output.mark {name}` → client `output.played {name}`; `transcript {role, text, final}` |
| Both | `session.end` / `session.ended {reason, duration_s}`; Salix `error {code, message}` |

Closes: 1000 normal; 4400 bad frame, order, or audio over 1.25× real time; 4401 key or Group gone; 4404 bad resume token; 4408 no start in 10 s, audio in 60 s, or pong in 45 s; 4409 busy; 4410 playback 10 s behind; 4503 unavailable. A socket lost without `session.end` (or closed 4408 pong / 4410) may resume on any node within 15 s. Reference client: [`comma-voice`](../systems/voice/comma-voice/README.md); HTTPS transport: [Apple README](../clients/apps/apple/README.md#https-voice-transport).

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
