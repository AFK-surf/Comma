# Client contracts

Bridge, session, and rendering behavior is covered by `clients/packages/core`, `native-bridge` (`pnpm --dir clients check:foundation`), and the client E2E suites. This page keeps user-visible and security contracts.

## AirDrop files

Settings → General `showInAirDrop` (default on) runs one anonymous OpenDropKit listener named `airDropName`, else `<profile name or email local part>’s Comma`. Received files become a draft for review; reception never sends Messages. Sender names are unauthenticated. Recipients need Everyone; Contacts Only rejects anonymous senders.

### Native helper

Pinned in `clients/apps/electron/scripts/opendropkit-release.json` (SHA-256 checked). CI needs `OPENDROPKIT_RELEASE_TOKEN` (fine-grained, Contents read on `AFK-surf/OpenDropKit`) in Actions and Dependabot secrets. Local: `OPENDROPKIT_RELEASE_TOKEN=$(gh auth token) pnpm --dir clients --filter @comma/electron build:native:airdrop`. Override: `COMMA_OPENDROPKIT_BINARY` beside `OpenDropKit-LICENSE`. Packages include the GPL-3.0 license.

## Native Apple clients

iPhone runs the client core; Watch uses HTTPS and Keychain; ShareExt uses the app bearer. Phone revocation revokes the Watch. Attachments: 8 × 10 MB per Message.

Push: `DELETE /v1/comma/notifications/devices` unsubscribes the current Session. Router replies show a ≤ 140-character preview with `thread-id` `router:<workspace_id>`; Task alerts omit title, content, Workspace, and identity. `GET .../router-notifications` reads unread state; `POST .../router-notifications/read` acknowledges by Message ID.
APNs config lives in secret `config.json` `comma.apns.{sandbox,production}` ([schema](../systems/config/config.example.json)); Live Activity topic is the main ID + `.push-type.liveactivity`. Missing config returns `push_unavailable`; HTTP 410 removes a token; an ambiguous `BadDeviceToken` keeps it. APNs acceptance is not display; verify on devices.

## Comma device setup

[Client core](../clients/packages/core/src/device-setup/controller.ts) runs iOS and macOS Bluetooth setup; Android keeps its Kotlin flow. Writes carry at most 512 UTF-8 bytes. Credentials and GATT values never reach the renderer. Unconfirmed credentials are revoked after 15 minutes without online evidence; Remove revokes credentials, then asks the user to factory-reset. Pairing prompts and prepared writes need physical-device checks.

## Native capability authority

Electron Main holds bearers in SecureStore and strips renderer auth on `/v1` before injecting its own. [`capability-leaves.ts`](../clients/packages/native-bridge/src/capability-leaves.ts) defines every command, event, and state; `getNativeBridge()` aliases grant nothing. Unavailable paths report `needs-capability` or `planned`, never fake data.

## Session and history boundaries

Auth changes stop prior work and reject late results; never reuse another account's credentials, Messages, browser state, or imports. Session responses carrying `token` are a protocol mismatch. Recovery: [saved native sessions](identity-security.md#saved-native-sessions); history: [history preparation](salix/conversation-owner-actor.md#history-and-projections), [Tasks](salix/tasks-background-execution.md). A send does not prove provider delivery.

## Browser and desktop

Pages, renderers, and page content never override native permission, tool, or account authority.

### Embedded Task panel

`/task-panel.html?group_id=…&workspace_id=…` checks Task access; URL IDs grant none. Telegram `/tasks` uses [Mini App login](identity-security.md); WeChat `任务列表` needs Comma login. With `app_id` it runs that Workspace app alone. Pages load 20 Tasks.

### Quick Chat

macOS 26 or Windows 10 2004+, non-guest. Default trigger: double-tap ⌘ (Windows: Ctrl) within 0.4 s, or the menu-bar/tray item; Settings > Keyboard shortcuts sets `quickChatShortcut`. Clips ≤ 60 s. Esc discards; click-away or 30 s idle closes and keeps the words. Sends keep Return order; the Router treats them as typed Chat.
Live dictation: `POST /v1/comma/me/dictation/tickets` (full session; guests 403; 503 without `meetings.live_asr`) returns a one-minute single-use ticket. `GET /v1/comma/dictation?ticket=…` takes 16 kHz mono s16le PCM and `{"type":"end"}` and returns `partial`, `final`, then `done`. Limits: 2 sockets per member per node, 3 min audio, 5 min socket, 30 s silence. With explicit `fast=1`, a segment gets no second transcription: the live provider's words are final. No audio is stored ([socket](../systems/apps/comma_web/lib/comma_web/dictation_socket.ex)).

### Quick Control Computer

Quick Control Computer is off by default. Enable it in Settings › Debug (`quickControlComputerEnabled`).
For iPhone, see [iOS](../clients/apps/apple/README.md#quick-control-computer). Skydive is described below.
On macOS with Quick Chat running, the shortcut or menu-bar item opens the overlay. Turning the feature off closes it and ends its call.
The `Listening` capsule above the Dock prewarms after 0.15 s of silence and warms each newer draft until the pause. Speech can resume in the same utterance.
Up to 1.1 s of speech needs 0.32 s of silence to end an utterance. Longer speech needs 0.45 s.
With LiveControl on, Electron and Pion each keep one persistent microphone and stream 40 ms PCM frames (`audio.begin`/`audio.end`) directly over the single `comma.cua.v1` WebSocket without opening `DictationSocket`.
With LiveControl off (and in Quick Chat), they keep `fast=1&utterances=1` `DictationSocket` (`cut`/`utterance_done`) with offline clip fallback per unsettled slot. Both keep VAD state and the socket across audio route
changes. Electron reconfigures its `AVAudioEngine` tap and stops as `unavailable` if that fails. Pion on macOS makes its `AudioQueue` anew on the
same handle and buffer when the default input changes (a microphone that follows the default) or when its queue stops (a named microphone is never
replaced by another); it stops as `denied` when permission is withdrawn and as `unavailable` when no input is left. Each listening source is made anew at 120 s old, once quiet and nothing is
settling; without live dictation, audio with no speech in it is never sent to transcription. The capsule never shows the words or takes the keyboard.
On macOS, Staging defaults to LiveControl. Set `COMMA_LIVE_CONTROL=0` to turn it off on any channel.
Prod and Dev enable it only with `COMMA_LIVE_CONTROL=1`. In single-WS audio mode, spoken commands run via server in-process `Session.command`;
for text fallback or LiveControl off, standalone app, HTTP(S) URL and volume commands run locally (target <50 ms; miss/250 ms timeout goes to LiveControl; continuations stay remote).
With LiveControl off, each pause ends an utterance. If the microphone heard no speech, the words must stay unchanged for 2.5 s.
Send settled words within 2.0 s of the pause if live words appeared and live dictation stays active. If no live words appeared or clip
fallback starts before 2.0 s, use a 3.5 s monotonic deadline from the pause. At the deadline send the displayed words, if any.
Send `call.command` with optional `active_app` (frontmost non-Comma app name, ≤ 128 B) on this device's own text-only
`cua` Router call in the focused Workspace ([messaging-voice](messaging-voice.md#websocket-voice-api)).
Voice calls and Quick Control Computer exclude each other across Workspaces. Opening the overlay ends the active voice call,
releases its microphone and opens a separate `cua` channel. Starting a voice call closes the overlay, stops dictation,
drops unsent requests and ends the `textOnly` call silently (`lastEnd` stays empty). Dispatched Worker Tasks continue.
The sidebar phone button and floating call card stay inactive for `textOnly` calls. Nonempty requests run in spoken order.
Each shortcut press starts a new numbered listening in the focused Workspace, including when the overlay is already open.
Changing Workspace or opening Quick Chat ends listening and closes the overlay. Main rejects requests from an earlier listening or Workspace.
Runs and closes carry the listening number. The overlay shows only its Workspace's run. Other Workspaces' requests continue.
Quick Control Computer ends its idle text-only call before switching Workspaces. It reports `busy` if its call in another
Workspace has running requests. Team Workspaces refuse calls. A text-only call uses no microphone or speaker. It starts with `session.start {text_only: true}`: Salix runs no voice
model, speaks and meters nothing, never closes it for silence, and tells Home of no call end; the desktop shows no dropped-call notice for it
(`lastEnd` stays empty). Main still sends 20 ms of silence every 15 s for older servers and acknowledges output marks at once. The core holds at most
8 requests until Salix says the call is a Router call, then sends them. A request fails when its call ends first, and it can be withdrawn. Each call
has a `generation`, so a request or a hang-up never reaches another call. A hang-up can also name the call's mode (`textOnly`) and Workspace: the core
then ends the call only when all match.
The overlay keeps listening, so more can be asked during a run, and shows the Router's steps for its own requests as at most three bubbles above the capsule. The capsule comes as a bead
of glass that unfurls into it, and draws back into the bead when it closes. While it is open, the person's pointer stays theirs and shows, and Comma's own pointer (the computer-use
overlay's arrow, 30.8 pt, in a window that takes no clicks) flies in along an arc from the nearest screen edge to the middle of the screen, and leaves the same way when the button or Esc
closes the overlay (at once when something else closes it). While it listens, a band of light sweeps across `Listening…`. While a request runs as a Task, the capsule shows the Task's
title in its place: Main sends it on `cuaStatus` (`taskTitle`) from the delegation of the newest running request of its Workspace that names its Task (`task_id`, `task_title`), on one
line of at most 120 characters cut between whole characters, and never one that repeats, whole or as its start, the words of a request of that Task; a request opened on this Mac has no
Task and no title. A delegation is a request's only when it comes on the request's call (Workspace and `generation`) and names the request (`client_request_id`); a new session shows and
counts none of the last one's requests. The capsule grows about its middle to fit the title, to at most 184 pt; a longer title scrolls round at a steady speed with both edges faded, and
the band sweeps across it too. A new step of the same Task leaves the title scrolling where it is. `Listening…` comes back when the last request finishes with the overlay open. With
Reduce Motion, all of it fades, the words stand still and a long title is cut short. While a computer-use daemon's own pointer shows on the person's screens, Comma's pointer stays away,
so one Comma pointer shows beside the person's; it fades back to the middle once the daemon's is gone, and one that comes while Comma's leaves takes Comma's at once. On the person's own
screens the daemon's pointer first lands in the middle of the screen, and a session there draws no glow around its window. Each daemon posts distributed notifications with its `pid`:
`com.comma.cua.daemonCursorActive` before it draws its pointer there and `com.comma.cua.daemonCursorIdle` once it is gone; the helper posts `com.comma.cua.daemonCursorQuery` when it
starts, and a daemon on screen answers Active again. A daemon whose process ended counts no more. Stop and Esc (in any app) stop the run in the current listening's Workspace, turn off the
microphone and close the overlay immediately. Stop and Esc close Live Control even between commands or after warmup, and keep a voice key with over 60 s left for the next listening.
On macOS, both also send `com.comma.cua.daemonStopRequested` so the local daemon can remove its cursor without waiting for the server.
Only a new shortcut or menu action starts listening again. Main ignores late prefetch and submit events for the stopped listening. `cuaStop`
names the listening. An earlier listening cannot stop this one. Other Workspaces keep their requests. A listening without a Workspace takes no requests. Stopped requests immediately leave
the running count and show no step or title. Each stop cancels a Task once unless another active request still uses it. A later stop can cancel that Task again for a new request. If
cancellation fails, reopen the overlay to see the run and try again. A successful cancel sends `call.task_cancelled` for each stopped request's delegation and frees only its place on the
call. Steps never show the person's own words: Main drops a summary or Task title that repeats the text of a request of the same Task, whole or as its start (cut short, or up to the end
of a word). The overlay never closes by itself: only Stop, Esc, a change of Workspace, Quick Chat opening, a voice call, or turning it off closes it. A click on a step opens its Task. A
request counts as taken when Salix names its id on a delegation (`client_request_id`). A request goes only in the session and Workspace in focus when it is said. After 15 s without one,
it is withdrawn and fails. Stop drops words that are not sent yet, withdraws waiting requests, and cancels each request's Task (Salix Tasks via `tasks.setStatus` `cancelled` with version
fencing and one 409 refresh retry; station-hosted Tasks via `tasks.cancel`, once per Task) when the Task is known, even after the overlay closes. When the overlay opens and no text-only
call is up, Quick Control Computer dials its call ahead. A request that only opens or switches to one app installed on this Mac (`open Safari`, `打开微信`, `切回` / `back to`, common aliases
such as `飞书` or `vscode`) runs `open -a` there, with no call; a name that no app or more than one app answers, or when a folder cannot be read, goes to the Router without guessing a URL.
Strict whole-sentence system volume and mute commands (`静音`, `取消静音`, `音量调大`, `音量调小`, `音量调到 N%`, `最大音量`, `最小音量`, `mute`, `unmute`, `volume up/down`, `set volume to N%`; never app-scoped or
compound requests) run locally via zero-prompt StandardAdditions `osascript`. One that only opens one `http:` or `https:` address (`open github.com` gets `https://`) and names no
installed app runs `open -u` with it; other schemes, credentials, spaces, non-ASCII text, a trailing question mark or more steps go to the Router. One leading connector such as `然后` or
`please` is allowed on these local commands. If a remote request is still running in the same Workspace, commands with a connector go to the Router in order. Manual Point-to-Ask and Quick Control Computer close each other without cancelling cloud Tasks.
In CUA bridge sessions, only Quick Control Computer listens. The panel skips recording in `beforeStart` and Main rejects `bridgeOwned` dictation.
Where policy and a platform key permit, the platform Router runs these turns as `gpt-6.1-terra` (`low`), settled per Tenant Router record.
Quick Control Computer ends its Workspace and `generation` text call after 60 s with the overlay closed and no requests running.
Unused calls end after 15 s idle or on close. Full-display captures can include the [overlay](../clients/apps/electron/src/main/quick-cua.ts).

Set or clear `quickControlComputerShortcut` in Settings > Debug or Keyboard Shortcuts (macOS ⌥Space, Windows Alt+Space).
Windows uses Skydive. On macOS, select it in Debug > Quick Control Computer (`quickControlComputerEngine: "skydive"`).
[SkydiveHost](architecture/DOMAIN_CONCEPTS.md#skydivehost) connects directly to ChatGPT.
Set `quickControlComputerDryRun` and `quickControlComputerReasoning` (low, medium (default), high) there for the next session.
Takeover pauses input. Resume captures a fresh frame and preserves Dry Run.
Confirm actions, mute or send follow-ups (8192 UTF-8 bytes each).
Ctrl+Alt+End stops control. Injected Escape does not.
`quickControlComputerUnrestricted` (Debug, Skydive only) is off by default. Only the person can turn it on, after a red confirmation.
It lets Skydive use password managers and secure fields, and answers every `computer.confirm` with `continued`.
Lock screen, secure desktop, Windows UIPI, OpenAI refusals and Live Control isolation stay. Decided by `zuozijian@cue.surf`, 2026-12-22.
Skydive bypasses LiveControl Station and daemon isolation for capture and input.
Capture (not system screenshots) excludes Skydive overlays and Quick Control Computer panels. GDI fallback may include them.

### Voice call file delivery

Desktop voice calls send the caller's verified `local_device_id` on `session.start` and `session.resume`, and backfill `call.local_device` if the local connector becomes ready after `session.started` (iOS never sends it). When Salix emits `call.file` for a file on that device, `CallDeliveryPresenter` validates the canonical real path under `$HOME` (blocking sensitive credential paths such as `.ssh`, `.aws`, `.gnupg`, `.kube`, `.netrc`, `.npmrc`, `.config/gh`, `.docker/config.json`, `.git-credentials`, `.config/gcloud`, shell histories, `Library/Keychains`, and `Library/Cookies` and requiring a readable regular file) and shows the file card directly at `windowCorner` without uploading, size-capping, quarantining, or deleting the original file; image thumbnails run up to 25 MiB in Electron and 20 MiB in the Pion desktop client. Cloud or remote single-attachment Home deliveries keep the ≤ 25 MiB streaming download path with `com.apple.quarantine`.

## Chat dynamic UI

`dynamic_ui` is immutable Message content under [tool rules](../systems/apps/salix_agent/lib/salix_agent/tools/dynamic_ui.ex); reads need Conversation authorization. Routers emit declarative `view` widgets directly; Workers keep full `ui.create`.
- Iframe: `comma-ui://runtime/`, `sandbox="allow-scripts"`, no preload, credentials, or same-origin. CSP blocks connections, nested frames, and forms; HTTPS images, styles, fonts, and scripts are allowed (no private data in URLs). Request hooks: `main/security.ts`.
- Electron strips Cookie, Authorization, and Referer (8 concurrent, 128 req/10 s per window; no byte/memory quotas).
- `comma.card` uses [card contract](../clients/packages/chat-contract/src/dynamic-ui/cardContract.ts). Mac and web run at most 3 frames.
- `comma.request` only proposes composer text; the user must send it. Widgets never poll APIs or create reminders; countdown zero does not prove delivery.

## Mini-app runtime

Mac and web; see [iOS](../clients/apps/apple/README.md#mini-apps) and [Android](../clients/apps/android/README.md#mini-apps). A [Mini App](architecture/DOMAIN_CONCEPTS.md#mini-app) runs in an opaque iframe (`sandbox="allow-scripts allow-forms"`) from `comma-app://runtime/` or `/app-runtime/`; CSP blocks network, nested frames, and form submission. Declared `usb`/`bluetooth` need a user gesture; browser grants belong to the Comma origin, not the app.
The [core broker](../clients/packages/core/src/miniapps.ts) binds every SDK call to the host-opened session and checks manifest, platform, guest rules, and grants before each effect. Device storage is per account, Workspace, and app.
`/a/<token>` serves with `no-store`, `no-referrer`, `noindex` and opens `#/apps/link/<token>`; Mac uses `<scheme>://apps/link/<token>`.

## SSH terminal client

Opt-in OTP SSH ([setup](development.md#ssh-terminal-development), [credentials](identity-security.md#ssh-account-access), [source](../systems/apps/comma_ssh/lib/comma_ssh/chat.ex)). It reuses desktop Router Conversations and creates no Router, Session, or Conversation. Commands: `/help`, `/workspace`, `/keys`, `/revoke KEY_ID`, `/resend`, `/quit`, Ctrl+D; `/stop` is unsupported. Nothing queues or resends automatically; an uncertain acknowledgment is never resent.
