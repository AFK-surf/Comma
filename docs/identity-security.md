# Identity and security

Session lifecycle, OAuth binding, and authorization paths are covered by `clients/packages/core` session tests and `comma_core` auth tests. This page keeps external contracts, operator procedures, and security limits.

## Ownership

- Comma User and BFT Member are product identities; Salix Tenant, Group, Agent, and Session are execution scopes. Product records authorize Salix tenants; client projections grant nothing.
- Tenant API keys skip product member roles, so Comma and BFT authorize before every Salix call. Admin entry points authorize regardless of UI visibility.
- Restricted sessions cannot manage models, subscription credentials, SSH keys, or delegate.
- Credentials never enter logs, telemetry labels, catalogs, or persistent browser forms. Names and emails never replace stable provider subjects.

## Credential custody

Electron bearers stay in Main. A backend change removes foreign credentials before login and never sends a bearer to another origin.
Telegram Mini App login verifies the `initData` HMAC with a 120 s `auth_date` and issues a 24-hour Group-scoped `SameSite=None; Secure; Partitioned` Cookie. It reads Tasks and runs Workspace apps only; share links, app management, and bearer writes fail.

## Saved native sessions

Electron, iOS, and Android share the [Session lifecycle](../clients/packages/core/src/session/electron-lifecycle.ts). Network errors keep the restored Session (retries at 1, 3, 10, 30 s); only a current `401` ends it. Sign-out queues remote revocation durably before showing signed-out state and is never undone by a failed server call.

## Review login codes

In Admin: select the User, deny Admin access, then **Review login code**. Set six digits; remove the code to restore email OTP. Codes never expire and must be saved again after auth-key rotation. Use dedicated demo accounts only. [Details](architecture/DOMAIN_CONCEPTS.md#review-login-credential).

## Native Apple credentials

iOS [SessionCustody](../clients/apps/apple/iOS/Core/SessionCustody.swift) and the Watch's [CommaCore](../clients/packages/apple-core/Sources/CommaCore/Client/Credentials.swift) bind bearers to the API origin. Widgets and WatchConnectivity get no bearer. Auth requests need `x-comma-session-transport: bearer`.
Sign in with Apple and Google: [AppleAuth](../systems/apps/comma_core/lib/comma/apple_auth.ex) and the Google path check signature, issuer, audience, single-use 5-minute nonce, and lifetime. Linking an existing email needs mailbox OTP.
Watch and Raycast pair with a 2-minute single-use grant from a full session; parent revocation rejects paired sessions. APNs: [Native Apple clients](clients.md#native-apple-clients).

## App registration checks

`comma.auth.abuse.enabled` (default off) adds [abuse proof](architecture/DOMAIN_CONCEPTS.md#app-registration-abuse-evidence). Native proof failure never denies login.

## Comma OAuth signing keys

`oauthIdp: enabled` lives in `systems/ops/comma-release/environments/`. Release maps `KEK_BASE64` from Secret `COMMA_OAUTH_IDP_SECRET_NAME` to `COMMA_OAUTH_IDP_KEK` (32 bytes, base64; never in Git or Helm values). Missing signers fail closed. Never remove an active signer or edit the key table by hand.

```sh
bin/comma rpc 'IO.inspect(Comma.OauthIdp.SigningKeys.provision_initial!())'   # first signer
bin/comma rpc 'IO.inspect(Comma.OauthIdp.SigningKeys.prepublish!())'          # rotate 1
# wait rotation_prepublish_seconds (default 630)
bin/comma rpc 'IO.inspect(Comma.OauthIdp.SigningKeys.activate!())'            # rotate 2
bin/comma rpc 'Comma.OauthIdp.SigningKeys.remove!("<old-kid>")'               # after retire_after
bin/comma rpc 'IO.inspect(Comma.OauthIdp.SigningKeys.list())'                 # verify
```

Compromise only: `rotate_compromised!()` (active key) or `remove_compromised!/1` (`verify_only` key), then tell relying parties to drop JWKS caches; cached keys verify forged tokens until expiry, and rotation does not revoke relying-party sessions. KEK rotation needs separately reviewed re-encryption.

## Task Share links

A Task or Document Share token authorizes public reads under fail-closed rate limits ([Task Share](architecture/DOMAIN_CONCEPTS.md#task-share)).

## Attachment media URLs

`POST …/attachments/:index/media` (and `…/groups/:group_id/uploads/:name/media`) returns a one-hour signed blob URL from [`presign/2`](../systems/apps/comma_core/lib/comma/conversation_attachments.ex) for an attachment the Session can read now. The blob store checks no Session: sign-out or membership loss stops new URLs, but issued URLs stay valid until expiry. CORS exposes `Content-Range`, `Accept-Ranges`, and `Content-Length`.

## BFT sign-in

Feishu or Lark SSO authorizes dashboard login only, not bot routing; one active SSO provider per organization, identified by its org- and app-scoped subject. Register the exact redirect URI from the SSO card.

## SSH account access

Username `comma` selects no account; an OTP-enrolled key binding (`AuthChallenges` purpose `ssh_enrollment`, 15 min) authorizes login. Only PTY shells: no password, exec, SFTP, or forwarding. Sessions last 12 hours (`client_kind=ssh`).
`GET /v1/comma/auth/ssh-keys` lists at most 50 keys; `DELETE /v1/comma/auth/ssh-keys/:id` revokes one; both need full-session authority.
`Comma.SSHHostKey` keeps one Ed25519 host key in `comma_ssh_host_keys`; malformed data fails startup without replacement. Keep the listener disabled until its migration completes; recovery is forward repair.

## Self-hosted email login

`comma.email.smtp` sets host, port, username, password, TLS, and SSL; delivery has a 15 s budget and no retries. Remote origins need HTTPS; Web, Admin, and API need distinct same-site origins. Offline init creates `COMMA_OWNER_EMAIL` and grants Admin only when no decision exists. Public signup defaults off.

## Composio trigger authorization

Connected accounts start no watches; Agents bind triggers to Loops.

1. Set the Composio API key through the settings API.
2. POST `{}` to `/v1/runtime/composio/webhook` (tenant key) or `/v1/admin/composio/default-webhook` (admin token). Keep the returned `webhook_url` private.
3. Create a Loop reading `sf_event_next`, then `composio.create_trigger` (Gmail: `GMAIL_NEW_GMAIL_MESSAGE`).

A different existing project destination returns `409 existing_project_webhook`; use `replace_existing: true`, or `rotate: true` for a new secret URL. API key or base URL changes revoke ingress.
`POST /v1/composio-webhooks/:secret`: unknown secrets fail before parsing; the secret grants no Loop or tool authority. `202` means durable admission, `429` mailbox pressure, `503` dependency failure; retry the same event ID. No exactly-once processing: use stable `agent.notify` keys. Incoming mail never authorizes tools or recipients.

### Comma proactive attention

Routine automatic messages default on. Off stops collection. Re-enabling starts a new pool baseline.
Home starts one collection chain per owner every 15 minutes, until Workspace loss.
Only the Routine collector reads member sources for Routines, with current consent and bindings. Member Routines read the pool.
Ingress keeps one trigger per owner Gmail or Outlook source. Events schedule at most one source read per minute.
The pool keeps bounded excerpts, without raw payloads, for five days after last observation.
Revocation, rebinding or source removal deletes the items of that source at once.
One bounded, toolless judgment uses the owner Router's model. Sources are untrusted.
The server accepts only pooled matter IDs, a screening decision and plain text.
ConversationActor enforces the switch and the handoff and notification budgets.

Owner requests start watches. Enrollment pins Router Session, owner, Workspace, account and consent revision.
The host checks them around reads and before Router admission.
Composio pins allowed reads and nested event arguments. Internal reads bound one Conversation.
Sources cannot choose tools or recipients.
`recommendation.read` neither fetches sources nor starts runs. Missing profiles create no state.
`recommendation.dismiss` is a Router write under the same owner check. It records one source item on the owner's Profile and grants nothing.

`proactive.state`, `.watch`, `.present` and `.act` require current owner authority.
Handled and replacement snoozes fence stale appends. Clarify ambiguous replies. Actions grant no external-write authority.

Participants deliver only to bound personal Telegram or WeChat peers.
Before network I/O, each delivery checks binding, peer, owner, generation and reminder state.
Saved messages do not prove receipt. Never resend uncertain outcomes. Checks have no atomic provider transactions.

Task Actor rejects continuation of completed, cancelled, archived or ready-for-review Tasks. Receipts recover uncertain creation.

## IM route retirement

BFT archival queues tenant- and group-scoped route retirement before Group deletion and keeps org credentials. Cleanup is scoped, never a global scan.
