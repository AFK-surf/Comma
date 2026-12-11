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
Live dictation: `POST /v1/comma/me/dictation/tickets` (full session; guests 403; 503 without `meetings.live_asr`) returns a one-minute single-use ticket. `GET /v1/comma/dictation?ticket=…` takes 16 kHz mono s16le PCM and `{"type":"end"}` and returns `partial`, `final`, then `done`. Limits: 2 sockets per member per node, 3 min audio, 5 min socket, 30 s silence. No audio is stored ([socket](../systems/apps/comma_web/lib/comma_web/dictation_socket.ex)).

## Chat dynamic UI

`dynamic_ui` is immutable Message content under [tool rules](../systems/apps/salix_agent/lib/salix_agent/tools/dynamic_ui.ex); reads need Conversation authorization.
- Iframe: `comma-ui://runtime/`, `sandbox="allow-scripts"`, no preload, credentials, or same-origin. CSP blocks connections, nested frames, and forms; HTTPS images, styles, fonts, and scripts are allowed, so resource URLs must not carry private data. Request hooks: `main/security.ts`.
- Electron strips Cookie, Authorization, and Referer and allows 8 concurrent and 128 requests per 10 s per window. No byte or memory quotas exist.
- `comma.card` is checked against the [card contract](../clients/packages/chat-contract/src/dynamic-ui/cardContract.ts). Mac and web run at most 3 frames.
- `comma.request` only proposes composer text; the user must send it. Widgets never poll business APIs or create reminders; countdown zero does not prove delivery.

## Mini-app runtime

Mac and web; see [iOS](../clients/apps/apple/README.md#mini-apps) and [Android](../clients/apps/android/README.md#mini-apps). A [Mini App](architecture/DOMAIN_CONCEPTS.md#mini-app) runs in an opaque iframe (`sandbox="allow-scripts allow-forms"`) from `comma-app://runtime/` or `/app-runtime/`; CSP blocks network, nested frames, and form submission. Declared `usb`/`bluetooth` need a user gesture; browser grants belong to the Comma origin, not the app.
The [core broker](../clients/packages/core/src/miniapps.ts) binds every SDK call to the host-opened session and checks manifest, platform, guest rules, and grants before each effect. Device storage is per account, Workspace, and app.
`/a/<token>` serves with `no-store`, `no-referrer`, `noindex` and opens `#/apps/link/<token>`; Mac uses `<scheme>://apps/link/<token>`.

## SSH terminal client

Opt-in OTP SSH ([setup](development.md#ssh-terminal-development), [credentials](identity-security.md#ssh-account-access), [source](../systems/apps/comma_ssh/lib/comma_ssh/chat.ex)). It reuses desktop Router Conversations and creates no Router, Session, or Conversation. Commands: `/help`, `/workspace`, `/keys`, `/revoke KEY_ID`, `/resend`, `/quit`, Ctrl+D; `/stop` is unsupported. Nothing queues or resends automatically; an uncertain acknowledgment is never resent.
