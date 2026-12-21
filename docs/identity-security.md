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
Sign in with Apple and Google: [AppleAuth](../systems/apps/comma_core/lib/comma/apple_auth.ex) and the Google path check signature, issuer, audience, single-use 5-minute nonce, and lifetime. Apple links an existing email only after mailbox OTP; Google links at once only an address it is the authority for (`gmail.com`, `googlemail.com`, or the `hd` Workspace domain), others after mailbox OTP.
A Watch pairs with a two-minute single-use grant from a full session. Parent revocation rejects paired sessions. APNs: [Native Apple clients](clients.md#native-apple-clients).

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

## OAuth IdP clients and hosted login

A first-party client is an AFK product. Admin sets `first_party: true` at create time only. The flag lives in `oauth_clients.metadata["comma_first_party"]`, which every authorize and token request reads from the database. A first-party client can use a reserved name (Comma, AFK) and up to 16 redirect URIs; a third-party client has 8 and cannot use a reserved name.

For a signed-in user, a first-party client gets a code without the consent page, also for `prompt=none`; `prompt=consent` still shows it. For every client, `prompt=login` and `prompt=select_account` go to the hosted login page. Without hosted login they answer `login_required` and `account_selection_required`. The authorize GET never ends a session. `prompt=login` accepts only a new email code: the page offers no Google, Apple, or "continue as". A logged-out `prompt=none` answers `login_required`. A third-party client always shows the consent page, and `prompt=none` answers `consent_required`.

The stashed request keeps its `prompt` (`comma_oauth_authorize_requests.prompt`). For `login`, the hosted page always asks for a new sign-in. A completed login, or the "continue as" choice for `select_account`, records the session id on the request. The resume GET consumes the request in one `UPDATE` only for that session. A stashed `consent` shows the consent page after login.

`comma.web.oauth_idp.hosted_login` (`COMMA_OAUTH_IDP_HOSTED_LOGIN`, default `false`) serves `/oauth2/login` on the primary issuer origin. A logged-out authorize request then goes there instead of `web_cookie_origin/login`, and the `comma_session` Cookie is set on the issuer origin. A dedicated issuer such as `auth.afk.surf` thus needs no cross-site Cookie. `comma.web.oauth_idp.brand_name` (`COMMA_OAUTH_IDP_BRAND_NAME`) names the pages; it defaults to `AFK` with hosted login, else `Comma`.

### Issuers

`comma.web.oauth_idp.issuer` is the primary issuer. Boruta signs it into every id_token, and the RPs already registered keep it. `comma.web.oauth_idp.additional_issuers` (`COMMA_OAUTH_IDP_ADDITIONAL_ISSUERS`, comma-separated; JSON array) adds other origins, for example `https://auth.afk.surf`. Each entry is a bare lower-case origin: HTTPS (HTTP only in local environments), no credentials, path, query, fragment, trailing slash, or default port (such as `:443`), and not the primary issuer. A bad entry stops startup.

- The request issuer is the request origin (lower-case host; `x-forwarded-proto` sets the scheme) if the list contains it. Any other origin gets the primary issuer. A request never chooses an issuer outside the list.
- Discovery derives `issuer` and all endpoint URLs from the request issuer. It sends `Cache-Control: public, max-age=600` and `Vary: Host`.
- The primary issuer keeps `hosted_login` and its brand. An additional issuer always serves `/oauth2/login` on its own origin, with `brand_name` or else `AFK`.
- A stashed request (`comma_oauth_authorize_requests.issuer`), a provider grant, and an authorization code (`oauth_tokens.issuer`) keep the issuer they were created at. `NULL` is the primary issuer. Login, provider callbacks, resume, consent, and the token exchange accept them only at that issuer. A code redeemed at another issuer is burned and answers `invalid_grant`.
- For an additional issuer, the token endpoint signs the id_token again with the same active key. Only `iss` changes.

### Relying party contract

Production uses `https://auth.afk.surf`; staging uses `https://auth-staging.afk.surf`. Never point a production RP at a staging issuer.

- Use authorization code with PKCE `S256`. The scope is exactly `openid email profile`. The IdP issues no refresh token and no `picture` claim.
- Use a single-use `state` bound to the browser (an HttpOnly `SameSite=Lax` Cookie, `__Host-` where possible) and a single-use `nonce`.
- Validate the id_token: RS256 only, signature from JWKS, `iss` equal to the configured issuer, `exp`, and `nonce`. `aud` must contain the client ID; if `aud` has more than one value, `azp` must equal the client ID. Cache JWKS for at most 10 minutes and refetch once for an unknown `kid`.
- `sub` (`usr_*`) is the stable key. An existing product maps `(issuer, sub)` to its user. It links by email only when `email_verified` is `true`, and never replaces an existing link.
- `email_verified` is `true` only for a registered account without a review login code. Comma Admins manage accounts. An RP that links privileged accounts by email trusts that boundary; a sensitive product can turn off email linking for them.
- First-party clients: a signed-in user gets a code at once; `prompt=none` answers `login_required` when signed out. Send `prompt=select_account` to switch accounts, `prompt=login` for a new sign-in, and `prompt=consent` for the consent page.
- Keep IdP settings separate from other OIDC settings. Use short timeouts and short negative caching for discovery and JWKS.

The page offers email code, Google, and Apple:

- Google needs `comma.google_auth.web_client_id` and `web_client_secret` (`COMMA_GOOGLE_WEB_CLIENT_SECRET`). Register `{issuer}/oauth2/login/google/callback`.
- Apple needs `comma.apple_auth.web_client_id` (Services ID), `team_id`, `key_id`, and `private_key` (ES256 PEM), or `COMMA_APPLE_WEB_CLIENT_ID`, `COMMA_APPLE_TEAM_ID`, `COMMA_APPLE_KEY_ID`, `COMMA_APPLE_PRIVATE_KEY`. Set all four or none. Register `{issuer}/oauth2/login/apple/callback`. The ID token audience must be the Services ID.

Security limits:

- Pages use no JavaScript, a deny-all CSP, `X-Frame-Options: DENY`, and `Cache-Control: no-store, no-transform`. `form-action` lists only the issuer, the configured providers, and the request's validated `redirect_uri` origin.
- Every form post needs a same-origin `Origin` and the stashed request's CSRF token. Only the resume GET consumes the handle.
- A provider redirect carries a single-use 10-minute grant ([OneTimeCredentials](../systems/apps/comma_core/lib/comma/auth/one_time_credentials.ex), purpose `oauth_idp_login`). Its id is the `state`; its secret is in its own HttpOnly `SameSite=Lax` Cookie `__Host-comma_oauth_login_<id>` (Path `/`, no Domain), so tabs never overwrite each other. A callback in a browser without that Cookie fails. Apple's cross-site `form_post` keeps `code` and `state` in a 60-second single-use grant; the same-origin GET gets only its handle, never the code.
- A callback checks the stashed request and client again before it exchanges the code, and again before it sets the session Cookie.
- Account resolution stays with [AppleAuth](../systems/apps/comma_core/lib/comma/apple_auth.ex) and [GoogleAuth](../systems/apps/comma_core/lib/comma/google_auth.ex). A first Apple login for an existing email needs mailbox OTP. Google links at once only when it is the authority for the email (`gmail.com`, `googlemail.com`, or the `hd` Workspace domain); other addresses need mailbox OTP. With `comma.auth.auto_create_users: false`, Google and Apple create no account, like email login; their provider APIs answer `403 signup_disabled`. Captcha and abuse challenges are not shown; the page asks for another method.
- The IdP publishes no `picture` claim: avatars are private.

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
ConversationActor enforces the automatic-message switch and repetition deduplication.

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
