# Notifications

Only participants of station web chats get these (Slack uses its own); the focused chat suppresses them; one replacement tag per chat. Kinds: `done` (turn ended and said something unread), `block` (`需要处理 · …`), `failed` (station's `⚠️` notice, `出错了 · …`), `message` (another person spoke while no agent works). Texts are one line; a notification opens `/o/<workspace>/<station>/<session>`.

## still.fail cloud

- `GET /v1/push/key` → `{ vapid }`; `POST /v1/push` (bearer) `{ kind: "web", endpoint, keys: { p256dh, auth } }` or `{ kind: "fcm", token }`; `DELETE /v1/push` `{ endpoint }` or `{ token }` (caller's own rows only). Signing out removes a session's registrations; 404/410 from a push service drops the device.
- `POST /v1/stations/notify`: headers `x-comma-station-station`, `x-comma-station-ts`, `x-comma-station-signature` (Ed25519 over `ember-station-notify-v1:<origin>:<station>:<ts>:<sha256 of the body, hex>`; same values in `x-ember-*`). Body `{ notices: [{ to, kind, session, thread, title, by, text, at }] }` → `{ sent }`; only members of the station's workspace receive. Comma's control plane takes the same body at `/v1/comma/stations/notify` signed under `comma-station-notify-v1` (`src/cloud/provider.ts`).
- Payload (Web Push `aes128gcm`, or FCM high-priority data with string values): `{ type: "notice", kind, title, body, tag, url, workspace, station, session, at }`.
- Secrets: `VAPID_PUBLIC_KEY`, `VAPID_PRIVATE_KEY`, `VAPID_SUBJECT` (`mailto:`), `FCM_SERVICE_ACCOUNT`; without VAPID `/v1/push/key` is 404, without the service account FCM is skipped.

## Station

`src/cloud/notify.ts` and `src/read/notices.ts` batch notices to the control plane; an unsendable batch is dropped; an unenrolled station sends nothing.
