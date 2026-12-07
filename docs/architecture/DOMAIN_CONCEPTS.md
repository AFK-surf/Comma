# Domain concept inventory

Read this inventory before adding a domain entity or another representation of one.
Reuse an existing concept unless a distinct identity, ownership, or lifecycle requires a new entity.
If a new entity is necessary, update this inventory in the same change.

This inventory describes current Comma, Salix, and Bridge For Teams (BFT) concepts.
It does not authorize the proposed entity consolidation or rename existing APIs.
The sections group related concepts for navigation, not new services or database boundaries.
A concept can be an entity, value, relationship, command, or projection. It does not necessarily need a table.

Use [the product model](PRODUCT_MODEL.md) for detailed cardinalities and workflow semantics.
Use [the documentation index](../README.md) for current contracts.
Implementation and direct tests establish current behavior, not the existence of a name in this list.

## Maintenance contract

Before introducing an entity:

1. Find the nearest concepts below and inspect their owners.
2. Prefer an existing entity, relationship, value, or explicit projection.
3. Explain why those options cannot represent the required behavior.
4. Document the new entity's identity, scope, owner, lifecycle, and relationships in this inventory.
5. Add implementation links and distinguish authoritative facts from references or projections.
6. Update affected entries when renaming, merging, retiring, or changing ownership of existing concepts.

Do not create a second authority for an existing fact under a new name.
A different page, transport, provider, DTO, or storage layout alone does not require a new domain entity.
Preserve authorization, data ownership, and product-specific cardinalities when reusing concepts.
Calling stored data a projection does not authorize its deletion.

## 1. Identity and scope

| Concept | Meaning and boundary |
| --- | --- |
| User | A product identity that signs in and requests work. Comma and BFT own their respective users. A Comma `guest` User is a throwaway identity for [guest mode](#guest-mode). It never becomes a registered User. A Comma User holds the app language (`en` or `zh-CN`): a value on the User, not a device setting. Every signed-in device and server-written text (Routine, proactive messages, reminders, Telegram cards) follow it. A device keeps a local copy only to render before sign-in. |
| Login Identity | An authentication identity associated with a product User. It is not an Agent or an external message sender. |
| Auth Session | Login credentials, expiry, and access scope. It is not an Agent Runtime Session. |
| Workspace | Comma's authorization scope and product entry to its current Agent work scope. It also references billing and Drive resources. A `guest` Workspace has only a Router agent and shares the guest Tenant. A `standard` Workspace also starts with its Router alone; its Tasks run on its Group's Task agent. The stored default Worker id of older Workspaces is no longer read. |
| Owner / Membership | A user's authority within a product scope. It is not Conversation participation. |
| Tenant | The Salix isolation scope. Comma Workspace and BFT Organization store their respective Tenant mappings. Its existing config records own [Slack command templates](../../systems/apps/salix_im/lib/salix_im/slack_command_templates.ex); Apps copy these values without inheritance. The record's optional `product` value names its creator: `comma` (a Workspace or a guest Tenant) or `cft`. A Tenant made in Salix itself (dashboard, admin API, scripts) has none. The creator sets it, or [Tenants.ensure_product/2](../../systems/apps/salix_web/lib/salix/control/tenants.ex) sets it once when it is absent; the admin PATCH cannot change it. The [Tenant directory](../../systems/apps/salix_store/lib/salix_store/tenant_directory.ex) is a PostgreSQL search projection of the S3 records for the dashboard's Tenant list, filled for older Tenants by the [post-rollout backfill](../../systems/apps/salix_web/lib/salix_web/migrations/tenant_directory_backfill.ex); it adds no entity. |
| Group | A Salix Agent work scope within a Tenant. Comma Workspace references its current Group and generation. The Group owns its outbound SSH client key and trusted SSH host keys (see [Outbound SSH Session](#outbound-ssh-session)). Its Agents may start the Group's Cloud VM and place Tasks there while the Group can have one and it is not retired ([CloudVM.allowed?/1](../../systems/apps/salix_agent/lib/salix_agent/cloud_vm.ex)); no Group, Workspace, Project or Agent has a Cloud VM switch (product decision, Yue Wu, 2026-10-26: a Group whose Tenant has a VM provider, or whose VM is on an Agent VMM Host, may use its Cloud VM, a Group whose switch was off included; a switch that forbids cloud execution would be a new one). The record's `cloud_vm_retired` is written when the Group is created where sandboxes are set up, on every Group by the [Cloud VM cutover](../agent-runtime.md#cloud-vm-cutover), and on the Groups of a deleted account's Workspaces ([Groups.retire_cloud_vm/2](../../systems/apps/salix_web/lib/salix/control/groups.ex)). |

Owners and entry points:
[Comma accounts](../../systems/apps/comma_core/lib/comma/accounts.ex),
[Workspace and Membership](../../systems/apps/comma_core/lib/comma/data/schemas.ex),
[Workspace authorization](../../systems/apps/comma_core/lib/comma/workspaces.ex),
[BFT Organization](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/organization.ex).

The shared [native Session lifecycle](../../clients/packages/core/src/session/electron-lifecycle.ts) owns Auth Session recovery for Electron, iOS, and Android. Each host keeps its bearer and gate: Electron [Main](../../clients/apps/electron/src/main/modules/session/session-host.ts), iOS [SessionCustody](../../clients/apps/apple/iOS/Core/SessionCustody.swift), and the Android host. A saved Session opens its account cache before the background network check. See [native session recovery](../identity-security.md#saved-native-sessions).
A configured backend change removes credentials for other origins before login, without changing server sessions or unrelated profile data.

A native device can keep other accounts signed in beside the one in use. Each kept account is an ordinary Auth Session whose credential the host keeps beside the active one (`kept` in the host's credential store, at most seven). This adds no entity: one Auth Session per account is in use at a time, and the core opens only that account's cache.
Add account moves the active credential to the kept list without revocation, then shows sign-in.
Switching swaps a kept credential with the active one, restores its Session from storage, then checks it with the server. A `401` on that check signs out only that account.
A new sign-in to a kept account replaces its credential and queues the old one for revocation. Signing out a kept account queues its credential for revocation.
The core keeps the account cache of a kept account and deletes the cache of an account that is no longer signed in on the device ([Session](../../clients/packages/core/src/session.ts)).
Notifications, the Desktop Connector and other background work follow only the account in use. iOS unregisters push for the account it sets aside. The web keeps one Cookie Session and has no kept accounts.

Native Apple login reuses [Login Identity](../../systems/apps/comma_core/lib/comma/accounts/identity.ex) with `provider=apple`, Apple's issuer and token subject.
[AppleAuth](../../systems/apps/comma_core/lib/comma/apple_auth.ex) verifies Apple's keys, client ID, nonce and token lifetime.
Existing emails require OTP before linking. [AuthChallenges](../../systems/apps/comma_core/lib/comma/auth_challenges.ex) owns expiring, single-use nonce attempts and linking codes.
[SessionPairing](../../systems/apps/comma_core/lib/comma/session_pairing.ex) uses the same challenge owner for a two-minute grant.
A full session delegates the grant to a Watch ([WatchPairing](../../systems/apps/comma_core/lib/comma/watch_pairing.ex)) or to the Raycast extension ([RaycastPairing](../../systems/apps/comma_core/lib/comma/raycast_pairing.ex)).
The grant creates an ordinary [Auth Session](../../systems/apps/comma_core/lib/comma/accounts/auth_session.ex) with `parent_session_id`.
Parent revocation rejects grants and child sessions. Natural parent expiry does not expire an issued child session.
The Raycast grant travels in a link that any app can open. The extension starts the pairing with the SHA-256 of a verifier it keeps, and the exchange needs that verifier.
The Raycast session has `client_kind=raycast` and `auth_method=raycast_pairing`. This adds no User, Device, or Session identity.
A Message can carry `client_entry=raycast` in its metadata when the desktop app sends words that a Raycast link put in its draft. It is a display hint with one allowed value. It grants no authority.
[CommaCore](../../clients/packages/apple-core/Sources/CommaCore/CommaClient.swift) owns each app's Keychain credential and stale-response fence.

APNs targets are delivery-credential projections of Auth Session and Workspace, not compute Devices or new Task identities.
[Notifications](../../systems/apps/comma_core/lib/comma/notifications.ex) owns each session/kind slot, token rotation, authorization and expiry. Re-registering a `device` token retires older Sessions' `device` rows for that `(environment, bundle_id, token)` so one physical installation does not receive duplicate alerts.
A registration ID correlates token updates and deletion. It grants no authority. Revoked sessions and inaccessible Workspaces/Tasks reject delivery.
Activity clients can allocate this existing UUID before POST and retain it until the enrollment or deletion settles.
This addresses a committed registration whose response was lost. It does not create a version, ordering authority or new credential.
The server still authorizes the Session/kind slot. UUID collisions cannot replace another Session's target.
The client serializes HTTP settlement and exact-ID deletion. The UUID recovers a committed POST with a lost response; it does not fence a server request that has not committed. HTTP timeout is not proof of server termination, so this transport claims no end-to-end linearizability.
Each projection records a validated main-app bundle ID, APNs environment, and alert locale. These values create no new app or Device identity.
Ordinary alert intent remains installation-local. The current Auth Session owns its `device` slot, including explicit opt-out and legacy reconciliation.
Missing Tasks do not revoke this Session-owned address. Group index rebuilds update the aggregate Activity without creating a Task alert.
[NativePush](../../systems/apps/comma_core/lib/comma/workers/native_push.ex) re-reads owner facts and sends bounded APNs projections.
[TaskActivityCoordinator](../../clients/apps/apple/iOS/TaskActivityCoordinator.swift) displays one Workspace activity with the two latest running or attention Tasks.
The source is the existing Group and its canonical Conversations, regardless of message provider or client platform.
[TaskActivityProjection](../../systems/apps/salix_im/lib/salix_im/task_activity_projection.ex) reads the two latest eligible Tasks from canonical PostgreSQL rows.
Conversation owner transactions update their status and timestamps. The foreground API and APNs use the same indexed query.
There is no separate display index or rebuild lifecycle.
Live Activity title/status/timestamps mirror Conversation facts. Apple owns presentation and lifetime. Widgets and notifications cannot change Task status.
`tasks_v1` identifies the aggregate transport schema, not a new Task version or authority. Legacy token rows remain without incompatible delivery.
The aggregate-target migration uses the existing online expand phase, with old runtime read/write compatibility explicitly false.
Mixed server versions can reject enrollment or remove a new activity address. This does not alter canonical Tasks, Messages or Auth Sessions.
After server rollout and client upgrade, foreground registration restores update addresses. Preserved push-to-start addresses also permit background recovery.
The iOS app delegate starts restoration of the Keychain-owned Session and existing Workspace on a background launch without a SwiftUI scene.
The account/origin-local selected Workspace ID is a hint, validated against the bounded authorized list. An ActivityKit scope can supply a first-upgrade hint; a late Activity cannot override a saved selection.
This path opens no chat pane or SSE connection, creates no Workspace, and acknowledges no Router Message.
Foreground invalidations share one refresh worker per selected Workspace, with at most five batches per second. A later invalidation fences an in-flight Activity read and schedules a successor.
After each paginated recovery sweep, the listener waits 60 seconds. An unacknowledged remote start becomes eligible for retry after 120 seconds. APNs still controls device presentation.
Dismissal suppresses the same Task ID cohort. Changed candidates or normal activity expiry permit renewed tracking.

[LiveStatuses](../../systems/apps/comma_core/lib/comma/live_statuses.ex) owns the generalized `live_status_v1` Live Activity projection (`comma_live_statuses`) and its Auth Session-owned APNs delivery targets (`comma_live_status_targets`).
`tasks_v1` is insufficient because it projects only the two latest Salix Tasks per Group and cannot carry real-world or non-Task ongoing states (ride-hailing, delivery, flights, trains, parcels, pickup queues, timers, progress) with per-item keys, ETA countdowns, steps, and alert deduplication.
Identity is `(group_id, live_key)` scoped to a Comma Workspace Group; at most 5 active (`active`/`attention`, non-expired) items per Group.
Router, Worker, and Background Loops mutate it through [Tools.LiveActivity](../../systems/apps/salix_agent/lib/salix_agent/tools/live_activity.ex) -> [LiveActivityTools](../../systems/apps/comma_web/lib/comma_web/live_activity_tools.ex), which never grants guest access.
Target rows are keyed by `(auth_session_id, kind, live_key)` in `comma_live_status_targets` rather than `comma_notification_targets` because running pods depend on `comma_notification_targets`'s table-level `UNIQUE (auth_session_id, kind)` for `tasks_v1` `ON CONFLICT` and single-row `push_to_start` lookups, whereas `live_status_v1` requires up to 5 concurrent per-key `live_activity` targets plus its own `LiveStatusAttributes` `push_to_start` target per session without an incompatible online unique-index migration; both share lease, session/group authority, APNs send, and revocation logic through [Delivery](../../systems/apps/comma_core/lib/comma/notifications/delivery.ex), and fan out in pages of 100 via [LiveStatusPush](../../systems/apps/comma_core/lib/comma/workers/live_status_push.ex).
User dismissal or stop suppresses that `(live_key, started_at)` instance on the session's `push_to_start` target; restarting the key after terminal end or expiry creates a newer `started_at` and permits renewed tracking.

[RouterNotifications](../../systems/apps/comma_core/lib/comma/router_notifications.ex) projects unread replies from the existing canonical Router Conversation.
The Workspace owner retains the observed/read Message positions, counts, and bounded latest reply preview (at most 140 characters) in `Workspace.router_notification_state`.
`comma_router_notification_messages` retains unread canonical Message IDs, sequence positions and count ordinals, without message content or credentials.
These rows have no independent Message lifecycle. Exact canonical read acknowledgments advance the durable read position and remove covered projection rows.
Enrollment establishes a history baseline. Each reconcile reads at most 100 new Messages. An owner job continues larger backlogs.
Visible Router replies include canonical provider assistant receipts. Inbound, hidden and tool Messages do not count.
Auth Session device targets retain their last accepted Router sequence and absolute badge count. Read acknowledgments fan out badge updates.
The active unobscured Home marks only displayed committed Messages read. Task sheets and background delivery preserve unread state.
For a saved opt-in with explicit OS authorization, iOS requests the complete alert/sound/badge options once after upgrade. The saved fact records a request, not permission. Current OS settings still control presentation.
Unknown intent, opt-out, denial, and provisional authorization do not trigger this automatic request.
Reuse is sufficient because these projections have no independent account, Task, Message or execution identity.

Telegram Mini App access reuses [Auth Session](../../systems/apps/comma_core/lib/comma/accounts/auth_session.ex) with `session_source=channel_task_panel`. Its `channel_subject` is the verified Telegram user ID; Workspace and Group fields scope a 24-hour, read-only cookie. The current [Telegram link](../../systems/apps/comma_core/lib/comma/telegram_links.ex) owns the expected connection ID. [TelegramMiniAppAuth](../../systems/apps/comma_web/lib/comma_web/telegram_miniapp_auth.ex) checks it on every read and returns 401 if the connection changed, so a reconnect cannot revive a cookie from before disconnect. Task reads use the existing [Conversation](../../systems/apps/comma_core/lib/comma/conversations.ex) kind check; a panel cookie cannot read Router chat. This adds no User, Task, or Session identity.

Telegram Task review cards reuse the existing provider Participant and status delivery. At Task creation, [TaskConversationInput](../../systems/apps/salix_im/lib/salix_im/task_conversation_input.ex) asks the product adapter for the Workspace owner's bound private chat and, for a Task whose `metadata.origin.provider` is `telegram`, adds one `task_status_personal` Participant. A Task asked for elsewhere (Lark, Slack, the app) sends no card, also when it holds that Participant from before this rule. It subscribes to all status events and to no Messages. Only review, escalation and failure send new cards. Intermediate states retire the previous card, so a later review round sends a new card. [TelegramTaskCards](../../systems/apps/comma_web/lib/comma_web/telegram_task_cards.ex) authorizes each send against the current [Telegram link](../../systems/apps/comma_core/lib/comma/telegram_links.ex) and never resends an uncertain card. Its card, latest-card and change-prompt records are disposable interaction state. Reads reject a card after 14 days and a prompt after 24 hours. No job deletes the records. They hold IDs and the carded review version, never authority. A Task that stays in one attention status keeps one live card. The card records the end of its attention interval before an edit, so failed retirement cannot suppress a later review. Retirement clears the latest-card pointer only after a successful edit. Transient edits of a known message use the Participant owner's existing three-attempt budget. Exhaustion retains the failed delivery and card target. Ordered Participant delivery completes that budget before it processes a later card. Each click re-resolves the sender and calls `Comma.Conversations.accept_task_review/5` or `send_message/5`, so the Conversation owner keeps Task status and the Mini App stays read-only. This adds no Task, status, or card identity.

Native Slack, Feishu and Lark Task cards reuse one provider Participant with `role_label: "task_card"`. [TaskCardProjection](../../systems/apps/salix_im/lib/salix_im/task_card_projection.ex) owns the shared projection. It holds the title, lifecycle, latest public output and the last three visible Messages. [SlackTaskCard](../../systems/apps/salix_im/lib/salix_im/slack_task_card.ex), [FeishuTaskCard](../../systems/apps/salix_im/lib/salix_im/feishu_task_card.ex) and [LarkTaskCard](../../systems/apps/salix_im/lib/salix_im/lark_task_card.ex) own only the provider address, layout and write evidence. The Conversation owner keeps Task status. This adds no Task, status, or card identity.

Tasks of one Router that answer the same Slack, Feishu or Lark thread share one card. The thread comes from each Task's server-written `task_reply_source`. The first Task's card is the anchor. A later Task of the thread gets a member card Participant (`rollup_anchor` in its payload) that never writes to the provider. A member delivery that changes the member's title, lifecycle or one-line summary appends one `provider.output` event to the anchor Participant, and the anchor renders all rows on its one message: `N parallel tasks (done/N done)` and one line per Task. Only the anchor's ordered delivery writes the message, so its receipts and quarantine apply. The anchor lookup reads one page of 20 active Tasks and the participant pages of at most 12 of them. The anchor keeps at most 32 member rows and shows 12. Thread messages still go to the Router; no Task is bound to the thread. This adds no Task, status, or card identity.

QQ cannot edit messages, so [QQTaskCard](../../systems/apps/salix_im/lib/salix_im/qq_task_card.ex) uses the same kind of Participant (target key `qq_task_card`) to send a new Markdown card for each visible state change; the delivery receipt suppresses repeats. [TaskWorkerWatch](../../systems/apps/salix_im/lib/salix_im/task_worker_watch.ex) reuses its Session Activity subscription for working and blocked notices, and the Conversation owner checks the current Worker Session before appending one. An ambiguous send is not replayed, because QQ has no receipt lookup.

The Feishu and Lark card is one interactive message that replies to the source message. It shows the title, status and model only, not the Worker's Messages: the Router answers the source with the result, so the card does not repeat it. Later deliveries update it in place. A new post replaces a recalled, deleted or expired card once. Before the first post, the publisher reads the source message and rejects a `chat_id` that does not hold it. The card does not record thread participation or bind the thread to the Task. Feishu Task cards add no Router reply obligation, because the verified kernel fences only Slack card obligations.

Feishu and Lark thread hand-over reuses an ordinary provider Participant (`role_label: "feishu_thread"` or `"lark_thread"`, target: connect, chat and thread). `feishu.bind_thread_to_task` and `lark.bind_thread_to_task` let the Router that created a Task bind one group thread to it. The binding record (`ctl/im_feishu_thread_bindings/`, `ctl/im_lark_thread_bindings/`) is a routing fact of `(Group, connect, chat, thread)`, owned by [ProviderThreadTaskBinding](../../systems/apps/salix_im/lib/salix_im/provider_thread_task_binding.ex). It names one Task for good: the same Task again returns `exists`, another Task is refused. It records the thread's root message, which the Participant's replies answer. While it is active, [ProviderHTTP](../../systems/apps/salix_im/lib/salix_im/provider_http.ex) and [LarkInbound](../../systems/apps/salix_im/lib/salix_im/lark_inbound.ex) append each person's message of the thread to the Task with the Router input's source ID, and the Router gets none. A control command still enters the Router funnel. The Participant and the supervision link are ensured with every message. `feishu.leave_thread` and `lark.leave_thread` expire the existing thread-participation mark; a later bot reply into the thread renews it. The same mark of `(connect, chat, id)` also names a group message the bot sent (`om_`), so a quote reply or a thread opened under it follows without a mention, and a group the bot created (`oc_` as its own id), so a person's message there follows without a mention. A thread opened under a marked message gets its own mark, and a left thread stays left. This adds no Task, Conversation, or Participant identity.

Feishu sends no message-metadata event, so the API response is the only write evidence. Each post sends a `uuid` from the card identity and the message that it replaces. Feishu sends at most one message per `uuid` in one hour. After an ambiguous post, the runtime replays the same `uuid` and adopts the returned address. If the replay cannot prove the address within 50 minutes, the runtime quarantines the card. It never posts a second card for the same address.

The account scope and Agent work scope are distinct responsibilities.
Comma presents both through Workspace. BFT separates Organization from Agent Swarm.
These mappings do not make their IDs interchangeable.

### Review login credential

The existing Comma User owns one optional `review_login_code_hash` value. This is not a new User kind or Login Identity.
Accounts owns the User. Admin sets, replaces or clears the credential through the existing audited user update.
`review_login_code` accepts six ASCII digits, `null` to clear, or omission to preserve.
Setting requires a registered User with explicit Admin `deny`. Admin grants are refused while the credential exists.
Both writes lock the User. Credentials never enter public User DTOs, logs or audit content. Admin returns configuration status only.

The database stores an HMAC under the existing auth secret with a separate purpose prefix.
The deployment key protects database-only reads from offline enumeration, not combined database/key compromise.
The credential has no expiry. Auth-key rotation requires saving the code again. Releases do not provision credentials.

AuthChallenges issues a normal expiring, single-use email-login challenge with a server-owned review marker and User binding.
Only that marker selects the review verifier. Review requests skip mail and its circuit check but retain all request/attempt limits.
Verification reads the User's current hash and email before issuing a normal Auth Session with `auth_method=review_code`.
Replacement/removal rejects old pending challenges, not verification already admitted concurrently or sessions already issued.
Clearing restores random email OTP and preserves Admin deny. Existing session revocation remains separate.
Ordinary users retain random OTP. Apple/Google linking and SSH enrollment still require mailbox proof.

Implementation: [User](../../systems/apps/comma_core/lib/comma/accounts/user.ex),
[Admin](../../systems/apps/comma_core/lib/comma/admin.ex),
[AuthChallenges](../../systems/apps/comma_core/lib/comma/auth_challenges.ex),
[HTTP/Redis regression](../../systems/apps/comma_web/test/review_login_test.exs).


### App registration abuse evidence

[Abuse](../../systems/apps/comma_core/lib/comma/auth/abuse.ex) protects hosted app email-code requests and new Google or Apple User creation.
Enforcement requires `comma.auth.abuse.enabled: true`. The default is false. `Abuse.enforced?/0` owns this hosted-mode decision.
With enforcement off, web, Electron and native callers without `native_proof: true` keep the original login flow.
Opted-in native callers collect PoW and platform proof through a native challenge with `enforce: false`.
That challenge needs no configured provider. Missing Apple environment or Play project number stays absent.
Observation logs a bounded outcome and admits the action even when proof, context, secret or expiry checks fail.
Challenge, continuation setup, store and extra request-limit failures also admit the original business operation.
Observation never selects CAPTCHA. Normal OTP, OAuth and continuation authentication still fail closed.
Logs contain only action, platform, provider, mode, verdict and PoW/proof stage enums. They contain no raw identifiers, email, IP or proof material.
It does not change User, Login Identity, Auth Session or gift authority. Returning identities and linking do not repeat the check.
The new checks apply after serving replicas converge. Older replicas retain their prior admission policy during rollout.
SSH enrollment and other unnamed creation paths keep their current contracts. This is not a universal registration boundary.
Self-hosted mode uses the existing product-mode decision. Missing hosted configuration never selects it.

The existing [OneTimeCredentials](../../systems/apps/comma_core/lib/comma/auth/one_time_credentials.ex) owner stores abuse challenges and OAuth registration continuations.
Both expire after five minutes and retain purpose, consumption and existing peer-limit authority.
Challenges bind the API origin, action, normalized email, platform and exact continuation ID.
The server consumes the abuse challenge before proof verification. Enforced native failure issues a new CAPTCHA-only challenge from that saved context.
When enforced, only accepted proof permits continuation consumption. Account and identity resolution then runs again before creation.
The continuation keeps verified claims and original client context, without raw provider tokens.
`POST /v1/comma/auth/email/login` accepts platform and abuse evidence.
When enforced or native collection is requested, missing proof returns HTTP 428 with `captcha_required` or `native_proof_required`.
The successful mail and OTP payloads stay unchanged. OTP completion needs no second abuse proof.
New OAuth registrations return an opaque `registration_continuation` beside the challenge.
`POST /v1/comma/auth/registration/complete` accepts that credential and abuse evidence, then reuses the original verified claims and client metadata.
Enforced abuse dependency failure returns HTTP 503 `auth_abuse_unavailable`. Existing rate limits retain HTTP 429.
The shared client core sequences web and Electron CAPTCHA, native proof, and CAPTCHA fallback. The local chain runs the core, Main session host and Router from the same checkout.
No challenge peek, signed acceptance receipt, second claim store or retry ledger exists.
Redis consumption, delivery and PostgreSQL commits are not atomic. An uncertain response can need a fresh bounded attempt.

Enforced mobile admission requires a 12-bit PoW and independent platform proof. Labels and PoW alone cannot authorize an enforced action.
Proof bytes are UTF-8 `comma-abuse:<id>:<secret>`. Apple receives their SHA-256 digest. Play receives its unpadded base64url encoding.
PoW hashes those bytes, a colon and a decimal nonce of 1 to 20 bytes.
The client bounds solver work. Twelve bits is an initial setting, not a mobile latency guarantee.
Turnstile verifies success, the configured API hostname, action and challenge ID in `cdata`.
Its public page URL contains only that ID and action. The core keeps the secret and continuation.
Clients bind completion to the current source window, exact API origin and operation. The page has no bearer or native bridge.

[AppleKey](../../systems/apps/comma_core/lib/comma/auth/abuse/apple_key.ex) owns reusable verification material that cannot fit a one-time challenge's TTL.
Its key ID identifies cryptographic material, not a User or Device. Scope is the exact normalized auth email target, app and proof environment.
It stores the existing auth email fingerprint, P-256 public key and last accepted assertion counter, without private keys or raw proof tokens.
[Apple](../../systems/apps/comma_core/lib/comma/auth/abuse/apple.ex) enrolls verified material and atomically accepts only a greater counter under the same target binding.
Repeat enrollment never resets a known counter. Key loss selects CAPTCHA and never invalidates an Auth Session.
Keys stay until exact-target cleanup or explicit auth retirement. There is no idle expiry or key-count capacity policy.
Email change and due account deletion remove current-fingerprint rows only. Other accounts' rows remain.
The fingerprint uses `auth.rate_limit_secret`. After rotation, old rows cannot match the current fingerprint and can remain stored.
Restoring the old secret can restore that match. Cleanup does not promise erasure, anonymization or permanent revocation of historical material.

[AppleVerifier](../../systems/apps/comma_core/lib/comma/auth/abuse/apple_verifier.ex) uses maintained CBOR, OTP path/signature validation and an OTP-compiled nonce ASN.1 schema.
The Apple root is private to verifier composition. Tests replace only that root with generated signed fixtures.
The adapter checks chain, validity through SystemsClock, certificate nonce, key ID, App ID, environment, initial counter and credential ID.
It verifies later signatures and increasing counters. It adds no binary-version allowlist or validation-category admission rule.
The evaluated Rust `appattest` SDK did not expose its counter or accept caller-selected time/environment, and constrained assertions to 37 bytes.
Its handwritten DER decoder would also require a separate adapter or fork. The narrow OTP adapter avoids that extra runtime boundary.

[Play](../../systems/apps/comma_core/lib/comma/auth/abuse/play.ex) obtains its bootstrap token explicitly from GKE metadata through Goth.
The existing runtime Workload Identity owns that bootstrap. It is sent only to Google's IAM Credentials API.
`comma.auth.abuse.play.decoder_service_account` selects the target service account without a private key or environment credential override.
[IAM `generateAccessToken`](https://docs.cloud.google.com/iam/docs/reference/credentials/rest/v1/projects.serviceAccounts/generateAccessToken) issues its token with the sole `playintegrity` scope.
Only that minted token reaches the Play decoder. The path has at most three bounded HTTP calls, without retry or token caches.
[Goth's metadata source](https://goth.hexdocs.pm/Goth.Token.html#fetch/1) cannot impersonate or change scope.
Its workload-identity source requires an external subject-token and STS exchange first.
The [Google Elixir API repository](https://github.com/googleapis/elixir-google-api) is archived and no longer maintained.
The narrow IAM REST adapter reuses the existing HTTP owner and avoids a new runtime, credential identity or federation configuration.
Missing permissions or provider configuration keep the existing observation and enforcement outcomes. They do not add a startup gate.
It checks request hash, package, release signing certificate, token age, `PLAY_RECOGNIZED` and `MEETS_DEVICE_INTEGRITY`.
Play licensing, minimum versions and strong-integrity verdicts are not additional requirements.
Unrecognized builds use CAPTCHA when enforcement is enabled. Observation still admits the action.
Proof calls have no automatic retries. Each HTTP call has a three-second connection budget, three-second receive budget and 64 KiB response bound.
Apple evidence is at most 24 KiB encoded, Play tokens 16 KiB, CAPTCHA tokens 2 KiB, and action credentials 200 bytes each.
Only named request, input and work bounds apply. There is no appliance, User or key-count reservation.
Local tests exercise cryptography and scripted independent provider replies. Real Apple and Play verdict acceptance still requires real devices and provider setup.

### Product analytics projection

[Comma.Analytics](../../systems/apps/comma_core/lib/comma/analytics.ex) projects existing Users and activity to PostHog.
The User ID remains the person identity. Canonical email is a server-owned person property, never an event property.
Website and web app first touch use the SDK anonymous identity until the session authority identifies an existing User.
The shared [attribution policy](../../clients/packages/analytics/src/index.ts) stores only bounded public campaign fields.
PostHog owns no account, authorization, Task, or financial lifecycle. Reuse needs no new domain entity or durable activity ledger.
The bounded activity queue is volatile. A unique Oban job owns the profile-scan cursor and next due time.
Source facts remain with their existing owners. Profile sweeps emit no registration events.
Task events name where a Task runs (`task_kind`: coding, sandbox, station or cloud), its runtime and model, its status and duration.
An ended Task (completed, cancelled or failed) gets one [unique Oban job](../../systems/apps/comma_web/lib/comma_web/task_ended_analytics.ex) per status version. For a sandbox Task, the job adds the token use, change totals and pull request state that the Task's Workload `facts` held last.
Task events never carry a title, Message, repository, branch or pull request.
[Export](../../systems/apps/comma_core/lib/comma/analytics/export.ex) rechecks registered Users and configured exclusions before delivery.
Guest placeholders and BFT identities are excluded. See [operations and loss limits](../observability.md#comma-product-analytics).

[BridgeForTeams.CftAnalytics](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/cft_analytics.ex) projects the Comma for Teams paid signup funnel (`cft_` events) to the same PostHog project.
Reuse of the Comma User identity is insufficient: a buyer has no account until payment converges.
The existing Teams purchase ID (the signup session's `teams_purchase_id`, which becomes the Organization ID) is the distinct ID, owned by `BridgeForTeams.PaidSignup`.
The projection adds no entity and no durable state: the controller reports the form, checkout and return; payment convergence reports the first paid signup.
Both products share only the bounded queue and sender in [ProductAnalytics](../../systems/apps/product_analytics/lib/product_analytics.ex).

### Guest mode

Guest mode lets a person try Comma in the web client without sign-in. The Electron app and other bearer clients still require sign-in. It adds no entity. It adds a `kind` value to User and Workspace, a Tenant profile, and one Comma Operation type.

- **Guest User.** `comma_users.kind = 'guest'` marks the User. Its email is an undeliverable `g-<hex>@guest.comma.invalid` placeholder. A database check keeps the kind and the placeholder domain together. Registered sign-in paths reject that domain. The guest has no Login Identity and gets no sign-up credits. It never becomes a registered User.
- **Guest Auth Session.** `POST /v1/comma/auth/guest` creates the User and an ordinary `user_login` Auth Session with `auth_method = 'guest'`. Only the web Cookie transport can create a guest; other clients get `guest_web_only`. The request must carry a solved [GuestPow](../../systems/apps/comma_core/lib/comma/guest_pow.ex) challenge from `GET /v1/comma/auth/guest`. The client finds a nonce so that SHA-256 of the challenge and nonce starts with the policy's number of zero bits. The default of 12 bits takes well under 0.5 s on a phone. The challenge is signed, expires after ten minutes, and creates at most one guest. Guest creation has no client-address limit. [CommaWeb.GuestRoutes](../../systems/apps/comma_web/lib/comma_web/guest_routes.ex) is a fail-closed route allowlist. A guest reads its session and profile, bootstraps its Workspace, and uses its Router chat. Other routes return `guest_signup_required`.
- **Guest Workspace.** `comma_workspaces.kind = 'guest'` has no Worker agent, no Task agent and no Cloud VM. Its Group is in the shared guest Tenant. The unique Tenant index covers only `standard` Workspaces. Guest Workspaces reject VM changes and skip Synchronicity, so the placeholder email stays in Comma.
- **Guest Tenant profile.** [SalixStore.TenantProfiles](../../systems/apps/salix_store/lib/salix_store/tenant_profiles.ex) stores the `product_profile` tenant config. A `router_only` Tenant admits only Routers with the `comma_guest_router` purpose and no VM. [AgentControl](../../systems/apps/salix_agent/lib/salix_agent/agent_control.ex) applies this rule at agent creation and keeps the guest purpose, VM, tool and runtime fields fixed. The Cloudflare provider refuses a VM in the Tenant. The profile also sets the Tenant's per-node dependency admission limit, which all guests share.
- **Guest tool policy.** [SalixAgent.GuestPolicy](../../systems/apps/salix_agent/lib/salix_agent/guest_policy.ex) is a fail-closed tool allowlist for the guest Router purpose. Disclosure and dispatch both apply it. It excludes agent, plugin, MCP, environment, device, Task and account tools, so one guest cannot publish Tenant-scoped definitions to another. It admits `im_api.imessage.send_message` and `im_api.telegram.send_message` so IM guests can reply only through their own bound peer connect.
- **IM guest preview.** [Comma.IMGuest](../../systems/apps/comma_core/lib/comma/im_guest.ex) extends guest mode to unbound private chats on Telegram and Photon dedicated-line iMessage without adding a new account or workspace entity. `comma_guest_policy` adds hot-configurable controls: `im_enabled` (kept `false` until the `/im-claim/:token` web confirmation flow ships), per-channel toggles (`imessage_guest_enabled`, `telegram_guest_enabled`), `im_pause_existing_when_disabled`, creation caps (`im_daily_creation_limit`, `im_hourly_creation_limit`), per-tier trial credits (`im_trial_credits`, `telegram_trial_credits`, `telegram_verified_trial_credits`, `telegram_premium_trial_credits`), per-channel/pool daily budgets (`imessage_daily_budget_credits`, `telegram_daily_budget_credits`, `telegram_verified_daily_budget_credits`), and optional `telegram_require_entry_token`. `POST /v1/comma/public/im-guest/telegram-entry` enforces IP rate limiting and fail-closed Cloudflare Turnstile verification (server-owned action/cdata, allowlisted landing-page origin) to issue a single-use 15-minute `/start g_<token>` entry token (`comma_im_guest_entry_tokens`); by default Telegram runs tiered (organic users get the lower tier/pool while landing-page verified users get the higher tier and reserved pool). Each `(provider, peer_id)` row in `comma_im_guest_peers` maps one IM peer to at most one `guest` User (excluded from Web guest daily quota), one converged `guest` Workspace, one metered `comma_im_guest_trial` LLM credit grant (`Comma.Billing.RouterModels.free_call?/1` never exempts IM guests, even at zero credits), and per-peer inbound rate/length limits. Magic Links (`comma_im_guest_claims`, SHA-256 hashed + HMAC-derived reusable active token, 24 h TTL, read-only preview at `GET /v1/comma/public/im-guest/claims/:token` showing `peer_hint` for explicit anti-phishing confirmation, authenticated registered redemption at `POST /v1/comma/integrations/im-guest/claim`) serialize token verification, `replace_existing` conflict checks, channel rebind, and conversion inside the provider lifecycle lock, then enqueue [GuestImport](../../systems/apps/comma_core/lib/comma/workers/guest_import.ex).
- **Handoff and import.** `POST /v1/comma/auth/guest/handoff` revokes the guest sessions and stores a one-hour claim hash on the guest User. The claim is an HttpOnly `comma_guest_claim` Cookie and never appears in a response body. `POST /v1/comma/guest-imports` lets a registered User redeem that Cookie once from the web. It creates a `guest_import` Comma Operation. [GuestImport](../../systems/apps/comma_core/lib/comma/workers/guest_import.ex) writes a Markdown transcript of the guest Router chat to the account Router's files and sends one ordinary user message that attaches it. A retry reuses the file path and `client_request_id`, so the Conversation keeps one import message.
- **Clients.** The Session principal carries `kind`. A missing value means `registered`. Only the web offers guest mode. It solves the proof of work with WebCrypto. It keeps only an expiry marker in `localStorage`, because the claim is an HttpOnly Cookie. The Session settles `signed_out` with reason `guest_handoff`. The next registered web sign-in, startup reconcile or focus probe redeems the claim. A transient failure keeps it until expiry. A rejected or expired claim is dropped. Renderers never receive the claim. Guest UI shows Home, the Router chat and a sign-up banner only.
- **Policy.** The Comma Admin dashboard owns the `comma_guest_policy` singleton: enabled state, guest Tenant, daily creation limit, Tenant concurrency, guest session lifetime and proof-of-work difficulty. `create_guest_tenant` creates a new router-only Tenant for new guests. Existing guest Workspaces stay in their Tenant. There is no config file setting.

Owner: [Comma.GuestMode](../../systems/apps/comma_core/lib/comma/guest_mode.ex). A guest Router uses the platform default Router model. The guest has no credits, so that model must be on the free Router list.
Guest Users, Workspaces and Groups stay after import or expiry. Deletion of guest data needs a separate owner decision.

### Account deletion

A registered User deletes their own account. It adds no entity: it uses the User `status` value `deleted`, the Workspace `status` value `deleted` and one Comma Operation type, `account_deletion`.

- **Confirmation.** `POST /v1/comma/me/account-deletion/code` mails an `account_deletion` [AuthChallenges](../../systems/apps/comma_core/lib/comma/auth_challenges.ex) code to the account email. A User with a review login code confirms with that code. `POST /v1/comma/me/account-deletion` confirms with the code. A wrong code answers 400, so the session that sent it stays signed in.
- **Seven days to take it back** (product decision, Heyang Zhou, 2026-11-01; OAuth IdP immediate revocation decision, DarkSky, 2026-12-07). Confirming revokes every Auth Session, every OAuth IdP access token / authorization code (clearing pending authorize requests and failing `ResourceOwners` closed during the grace window), and the account's station credentials, and sets `comma_users.deletion_scheduled_at` seven days ahead; no workspace or profile data is erased yet, and the answer carries that time. A new login session (`session_source` `user_login`: email code, Google, Apple, Telegram, SSH) clears `deletion_scheduled_at`, which takes the deletion back (OAuth IdP clients re-authorize on next sign-in); an Ops-issued session does not. The hourly [AccountDeletionSweep](../../systems/apps/comma_core/lib/comma/workers/account_deletion_sweep.ex) deletes the accounts whose time has come, re-reading the schedule under the User row lock.
- **Subscriptions.** Both requests answer 409 `subscription_active` while a subscription of an owned Workspace still renews. The User turns off renewal in the Stripe portal. Comma does not cancel the subscription. A subscription that does not renew ends at its period end.
- **Sole Organization owner** (product decision D2). Both requests answer 409 `sole_owner_must_transfer` with `orgs` (`id`, `name`, `slug`) while the User, through an `active` Team Workspace binding, holds the only `owner` Membership (of an active CFT user) of a Comma for Teams Organization. The User transfers ownership or adds an owner first. Only a User with a live Team Workspace asks CFT (`Comma.Ports.CftBridge.sole_owner_orgs_for_comma_user/1`); when CFT does not answer, both requests answer 503 `bft_subsystem_unavailable`. A User without one is never blocked by CFT.
- **One transaction, after the seven days (or immediately via audited Admin command).** [Comma.AccountDeletion](../../systems/apps/comma_core/lib/comma/account_deletion.ex) collects and writes station revocations before removing every Auth Session (two-pass delete for paired child sessions, cascading notification and live-status targets) and personal Workspace memberships; hard-deletes Boruta `oauth_tokens` and `comma_oauth_authorize_requests`; marks owned personal Workspaces `deleted` with mutable PII scrubbed (`name`, `vm`, WeChat connect IDs, router notification state) and deletes their Mini Apps (`Comma.MiniApps.delete_workspace_apps/1`) and personal Workspace child tables (live statuses, router notification positions, legacy stations/sessions/conversations, plugins, device setup offers, Linear installations/agent sessions, Task/Document shares); marks both `active` and `pending` avatars for cleanup; deletes per-user state while preserving company-domain (`team`) Workspaces and swarm task requests; scrubs raw email snapshots from `comma_admin_audit_events` (`target_id`/`idempotency_key`) and `billing_provider_customers` (`billing_email_snapshot`/`display_name_snapshot`, keeping `provider_customer_id` and financial ledgers). The User row stays without personal data: a `d-<hex>@deleted.comma.invalid` email, no name, avatar or locale, and `deleted_email_hash`, a keyed hash of the old email. Billing records and audit events keep their opaque User/Workspace references. The email is free for a new account. [SignupCredits](../../systems/apps/comma_core/lib/comma/billing/signup_credits.ex) gives no registration credits to an email with a deleted account. Gmail deletion also records canonical Gmail occupancy as described under hosted registration below.
- **Audited Admin immediate deletion** (product decision, DarkSky, 2026-12-07). Support/operators can execute deletion immediately without waiting seven days or mailing a user code via `POST /v1/comma/admin/users/:id/delete`, an audited Admin command (`delete_user`, confirmation `delete-user:<user id>`). It refuses self-deletion, renewing subscriptions (`subscription_active`), and sole CFT Organization owners (`sole_owner_must_transfer`), then executes the exact same deletion transaction and async worker.
- **Comma for Teams personal links.** The deletion transaction enqueues [EraseCftPersonalLinks](../../systems/apps/comma_core/lib/comma/workers/erase_cft_personal_links.ex), which ends the account's personal link in every organization (`Comma.Ports.CftBridge.erase_personal_links/1`), with or without a Team Workspace.
- **Outside effects & Salix storage erasure.** [AccountDeletion worker](../../systems/apps/comma_core/lib/comma/workers/account_deletion.ex) retires each deleted personal (`kind == "standard"`) Workspace and its hosted collaboration Groups (revoking Group and Tenant API keys, ending live Voice calls, archiving all Group Agents including hidden meeting agents, stopping live Meetings across the cluster, retiring IM connections, Linear OAuth, Cloud VM `cloud_vm_retired`, coding sandboxes, and Colab accounts/leases, scrubbing billing customer PII, and calling PostHog person deletion when configured), and enqueues [SalixTenantErasure](../../systems/apps/comma_core/lib/comma/workers/salix_tenant_erasure.ex) -> [Salix.Control.TenantErasure](../../systems/apps/salix_web/lib/salix/control/tenant_erasure.ex). Using live parent records as its bounded, resumable cursor (plus a delayed second pass), `TenantErasure` tears down external integrations (OAuth, Remote MCP, Composio, Calendar watches, Photon iMessage, BYO LLM subscriptions, hard-deleting tombstoned IM secrets), deletes Conversations strictly through `ConversationServer.delete_group_conversation`, drains `ConversationSearch` and `SessionHistory.Hot`, records deleted `agent_id`s into `salix_tenant_purge_queue` for ClickHouse purge, removes agent/session/compute/VMM/service rows and S3/R2 archives (with manifest `blobs/{uuid}` physical deletion gated by `:purge_manifest_blobs_on_tenant_erasure` until historical cross-tenant forwarded blobs are backfilled), calls `Groups.delete`, and anonymizes `salix_stations` rows into tombstones while keeping 31-day `salix_station_revocations` and 7-day Colab Reaper rows. Stale `WorkspaceConvergence` jobs for any `status == "deleted"` Workspace supersede before provisioning, and an in-flight personal workspace deletion race enqueues `SalixTenantErasure` on acknowledgment.
- **Kept & pending purge content.** Statutory accounting/billing ledgers, anonymized `comma_users`/`comma_workspaces` shells, `salix_stations` tombstones, 31-day `salix_station_revocations`, 7-day Colab Reaper rows, and company-domain (`team`) Workspaces are kept. ClickHouse analytics rows for queued deleted tenants remain until the batched ClickHouse purge path runs.
- **Clients.** Delete account sits alone in a Danger zone section of Settings, as a destructive (red) control. The person confirms three times: the explanation, then the account email typed by hand (the code is mailed only once it matches), then the mailed code. The core calls `accountDeletion.requestCode` and `accountDeletion.delete`. The explanation says the account is deleted after seven days and that signing in again takes it back. After the confirmation the core treats its session as refused, so every surface shows sign-in. Guests have no deletion entry.

### Login email change

A registered User changes the email they sign in with. It adds no entity: the User keeps its id, and with it the Workspaces, their content, billing, Auth Sessions and Login Identities (Google and Apple match the provider's subject). Only `comma_users.normalized_email` changes. Owner: [Comma.EmailChange](../../systems/apps/comma_core/lib/comma/email_change.ex).

- **Self-service needs both mailboxes.** `POST /v1/comma/me/email-change/code` mails an `email_change_current` code to the account email. `POST /v1/comma/me/email-change/new-email-code` checks that code, then mails an `email_change_new` code to the new email; that challenge names the email it replaces. `POST /v1/comma/me/email-change` checks the new code and changes the email in one transaction. A wrong code answers 400 and the session stays signed in.
- **Lost mailbox.** A person who cannot read the account mailbox has no self-service path (product decision, Jimmfly, 2026-11-01). Support checks who they are and changes the email in Comma Admin: `PUT /v1/comma/admin/users/:id/email`, an audited Admin command with confirmation `change-email:<user id>`.
- **Refusals.** The new email must not belong to another User (409 `email_taken`); its owner can delete that account first, which frees the email when the deletion's seven days are over. Until then the change answers 409 `email_pending_deletion` with `deletion_scheduled_at`, and the clients say signing in with that email takes the deletion back (product decision, Jimmfly, 2026-11-01). The first code must have been mailed to the account's current email (409 `email_changed` after a support change), and it is checked before the new email's lookup, so a signed-in User cannot test emails without codes; a taken email uses the first code up. A change made after the new code was mailed voids it (409 `email_changed`). Guests, deleted and disabled Users, and Users with a review login code cannot change their email.
- **Registration credits.** The change keeps a keyed hash of the old email in `comma_released_emails`; [SignupCredits](../../systems/apps/comma_core/lib/comma/billing/signup_credits.ex) gives no registration credits to a new account with it, as after a deletion.
- **What stays on the old email.** Stripe customers keep their billing email; the person changes it in the billing portal. Station push targets written as the old email no longer resolve.
- **Clients.** The core calls `emailChange.requestCode`, `emailChange.requestNewCode` and `emailChange.confirm`. After a change the core checks the session with the server again and reads the profile again, so every surface shows the new email.

## 2. Agents and execution

| Concept | Meaning and boundary |
| --- | --- |
| Agent | A durable executor identity with configuration and lifecycle. It is not one model call or one Actor process. |
| Router | The current coordinating Agent for a Group. An unconfigured Group can have none. A chat-ready Group requires one. |
| Worker | An Agent that performs delegated work. One Worker can serve multiple independent Tasks. Triage's Group-owned selection references an ordinary Worker. An administrator chooses that Worker. An empty selection pauses new Triage assignments without creating an Agent. |
| Task agent | The Worker that runs a Group's Task when the Task names no Worker. It is a relationship on the Group record (`task_agent_id`), not a new entity: the Agent is an ordinary internal Worker that Salix owns. See [Task agent](#task-agent). |
| Model Choice | A catalog, station-runtime or platform model choice stored as a value on an Agent (`model`), an internal Runtime Session, or a Group as its default Task model (`default_task_model`). An Agent without one follows the Platform Model of its role. A Session's choice replaces its Agent's for that Session only. |
| Platform Model | The one model members can choose besides their own Profiles' (Comma: "Comma"). Members see only its name. The platform configures, per tier, the internal model that serves it and pays for it. It is a Model Choice kind and one platform configuration record, not a template. |
| Model Catalog | Platform data that names models across sources. A catalog model has a model id, a display name, its maker, and one request id and protocol for each source that serves it. A source is an API-key provider or a subscription plan. It owns no credentials, tenant data, or Agent bindings. |
| Runtime Session | An Agent's input, model, and tool execution context. A configured current Router has one canonical Session. A Worker can have many. An internal Session can hold its own model choice, which replaces its Agent's model for that Session only. Its context generation (`summary_sequence`, with `compacted_through` and the frozen `handover` preamble) is a value of the Session, not an entity: a [handover](../salix/README.md#context-handover) advances it with one `handover` event and keeps the `session_id` and transcript. The Session's own `handover_cold_cache` choice is a value of it too. The retired `salix_session_handoffs` table ([SessionHandoffs](../../systems/apps/salix_store/lib/salix_store/session_handoffs.ex)) has no reader or writer; a contract migration drops it. |
| Retired Session | A Session that ran on the retired External Runtime (Codex, Claude Code, Pi or Kimi run by the Go connector `salix-connect` or a Compute Workload). Its stored records stay as read-only history; it takes no input, and its id is never born again. Workers bound to a station replace the External Runtime. See [Retired Sessions](#retired-sessions). |
| Station Binding | Where a Worker's Tasks run: a value on the Worker's Agent record (`station_binding`), not an entity. It names a station (`runs_on`: a device's station, or the Group's Cloud VM) and the runtime model it runs for them. See [Station Binding](#station-binding). |
| Session Activity | One accepted execution activity. It is separate from an input batch, Task lifecycle, and device availability. |
| Participant Status | The exact Participant's public activity and optional draft surface. The Participant resolves its Session privately. |
| Condensed Workspace | One opt-in, ordered list of short statements about current facts per Group, keyed by Group ID with a monotonic revision. Every internal Router and Worker Session of the Group keeps the latest list in context. The Group field `condensed_workspace_enabled` turns it on. Agents write through `condensed_workspace.update`, and the Comma Workspace owner edits it directly. Turning it off keeps the statements. It grants no authority. |

Owners and entry points:
[AgentControl](../../systems/apps/salix_agent/lib/salix_agent/agent_control.ex),
[Triage Worker selection](../../systems/apps/salix_agent/lib/salix_agent/triage_worker.ex),
[AgentModel](../../systems/apps/salix_agent/lib/salix_agent/agent_model.ex),
[AgentRoleActor](../../systems/apps/salix_agent/lib/salix_agent/agent_role_actor.ex),
[InternalSessionActor](../../systems/apps/salix_agent/lib/salix_agent/internal_session_actor.ex),
[RetiredSessions](../../systems/apps/salix_agent/lib/salix_agent/retired_sessions.ex),
[Participant owner](../../systems/apps/salix_im/lib/salix_im/conversation_participant_actor.ex),
[Condensed Workspace store](../../systems/apps/salix_store/lib/salix_store/condensed_workspaces.ex),
[Condensed Workspace runtime](../../systems/apps/salix_agent/lib/salix_agent/condensed_workspace.ex).

The Condensed Workspace is a new entity because no existing concept holds Group-wide facts that every Session must keep in context.
Router `/memory` belongs to one Agent, is never loaded automatically, and has no size limit.
Project Knowledge holds source-backed BFT facts that a provider retrieves per question.
`SalixStore.CondensedWorkspaces` owns the statements, revision and last writer. The Group record owns only the flag.
Sessions hold delivered copies as runtime messages. These copies are not a second authority.

A write applies `add`, `replace` and `remove` atomically and advances the revision once. An unknown id fails the batch and returns the current list.
A statement holds at most 2 KiB. Guidance recommends 4 KiB in total. Above 16 KiB, a write removes statements from the end and names them.
Before an Agent write applies, the decision model asks one `noul` question per new or replaced statement: is it a current fact that other Agents need?
Below 15%, the tool rejects the update with a `rejection_id`. The same operations with that id as `force_override` skip the check.
The thresholds (15% here, 50% for an update reminder, 70% for a rethink reminder) come from 62 labelled cases against jev-1.13 on 2026-10-05. They are not a statistical calibration.
The id digests Group, Session and operations. It binds the override to the rejected content and is not a credential.
A check that cannot run does not block the write. Comma edits skip it, and Comma allows only the Workspace owner.
The list grants no authority and changes no ownership, so no TLA+ model covers it.
The round check reads only the 16 newest user and assistant messages with text through the kernel query `request_conversation_tail`, not the whole transcript.
The Runtime Activity tab shows that read (`cw_evidence`) and the next activation's wait for the answer (`cw_wait`), with their wall-clock share.
See [the runtime contract](../agent-runtime.md#condensed-workspace) for delivery and the round check.

An Agent's model is its Model Choice (`model`). An Agent without one follows the Platform Model
of its role on each round: a Router the `router` tier, a Worker the `worker` tier, and a meeting
Agent the `summary` tier ([AgentModel](../../systems/apps/salix_agent/lib/salix_agent/agent_model.ex)).
A role whose tier is not configured has no model. Such an Agent can be created but fails its rounds with `platform_model_unconfigured` until the platform configures the tier.
Templates and Agent defaults are retired: no code reads or creates a template, a platform default pointer or a Tenant creation default.
Agent creation and configuration reject `template_id`. A `template_id` that an Agent record from an earlier release still holds is ignored.
A BFT Organization stores an allowed model list and per-role default models as Model Choice values ([Organization](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/organization.ex)); a new Router gets a copy of the Router default. The Organization's default Task model (`default_task_model`, formerly the default Worker model) is the model a Task inside Salix runs in a swarm that has no default Task model of its own ([BridgeForTeams.Models](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/models.ex) `default_task_model/1`).
Migration `20261010000101_convert_org_template_models` converts the earlier template settings once, after Salix migration `20261009210001`.
A subscription-pool template becomes its catalog model. An own-endpoint template becomes its model on the Custom Profile that Salix made for it.
A global template becomes the platform model of a default's role and leaves the allowed list. Gone or refused templates are dropped.
The pass fills only empty settings and leaves the template columns unchanged.
The stored template records, Tenant template records and `ctl/system/agent_defaults.json` stay until a release task clears them.
A deployment that names its one model (`llm.default_template`, a local or self-hosted installation) sets it up as the tier of each role not configured yet when Comma provisions a Workspace ([CommaWeb.SalixClient](../../systems/apps/comma_web/lib/comma_web/salix_client.ex)).
A Platform Model change affects every Agent that follows it.
Comma exposes its current Router and the Workspace's default Task model (Settings > Models); the response keeps an empty `workers` page, and `…/agent-models/workers` answers one, only for desktop apps already shipped. New Workers follow the platform model unless the Router chooses a catalog model.
A Group's default Task model is a Model Choice value on the Group record (`default_task_model`), not an entity ([SalixAgent.TaskModel](../../systems/apps/salix_agent/lib/salix_agent/task_model.ex)). It is a catalog choice or the platform `worker` model, which its product sets: Comma's Settings > Models, and BFT's Agent Swarm settings (a catalog choice must be on the Organization's allowed list; an admin can also clear it). A BFT Router passes `model` on each Task the user named a model for instead of relying on the Worker's model. A Task inside Salix that names no model, through any create path, stores it as its Worker Session's choice ([SalixIM.TaskConversationInput](../../systems/apps/salix_im/lib/salix_im/task_conversation_input.ex)). A Group that has set none leaves the Worker's own model, which is the platform model unless the Worker has its own (BFT Workers configured in the dashboard). Choosing Comma's built-in model stores the platform model, so it outranks a Worker's earlier model. Comma migration `20261019100001_derive_default_task_models` gave each Workspace whose Task Worker had its own model that model as the default, once ([Comma.Migrations.DefaultTaskModels](../../systems/apps/comma_core/lib/comma/migrations/default_task_models.ex)).
BFT Workers are retired (2026-10-19): the dashboard and CLI make no new Worker (create, rebind and archive answer 410 `workers_retired`), a Worker made before stays as read-only history, and its running Tasks and Schedules finish. Triage investigation Tasks run on the swarm's Task agent pinned inside Salix (`runs_on: %{"kind" => "salix"}`) on the lightweight built-in worker model rather than inheriting the swarm's default place, default Task model, or CMFT external runtime ([BridgeForTeams.TriageDelegation](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/triage_delegation.ex), [SalixIM.TaskPlacement](../../systems/apps/salix_im/lib/salix_im/task_placement.ex), [SalixIM.TaskConversationInput](../../systems/apps/salix_im/lib/salix_im/task_conversation_input.ex)). A swarm whose Router runs on its CMFT machine (`execution_mode: "cmft"`, not `workers_only`) has one public voice for Slack Triage delegations: Triage creates no Task there and admits the obligation to that Router as a product-authored handoff, and the Router decides whether to reply, react, delegate or stay silent (a Task it creates for the handoff names no Worker and takes the Task agent; a newer message in the thread does not make it stale); an unreadable CMFT mode retries instead of creating the Task. The other Triage paths follow the same rule through `SalixIM.Ports.CmftVoice` (`BridgeForTeams.TriageDelegation.triage_voice/1` over `BridgeForTeams.Cmft.resolve_cmft_project/1`, bound before the Triage workers start): a Slack Triage reply or reaction that would publish directly (a scheduled recheck, a Worker's `internal.triage.complete`) goes to the Router as a product-authored proposal (source id `triage-communication:<obligation_id>`) and nothing is published, and `SalixIM.GroupTriage` on Feishu, Lark and Telegram hands each batch to the Router with the platform's ingress metadata without running its evaluator; an unreadable CMFT mode fails the Slack effect as retryable (a product effect keeps retrying past its attempt limit while the mode cannot be read; a Worker completion fails after its delivery attempts, publishing nothing) and leaves a group batch claimed until its lease lapses, so nothing is published either way; a Slack proposal still requires the channel's Triage authority, connect and route, and a group batch handed to the Router is recorded as a `delegate` to it and is not superseded by a newer batch ([BridgeForTeams.TriageDelegation](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/triage_delegation.ex)). A Slack connection delivers to the swarm's Router or binds each new thread to a Task of the Task agent (`inbound_tasks`, with the model those Tasks run; none: the default Task model) ([SalixIM.ProviderConnects](../../systems/apps/salix_im/lib/salix_im/provider_connects.ex)). BFT migration `20261019160001_bind_worker_slack_connections_to_tasks` bound each connection that delivered to a Worker to Tasks with that Worker's model, once; a thread bound to the Worker before stays bound to it ([SalixAgent.Migrations.SlackTaskBindings](../../systems/apps/salix_agent/lib/salix_agent/migrations/slack_task_bindings.ex)).
No Router manages a Worker (Comma decided by 左子健, 2026-10-08; every product 2026-10-19, Workers retired): a Router is not offered `agent.list`, `agent.get`, `agent.create_worker`, `agent.update`, `agent.rebind_runtime` or `agent.archive` ([SalixAgent.ToolPolicy](../../systems/apps/salix_agent/lib/salix_agent/tool_policy.ex) `role_disabled_tools/1`), and it creates a Task without `agent_id`; the Group's [Task agent](#task-agent) takes it, the Task's `runs_on` chooses where it runs, else the Group's default place, and its `model` the model, else the Group's default Task model. A user's request for a Worker with a model, name or instructions becomes that `model` and content on each of their Tasks. Comma's `agent.models` lists the catalog models that the Tenant's usable Profiles serve ([CommaWeb.AgentManagement](../../systems/apps/comma_web/lib/comma_web/agent_management.ex)). In BFT a Task may take a catalog model the Router chose only when the Organization's allowed list has it (an empty list allows any; an allowed entry without an effort allows every effort, one with an effort only that effort; a choice without an effort takes `medium` when the model offers it); a refused one is `model_not_allowed` and creates no Task ([Salix.Bindings.AgentManagement](../../systems/apps/salix_web/lib/salix/bindings/agent_management.ex), `BridgeForTeams.Models.router_choice/2`). The platform model and a station's runtime models need no allowance. A BFT Router's `agent.models` lists only what that check accepts: an allowed model the Organization's Profiles can serve (an allowed entry without `allow_paid` needs a subscription), with only its allowed efforts and the allowed entries as `choices` (`BridgeForTeams.Models.router_model_filter/1`). Product-started Tasks, such as mail drafts and desktop meetings, run on the Group's [Task agent](#task-agent) too ([CommaWeb.AgentManagement](../../systems/apps/comma_web/lib/comma_web/agent_management.ex)), and a Linear Task runs where and on what the Workspace's defaults say. This adds no entity.
A Team Comma Workspace applies its Organization's model policy, the projected `org_model_policy` value, with the BFT matching rules above ([Comma.TeamModelPolicy](../../systems/apps/comma_core/lib/comma/team_model_policy.ex)). It adds no entity.
- A Team Workspace never runs or stores a choice that pins a Profile (`profile_id`): its Tenant holds no Organization Profile, and an account added before Team Workspaces refused personal accounts is personal. The same rule removes pinned entries from the allowed list and the defaults.
- Settings writes (an Agent model, the default Task model), a Task's own model, a Router-created Worker and `agent.models` take only allowed choices. A refused write is `403 model_not_allowed_by_org`. `GET …/agent-models` returns `org_model_policy` (`restricted`, usable `allowed_models`, defaults). `GET /v1/comma/model-catalog?workspace_id=` lists only allowed models and efforts.
- The Team Workspace's `agent-models` response includes `cloud_task_model_ids` for models that policy allows and enabled platform Profiles serve. The client uses the full catalog in the organization policy editor. New task sends a catalog id and can send an effort. When the request omits the effort, the server uses the organization's default Task choice for that model or the first matching allowed choice. An explicit built-in choice uses the platform Worker model. A Team Workspace's catalog choices use platform credentials and the Team Workspace's billing owner.
- Each round applies the policy through the `govern_model/3` port ([SalixAgent.AgentModel](../../systems/apps/salix_agent/lib/salix_agent/agent_model.ex) `choice/1`, [SalixAgent.LlmResolver](../../systems/apps/salix_agent/lib/salix_agent/llm_resolver.ex) `session_llm/2`), so a policy change applies at the next round without a Salix write. An Agent that follows the platform model runs the Organization's default of its role (`default_router_model`, `default_task_model`). A Router choice with the platform Router mark runs as the platform model does. A stored Agent or Session choice that the policy refuses runs that default, else the first allowed choice, else the platform model of the role. The Organization's default Task model is also the product default Task model of the Workspace's Group. Only a Group billed to a Team Workspace account (`ba_team_ws_*`) reads the Workspace row; other Groups are unchanged.

Quick Chat sends an ordinary user Message to the Workspace's fixed Home Conversation.
[QuickChat](../../clients/packages/core/src/quick-chat.ts) uses the same message endpoint as typed Chat.
The source marker `metadata.message_type: quick_chat` identifies voice input. It grants no authority and adds no entity.
The Conversation owner retains the sender, request identity, permissions, and ordered log.
The [Session input command](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Command.lean) binds each human request's source context to that request in the same input batch.
This scheduling value grants no authority. Context for a later request stays queued until that request can activate.
Current-source tool completions can still pass later requests. Each terminal reply settles only its own request after a successful send.
The Router decides whether to answer, clarify, continue the intended Task, or create a new Task under its ordinary policy.
Sending words does not create a Task or start a Worker. A Router reply can carry the actual Task reference.
A Task's Comma summary names the Message it was created from (`parent_message_id`, from the Task's `source_refs`). It grants no authority.
The desktop Notch row of sent words shows the running Task made from their Message in the same row ([QuickChatService](../../clients/apps/electron/src/main/quick-chat.ts)).

Each Task report names its stored `parent_conversation_id` (and, when a safe parent Message resolves, `parent_reply_to_message_id`) to the delegator, as routing facts with no authorization authority.
Worker deliveries name no parent. The Router uses the report's parent to deliver results or questions to Home.

The prompt combines the server's dictation transcripts (`recordings.transcribe`), prefixed by any retained draft.
A failed clip keeps its on-device words.
Natural pauses close audio clips. Continuous speech also closes clips, each at most 60 seconds.
The helper queues contiguous clips through Main, with at most two encoding or transcription requests in flight.
Slow replies do not drop queued audio. Server words replace only their clip, in audio order.
Return shows a pending Notch row immediately, retains in-flight requests, and transcribes the remaining clips and final tail.
Send-time clips wait for transcription admission. Each failed background clip can retry once during send, then keeps its local words.
It does not transcribe completed clips or the whole recording again.
After 30 seconds without completed preparation, Main makes the row retryable with the finalized local words and rejects late results.
Helper exit also makes a pending preparation retryable. Clicking edit or keeping a draft does not wait for network transcription.
Audio closed without sending can therefore already have reached transcription.

Electron routes Comma API GET event streams through one fixed, non-persistent network session.
Other Comma API requests, including transcription uploads, use the default pool.
Both use Main's credential and lease checks ([API proxy](../../clients/apps/electron/src/main/protocol.ts)).
The Electron dictation deadline is 10 seconds, including admission, HTTP queueing and response reads.
The [Electron core](../../clients/packages/core/src/hosts/node.ts) aborts requests cancelled before response headers and closes streams when their scope ends.

Dictation uses the transcription tier with reasoning effort `low`. Its model must accept `reasoning_effort`, as Gemini 3 Flash does.
[Transcribe.hedged/2](../../systems/apps/salix_llm/lib/salix_llm/transcribe.ex) retries after 3.5 seconds or a failure, with a 9-second budget.
Quick Chat is speech to text only: it shows no words that nobody said.
For audio without speech (room noise, typing, a cough), the model writes a whole made-up request in about half of its answers.
Dictation is therefore asked with voice facts. A clip or segment without a voiced 40 ms frame is not asked, and words more than its voiced time can hold are dropped.
A live segment in which the provider heard no words has none, whatever the model wrote. If the provider failed before it heard a word, the model's words stand.
Meeting recordings retain the tier's configured reasoning effort.

Quick Chat retains the limit of 16,000 UTF-8 bytes and the ordinary Home authorization and billing checks.
The response names the accepted Message, not the Conversation's latest Message or a Task.
A network error, timeout, or HTTP 5xx triggers one automatic retry with the same `client_request_id` and words.
Unknown outcomes retain that identity. Explicit retries also keep it, so an accepted Message cannot duplicate through a lost response.

Main submits pending sends in Return order, even when later transcripts finish first.
After a send fails, later sends can proceed. Explicit retries wait behind already pending sends and retain the original request identity.
An unaccepted Message appends at its later retry time. Reusing an accepted request id with different words fails without changing the original Message.
The desktop retains a focused Workspace known at Return.
Otherwise it selects the current focus, or first listed Workspace, when the words are ready to send.
If the list names no Workspace, the send waits up to 30 seconds before Main marks the row retryable.
After selection, every retry keeps that Workspace and the same user's request identity.
The Notch shows the user's words immediately. It stops the progress animation after Message acceptance and keeps those words without a status subtitle.
A sent row opens Home. Actual Tasks appear through the existing Task list, without guessing a Task from a nearby Message.
Failed sends remain Main-owned rows. These rows are transient projections, not new Task or Message authorities.

The Platform Model replaces global templates for platform-funded models (decided by 左子健, 2026-10-08).
[PlatformModels](../../systems/apps/salix_agent/lib/salix_agent/platform_models.ex) stores its name and, per tier (`router` and `worker` for Agents and Tasks; `summary` for meeting notes and the meeting Agent; `transcription` for meeting audio),
the internal model: a platform Profile, the model id that Profile is asked for, an optional protocol and reasoning effort, and the
context, output and image limits the runtime uses (`ctl/system/platform_models.json`, edited on the dashboard's Platform model page).
A Model Choice `{"kind": "platform", "tier": ...}` names an Agent tier. An Agent that follows the platform default takes its role's tier.
The `worker` tier runs its configured model, or, while the platform route table below is on, the model the table returns for the Task: `{"kind": "platform", "tier": "worker", "model": id}`, a catalog model id (or a platform Custom endpoint's model) that the first enabled platform API key in serving order that serves it runs ([AccountPool](../../systems/apps/salix_agent/lib/salix_agent/account_pool.ex) `platform_key/1`).
A routed choice can include `reasoning_effort`, selected from the model's supported efforts.
An omitted effort uses the provider default, not the fixed Worker tier's effort.
Members see it only as the Platform Model's name. Its calls carry `credential_scope` `platform` and are metered against the
member's credits. Its public view holds only its name, so neither members nor the Router see the internal model, endpoint or limits.
Migration `20261008200001_platform_models` ([Migrations.PlatformModels](../../systems/apps/salix_agent/lib/salix_agent/migrations/platform_models.ex))
moves the platform's models off global templates in one pass (run again by `20261009010001_platform_models_chat_completions`, which also takes a template without a protocol as Chat Completions, and by a later pass that turns the deployment's `meetings.summary_template` and `meetings.asr_template` into the `summary` and `transcription` tiers): each role's platform default template becomes a platform Profile
(LMHub for an LMHub endpoint, else Custom; an existing Profile with the same endpoint and key is reused) and its tier's internal model;
the Router default template's media becomes the media settings when none are stored; and each Router or Worker pinned to a global
template, with no model choice, takes `{"kind": "platform", "tier": <role>}` and keeps its `template_id` for the previous release.
A default template without an endpoint or key leaves its tier unconfigured and its role on the template.
A provider that needs more than an endpoint and a key gets a source of its own with an adapter, not Profile fields
([ProviderAdapters](../../systems/apps/salix_agent/lib/salix_agent/provider_adapters.ex)). The internal LMHub gateway is such a
platform-only source: only the platform Tenant can connect it, it may use the cluster's plain HTTP address, members and stations
do not see it (`/v1/comma/model-catalog` and `systems/profiles/sources.json` omit it), and its adapter adds the user agent the
gateway admits the deployment by (`SALIX_LMHUB_USER_AGENT`, chart `runtime.lmhubUserAgent`, release spec `lmhubUserAgent`).

A Model Choice is a value, not another template or entity ([SalixAgent.ModelChoice](../../systems/apps/salix_agent/lib/salix_agent/model_choice.ex)).
A catalog choice holds a catalog or Custom Profile model id, an optional reasoning effort, `allow_paid`, and an optional pinned Profile.
A runtime choice holds a model and effort for a Codex or Claude Code Worker, on a Compute runtime or a connected device.
`ModelChoice.record/2` answers the unstored model record a choice stands for (model id, provider configuration, limits and presentation); `llm_config/1`, `media/2` and `public_json/1` read it.
Comma and BFT store catalog, runtime and platform selections this way.
Migration `20261008000101_agent_model_choices` copies each Agent's Tenant-private catalog or runtime template into `model` and keeps the `template_id`, so processes of the previous release resolve the same model until the rollout completes. The conversion checks template ownership but preserves choices whose Profile was deleted or whose model left the catalog. It preserves the model id, pinned Profile, effort and payment choice. Requests still use the normal model and Profile checks. Migration `20261009210001_template_pin_choices` ([SalixAgent.Migrations.TemplatePinChoices](../../systems/apps/salix_agent/lib/salix_agent/migrations/template_pin_choices.ex)) gives every Router and Worker still pinning a template its `model`: a subscription-pool template becomes the catalog choice of its model, an own-endpoint template becomes a Custom Profile of the Tenant (one per template) whose model the Agent chooses, and any other pin follows the platform model of its role.
The Session state field `model` stores a Session's catalog choice.
The Session takes it at birth, from the first delivery, and a `session_update` replaces or clears it. A fork copies it.
While it is set, rounds, handovers and the status read resolve that choice instead of the Agent's model ([LlmResolver](../../systems/apps/salix_agent/lib/salix_agent/llm_resolver.ex)).
The Agent's prompt, tools and runtime still apply, and its round snapshot stays shared by its Sessions.
A Router sets it through the optional `model` of `im_api.internal.task.create` for a Worker on the internal runtime.
The Worker Participant's payload carries it to the delivery that creates the Worker Session. The product checks it first: Comma checks it as `agent.create_worker` does, BFT applies its organization model policy, and a standalone Salix Group resolves its Tenant's catalog choice.
The optional Group value `task_model_selection` reuses this Model Choice. It adds no model, Task, or rule entity.
The Group owns the bounded policy. For an internal Task without an explicit model, the Conversation owner selects before commit.
It stores the selected value on the Worker Participant. Explicit models and normal Task placement retain their existing rules.
Product-created Tasks use the prepared delegator Participant for decision attribution when no Router round supplied a Session.
`routes` stores user-defined entries with unique keys, descriptions and catalog Model Choices. Empty and disabled tables preserve normal Worker model selection.
The Dashboard can add and delete entries. Decisions retain the matched key, selected Model Choice and configuration revision. Existing Tasks keep their models.
`jev` chooses a configured candidate. The retired difficulty table (`tag_rules`) was converted to `routes` entries `d1` through `d10` ([SalixWeb.Migrations.DifficultyRouteTables](../../systems/apps/salix_web/lib/salix_web/migrations/difficulty_route_tables.ex)).
`explicit` requires every internal Task caller to supply an allowed model and effort, checked at the common creation entry. An optional Profile pin uses the existing Model Choice authorization.
The committed Task metadata retains policy mode, decision source, rule provenance and usage, without copying the Task body or complete decision. Retries keep the committed model; policy changes affect new Tasks only.
Salix owns adaptive routing statistics when this policy includes `learning`. The state remains a Group-owned policy value, not a new Task or model entity.
Each feedback receipt references the existing Task Conversation ID. One Task contributes at most once, including after evidence-window eviction.
The policy generation hashes the complete configured policy except `enabled`. Changes to questions, actions, prices or settings start new evidence.
Disabling and re-enabling the same policy retains its evidence. Existing Tasks retain their committed selection and generation.
See [TaskModelSelection](../../systems/apps/salix_im/lib/salix_im/task_model_selection.ex) and [the runtime contract](../billing-models.md#task-model-selection).

The platform route table (`routing` in `ctl/system/platform_models.json`, the dashboard's Platform model page) is a value of the Platform Model with the shape of a Group `routes` table; each entry names a model of the `worker` tier, chosen from the models the platform's API keys serve.
The editor and platform learning offer each model with its supported reasoning efforts, plus the provider default.
Learning keeps separate evidence for each model and effort pair.
It applies to a new internal Task whose model is Comma's built-in model (`{"kind": "platform", "tier": "worker"}`: the Task's own, the Group's default Task model, or the Worker's following model) in a Group whose own table is absent, disabled or empty. A Group's own table always wins.
It also applies to a Task a Slack thread bound to Tasks makes when the connection's model is the built-in model ([TaskConversationInput](../../systems/apps/salix_im/lib/salix_im/task_conversation_input.ex) `ensure_with_id/5`); that Task's own Worker Session asks for the decision, once, before its first commit.
Its decision metadata carries `routing_scope: "platform"` (Group decisions carry `"group"`). Group routing usage statistics leave platform-routed Tasks out.
It adds no entity: decisions, receipts and evidence are the same values as a Group table's.

A platform Router is a Tenant value, not an entity ([PlatformRouter](../../systems/apps/salix_agent/lib/salix_agent/platform_router.ex), tenant config record `platform_router`; decided by the product owner darksky@cue.surf, 2026-11-12).
The Salix platform admin sets a model that platform API keys serve, an optional effort, billing `record` (charge 0) or `deduct` (spend credits), and whether pay-per-use is allowed (`allow_paid`, default false). Save marks the catalog Model Choice of each non-guest Router of the Tenant `"platform": true` (with `"allow_paid": true` when allowed), and new Routers get it.
A marked Router uses the platform keys first, then the Tenant's subscriptions, and its API keys only when the admin's option allows pay-per-use ([AccountPool](../../systems/apps/salix_agent/lib/salix_agent/account_pool.ex) reads it from the value at dispatch; product owner, 2026-11-12). It is metered by what served (`BillingCore.FeeControl.settle/2`). In `deduct` billing the caller's fee check (`platform_admit`) runs before the platform keys; a dispatch without one skips them, so only the Tenant's own Profiles serve. Every dispatch path meters this way, the site LLM proxy and `SalixWeb.LLMProxy` included (`SalixAgent.LLMMetering.admit/2`, fail-closed): a fee refusal stops the call, a failed fee check is a retryable error (site LLM 503), and a platform-paid call without a billing account is refused (site LLM 403). Only a call on the Tenant's own credentials goes on when the fee check fails. The platform keys serve only while the value names the same model; without it the Tenant's subscriptions serve a marked Router, and its API keys only when the stored choice allows pay-per-use.
`ModelChoice.choose/2` rejects the mark, so a Tenant admin who chooses another model drops it until the next save. The admin's Clear (`PlatformRouter.clear/1`) moves every Router that still holds the mark to the platform model of its role (`{"kind": "platform", "tier": "router"}`) and then removes the value; a Router whose admin chose another model keeps it. The Tenant's own Profiles may not serve the marked model, so a Router left on it could have no model (Heyang Zhou, 2026-11-28). A failed move keeps the value, so Clear can run again. Members never see a platform Profile, endpoint or key.
CFT ([Models](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/models.ex)) never offers, allows or stores the mark in an org choice. It shows a marked Router's model as provided by the platform, says that leaving it is one-way, and keeps the default Router model unchanged while the value exists (`SalixAgent.PlatformRouter.public/1` gives CFT only the model and its name).

A Task can run on a Station. Explicit `runs_on`, Worker Station Binding, and the Group's configured default location keep their selected target.
A Router's `im_api.internal.task.create` always names `runs_on.kind` and is refused without it. `{kind: default}` names no place, so the binding, the configured location or automatic placement below decides.
Product-created Tasks (`SalixIM.TaskPlacement.create_task_conversation/4`) may still omit `runs_on`.
A runtime model without a chosen location uses automatic placement: the Group's VMM Station, the requester's authorized physical Station, then enabled Cloudflare.
A catalog-model Task without a machine choice runs inside Salix. Explicit `runs_on: {kind: salix}` stays there.
The runtime choice uses `provider: codex|claude` and can name a model advertised in the Station's `task_models`.
Without a model id, the Station uses that runtime's authorized default.
Managed Stations use cloud-authorized profiles, including the platform worker model supplied through [StationLLM](../../systems/apps/salix_web/lib/salix_web/station_llm.ex).
A physical Station uses its local machine login only after the owner enables that source.
Task creation stores the selected Device before execution. Accepted or uncertain invitations retain that target across retries.
A Task placed on the Group's Cloud VM while it sleeps, wakes or was never made is kept for its station: the VM is woken or made, and the station invited once the VM is ready ([SalixWeb.StationTasks](../../systems/apps/salix_web/lib/salix_web/station_tasks.ex)). `cloud_vm.start` is for running commands there; where sandboxes are set up it is retired with the Cloud VM (not offered, `cloud_vm_retired` if called), and a Worker creates a sandbox child Task for such work ([Worker child Tasks](#worker-child-tasks), [agent runtime](../agent-runtime.md#where-a-task-runs)).
Only confirmed nonacceptance permits another automatic candidate. Missing identity mapping cannot authorize another person's Station.
[StationTaskWatch](../../systems/apps/salix_im/lib/salix_im/station_task_watch.ex) follows the stored location after disconnection.
These choices and projections add no entity.
A Group's `default_task_place` is a value on its record: `{kind: salix}`, `{kind: cloud_vm}`, or `{kind: station, device_id}`.
A coding Task's explicit `{kind: sandbox}` uses its [coding sandbox](#coding-sandboxes). Sandbox is not a Group default or an automatic Station candidate.
Comma exposes it in Settings > Models. BFT exposes it in Agent Swarm settings.
The product checks the configured location through the same placement contract as an explicit `runs_on`.
Without a configured location, a runtime-model Task uses automatic placement.
Without either a runtime model or a chosen location, a Task stays inside Salix.
A Loop Task runs inside Salix or on an explicit or Worker-bound sandbox (`{kind: sandbox}`). A non-sandbox station binding, a non-sandbox machine, or a runtime model without a sandbox place refuses Loop creation. The Group's default place gives way to Salix.
The BFT dashboard delegates New task through the Group's Router and uses the shared placement checks.
Meeting runtime placement has its own per-Meeting lifecycle.
A Router's Task from a person's Message in Comma, when that person has more than one computer connected (their own connected Stations that take Tasks, `SalixWeb.TaskStations.personal_computers/1`), is checked by [SalixIM.ComputerChoice](../../systems/apps/salix_im/lib/salix_im/computer_choice.ex). A Task aimed at one of them, `{kind: station}` or a Task inside Salix whose title or content carries that computer's device id or station id, is refused (`computer_choice_required`) until the conversation's newest 30 Messages show the person's choice, and the Router asks with a question card.
Only a structured answer refuses a Task on another computer (`computer_choice_other`): the choice picked on a question card, or a local-account card's bound computer. Words are a plain text match on names, ids and distinguishing name words, not an understanding of intent: a mention of the Task's computer lets it through, a clause with a negation counts for nothing, and a mention of another computer settles nothing, so the Router asks once. A which-computer card answered in words the match cannot place stands, so the Router does not ask twice. One computer, or a Task aimed at none, is not asked. A Worker binding, the Group's default place and automatic selection are the Router not aiming, and are unchanged. A failed lookup refuses nothing.
See [TaskPlacement](../../systems/apps/salix_im/lib/salix_im/task_placement.ex) and [TaskPlace](../../systems/apps/salix_agent/lib/salix_agent/task_place.ex).

A member of the Workspace (Comma's `PUT …/conversations/:id/run`) or the Task's Router (`im_api.internal.task.update` with `model` and/or `runs_on`; omitting `runs_on` keeps the Task's current place) may run a Task that exists on another model, and so perhaps in another place ([SalixIM.TaskRun](../../systems/apps/salix_im/lib/salix_im/task_run.ex)): the place is always named (never `{kind: default}`), and it and the model are checked as a new Task's are (`SalixIM.TaskPlacement.resolve/4`). A Router switch also enforces the Group's explicit `TaskModelSelection` policy inside Salix, checks `ComputerChoice` when moving onto a different personal computer, and records `by_agent_id` (instead of `by_user_id`) on the `task_run_switched` Message. Archived, coding (with `repo`), collaborative, and multi-session Tasks are not switched; Router switches also refuse completed and cancelled Tasks. The station that runs it now is invited first, with `replace` when it ran the Task already (a new Session takes the old one's place in the Task's thread); a station that refuses, or one too old to replace its Session, refuses the switch and nothing changes. A Worker inside Salix in the middle of a turn refuses the switch until the turn ends. Then the stations that ran it leave it (`task.leave`: their Sessions are handed nothing more, what they post is refused, and their turns are interrupted, not waited for, so a step in progress may finish; one not connected, or one that did not answer, is told again when it next says hello), the new one takes part and is given the Task from its start, and the Task's owner records the new `runs_on` (none inside Salix) and the Worker participant's delivery and `session_model` together, and writes the Worker a `task_run_switched` Message. A Worker inside Salix runs in a new Session made with the model (a Session takes its model when it is made) and reads the Task from its source start; a station's new Session is handed what its station had not answered. The Task keeps its id, Messages, status, labels and Router. Clients offer the switch on the Task panel's model and where the Task's model cannot start: a station's Session whose turn does not start posts its notice with `cannot_start`, which Salix keeps as a `task_run_blocked` Message ([SalixWeb.StationTasks](../../systems/apps/salix_web/lib/salix_web/station_tasks.ex)). A sandbox Task without a repository stays on its sandbox (`runs_on {kind: sandbox}`) and switches only its runtime model there (`{kind: runtime, provider: codex | claude, model?, reasoning_effort?}`, or null for the sandbox's default): its sandbox's station replaces its Session, nothing is placed, authorized or counted again, and a sandbox that is not running takes no Session (`sandbox_not_running`: a Message to the Task starts it); the Task's run lists the models its station runs (`task_models`) while it is connected. A coding Task is not switched: its Session holds the checkout. This adds no entity.
Salix keeps no Session for such a Worker. Salix is the station the Task is kept on, and a Session of the other station takes part in it, as between any two stations (`systems/station/docs/tasks.md`, [SalixWeb.StationTasks](../../systems/apps/salix_web/lib/salix_web/station_tasks.ex)): Salix invites the station before the Task is made (`task.invite`, answered at once; a refusal refuses the create), gives it every Message after what it had (`task.put`, until it has it), and takes what its Session writes as the Worker's Messages (`task.post`, once per key). The Worker Participant only authors those Messages: it is delivered nothing. Which Session of which station takes part, and how far it was given the Task, is a row of `station_task_sessions`.
Existing Sessions have no choice and follow their Agent.

#### Routing usage statistics

[RoutingMetrics](../../systems/apps/salix_web/lib/salix_web/dashboard/routing_metrics.ex) is a read-only projection of existing Task decisions, Session telemetry and model reference prices. It adds no entity or storage authority.

The Dashboard routing tab shows usage for Tasks created in the last 1, 7 or 30 days.
It reads at most 1,000 recent Group Tasks and 20,000 recorded model calls, without per-Task RPC or polling.
Partial Task history is labeled. Excess call volume requires a shorter period. Unavailable telemetry never becomes zero usage.
Saved configuration filters use the committed `routes` revision. All configurations keep separate route, revision and model rows.
The original Worker Session links usage to a decision even after a Task changes models.
Historical decisions without that ID use only an unchanged Worker Participant with the same Model Choice. Otherwise, usage stays unknown.
Completion rate is completed / (completed + failed), using current Task statuses, which can reflect later runs. It is not a quality grade or learning feedback.
Mean model time sums recorded model-call durations per Task with all recorded durations. Missing durations are excluded. It excludes tools and queueing. Selection time and tokens remain separate.
Input includes cache reads and writes. Reference API prices from the pinned models.dev catalog estimate each recorded Worker's call, with supported context tiers.
These estimates are not charges. They exclude subscription fees, discounts, Router work, route selection and tools. Unknown prices or usage stay unknown.
The displayed cost is the priced subtotal. The page flags incomplete Task, usage-report and pricing coverage.
Completed per estimated dollar uses completed or failed Tasks whose recorded calls all have prices and usage, including failed Tasks' costs. The page shows its inverse, estimated cost per completed Task.
It describes this cohort, not model quality or comparative superiority. These reports do not modify learning state or billing.

#### Adaptive Task routing

A route table learns when its `learning` switch is on (`task_model_selection.learning: true`, the Dashboard's "Learn from task results").
A Group table's evidence is the Group's. The platform route table keeps one evidence store for every Group it routes (scope `platform` in place of a Group id), and its arms are the models the platform's API keys serve, priced by the catalog. Neither reads or writes the other's evidence (decided by Haowen Sun, 2026-11-03): their route keys and descriptions differ, so no evidence could carry over.
Platform evidence takes Task results only: the feedback API answers 409 for a platform-routed Task, so no tenant can steer the platform's table.
A route is one row: a key and a description. The learner assumes nothing about what a key means, and routes never share evidence.
The arms of a route table are every Model Choice and reasoning effort the route editor offers the Group when the Task is made.
Catalog models carry a list `price` (`scripts/generate-model-catalog.mjs`). An arm without a price is never sampled; a route whose own model has no price keeps it.

After the decision model chooses the route, `SalixAgent.TaskRouting.Learner` chooses the arm. Its value is its expected completion rate (a uniform Beta prior) divided by its expected USD cost for one Task.
At most one Task in ten explores: it samples each arm's completion rate from its Beta posterior. Every other Task takes the best mean value among the route's configured arm and the arms with at least five samples.
The Task's id seeds both draws, so a retry chooses alike. Evidence is the last 1,024 samples of a route, kept by its key and description: a changed description starts new evidence, and other edits keep it.
The Task's selection metadata records the route's evidence (`learning_generation`), the arm (`learning_arm`) and why it was chosen (`learning_reason`).

A Task gives one sample when its status is published: a review a person accepted is `completed`, and a failed Task is `task_failure`, with the Worker Session's token use. Other endings give none.
An evaluator can grade a Task instead:
`POST /v1/runtime/agent-groups/:group_id/routing-learning/feedback/:conversation_id` accepts at most 4 KiB of JSON with `outcome`, optional `quality` and optional `resources`.
Outcomes: `completed`, `task_failure`, `timeout`, `infrastructure`, `unattributed`. Quality ranges from zero to one and applies only to completion.
Resources contain `input_tokens`, `output_tokens`, `cache_read_input_tokens`, `cache_write_input_tokens` and optional `seconds`. Total input includes both cache categories.
The tenant must own the Group. The Task must be in review or have status `completed`, `failed` or `cancelled`.
Salix takes the route and arm from committed selection metadata, and checks the original Worker Session ID and Participant model.
Identical feedback returns `duplicate: true`. Conflicting feedback, replacement Worker Sessions and changed routes return HTTP 409.
`GET /v1/runtime/agent-groups/:group_id/routing-learning` returns each route's samples and arms, the arm a Task takes when it does not explore first.
Infrastructure and unattributed outcomes do not count as successes or failures.
Permanent Task receipts prevent replay after window eviction. A PostgreSQL row lock and transaction commit each receipt and state update together. Group deletion removes both.
Resource and quality estimates use EMA. Timeouts do not estimate normal completion cost or duration.
Eligible actions meet the sample and posterior thresholds and have measured resources.
Selection ranks single-attempt completion probability, quality and time utility per estimated dollar. Otherwise, the initial table applies.
Exploration limits are estimates, not charge caps. Concurrent Tasks can share a probe choice. Learning adds no reference-model retry.
Disabling routing retains evidence. Changing the configured policy starts a separate generation. Existing Task models stay fixed.
To freeze a learned table, read it, remove `learning`, and save it through the Group API.
See [Learner](../../systems/apps/salix_agent/lib/salix_agent/task_routing/learner.ex), [storage](../../systems/apps/salix_store/lib/salix_store/task_routing_learning.ex), and [Task integration](../../systems/apps/salix_web/lib/salix/task_routing_learning.ex).

### Task agent

A Group's Task agent runs each Task of the Group that names no Worker, for every product ([SalixAgent.TaskAgent](../../systems/apps/salix_agent/lib/salix_agent/task_agent.ex)).
It is not an entity: the Group record holds its Agent id (`task_agent_id`, next to `default_task_model`), and the Agent is an ordinary internal Worker.
Reuse is sufficient because a Worker already has the Session, Participant and memory relationships a Task needs. Where the Task runs and its model stay values of the Task and the Group.

- Owner: Salix. Products, Routers and people do not create, name, configure, bind or archive it. `TaskAgent.ensure/2` answers the recorded Agent. A Group without one gets an Agent with a fixed id made from the Group id (`agt1_<group body>_0000000000000000001`, a snowflake body never generated), created as a Salix-owned preallocated Agent, so concurrent and repeated calls converge on one Agent before the Group records it. A guest (router-only) Tenant has no Task agent (`guest_group`).
- Comma: Comma migration `20261019230001_adopt_group_task_agents` ([Comma.Migrations.GroupTaskAgents](../../systems/apps/comma_core/lib/comma/migrations/group_task_agents.ex)) made the Worker that ran each Workspace's Tasks before (its stored default Worker, else its first unarchived internal Worker) its Group's Task agent, once; it created no Agent. That Worker keeps its name, so shipped desktop apps show the same executor. A Workspace without such a Worker gets the Agent Salix makes. Comma neither provisions nor reads a Workspace Worker: every Comma Task, Router-, product- or Linear-started, runs on the Task agent. Comma clients show a Task's place and model instead of its Agent ("on Mac Studio · Claude Sonnet"): Task reads and the Task status stream carry `run` (`place`: inside Comma, the Cloud VM or a station by name; `model`), read once per stream ([CommaWeb.SalixClient](../../systems/apps/comma_web/lib/comma_web/salix_client.ex) `task_run/2`). The Settings > Models `worker` entry and the admin `agent-models/worker` alias name the Task agent.
- Visibility: the Agent is not `hidden`, so Task code and memory consultation treat it as any Worker. The Router tools `agent.list`, `agent.get`, `agent.update`, `agent.rebind_runtime` and `agent.archive` leave it out ([AgentManagement](../../systems/apps/salix_agent/lib/salix_agent/agent_management.ex)), and BFT's Agent lists ask for pages without it (`page_agents/3` with `exclude_task_agent`, [BridgeForTeams.Agents](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/agents.ex)). A Salix node of the release before ignores that option and lists it until the rollout completes.

### Station Binding

A Worker can carry where its Tasks run: `station_binding` on its Agent record ([SalixAgent.StationBinding](../../systems/apps/salix_agent/lib/salix_agent/station_binding.ex)).
It is a value of the Worker, not an entity: the Worker, the station and the Task keep their identities and owners, and the binding only names a place and a model.

- Value: `runs_on` is `{kind: station, device_id}` for an exact physical or VMM Station, `{kind: sandbox}` for a sandbox of each Task's own, or `{kind: cloud_vm}` for the Group's Cloud VM. The [Cloud VM cutover](../agent-runtime.md#cloud-vm-cutover) rebinds each `{kind: cloud_vm}` Worker, its model kept and its revision advanced (`AgentControl.rebind_cloud_vm/2`): to `{kind: sandbox}`, or, in a Group whose Workload is on an Agent VMM Host, to that VM's station `{kind: station, device_id}`; afterwards no binding names `{kind: cloud_vm}`. The station form of a Group's own VM is accepted only on its Agent VMM Host (`SalixStore.ComputeGroupStation.vmm_group_vm?/2`); for a Cloudflare VM it is refused as `{kind: cloud_vm}` is.
  The Group's Cloud VM, one its Tenant's provider makes or on its Agent VMM Host, permits startup and Task placement. `cloud_vm.start` accepts the caller or a same-Group Worker, where the Cloud VM is not retired.
  A Worker binding supplies a default Task location and model; it grants no additional authority.
  New Group Cloud VMs use Cloudflare. Existing records retain their selected provider.
  `model` is a runtime Model Choice with provider `codex` or `claude`. Without a model id, the Station uses that runtime's authorized default.
  `binding_revision` counts rebinds.
- Owner and checks: Agent Control writes it on create, configure and `rebind_station_worker` (revision CAS). Only a Worker takes one; the model must be a catalog model of that runtime ([AgentControl](../../systems/apps/salix_agent/lib/salix_agent/agent_control.ex)).
- Tasks: a bound Worker is an internal Worker. `im_api.internal.task.create` gives each of its Tasks the binding's `runs_on` and model when the call names none; a call may name the same place and a model of the same runtime ([SalixIM.Provider.Internal](../../systems/apps/salix_im/lib/salix_im/provider/internal.ex)). The Task then runs on that station as any `runs_on` Task: a desktop station must be connected and take Tasks (`tasks` 2), the Cloud VM need not be running, and a named model must be one the station reports. A device that cannot take Tasks is refused with a reason ([StationReadiness](../../systems/apps/salix_store/lib/salix_store/station_readiness.ex)): `device_needs_station` (no `tasks`: the old connector; install the Comma desktop app or the station) or `station_outdated` (an older `tasks`; update the desktop app, or `comma-station update` on a standalone station). The BFT Devices page shows the same notice per device. Comma's Settings > Devices rows and device reads carry the same reason as `tasks_readiness` (`ready`, `device_needs_station`, `station_outdated`, or `offline` while the device is disconnected) with the station's `task_models`, projected from the device record the page already reads ([Comma.Devices](../../systems/apps/comma_core/lib/comma/devices.ex)). An Agent's `device.get` and `device.list` carry `tasks_readiness` for a connected device (`ready`, `device_needs_access`, `device_needs_station` or `station_outdated`) and the device's `station_id` ([SalixWeb.EnvDispatch](../../systems/apps/salix_web/lib/salix_web/env_dispatch.ex)). A computer below Full access reports no `tasks` capability. For that computer the Agent reads `device_needs_access`, and the user raises Access. They give no `tasks_readiness` for a device that is not connected, because the Cloud VM takes a Task while it sleeps.
- Creation: BFT's "Run on a station" ([BridgeForTeams.Agents](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/agents.ex)) and the raw Agent API create or move bound Workers. Agent Control refuses External Runtime Workers (`runtime_config` kinds external, connected_runtime, compute_workload); `runtime_config` takes only kind internal.
- Stored Pi and Kimi Workers retain their archive reason and data. Current Station bindings support Codex and Claude Code.

### Retired Sessions

Salix no longer runs External Sessions. Their stored records stay where they were written: one `state.json` object and one record stream per Session under `agents/<agent_id>/external_runtime/sessions/`. No release deletes them.

- Reads: [SalixAgent.RetiredSessions](../../systems/apps/salix_agent/lib/salix_agent/retired_sessions.ex) lists and reads them as `runtime_kind: "retired"`, `read_only: true` and status idle. [SalixAgent.Runtime](../../systems/apps/salix_agent/lib/salix_agent/runtime.ex) adds them to the Agent's Session list and reads one when the internal store has no Session of that id. Billing history includes the usage they recorded. They cannot be forked, compacted or consulted.
- Input: PostgreSQL Session birth is the identity authority ([InternalSessionStore](../../systems/apps/salix_agent/lib/salix_agent/internal_session_store.ex)). Import preserves external markers and markerless retired history as retired rows. Delivery answers `session_read_only`; no internal Session can reuse that identity. Historical S3 body availability does not control online admission.
- Work: PostgreSQL birth rows retain retired identity. The due dispatcher and owner-start work query select only internal Sessions.
- Conversation consumption: [ConversationConsumer](../../systems/apps/salix_agent/lib/salix_agent/conversation_consumer.ex) recognizes the PostgreSQL retired birth as a terminal source. Log recovery completes without input or rejection writes to those Sessions, after any pending Triage command escalation through the Conversation owner. Storage failures remain retryable. An explicit Router reset can replace a retired Session with a new internal Session identity.
- Meeting bots keep their LLM capability ([SalixAgent.MeetingLLMCapability](../../systems/apps/salix_agent/lib/salix_agent/meeting_llm_capability.ex)): it is minted per meeting connect, bound to the Connector run, and used only for `/llm/chat` ([SalixWeb.RuntimeProxy](../../systems/apps/salix_web/lib/salix_web/runtime_proxy.ex)).

Every Agent takes the platform's media settings: one image generation, video generation,
vision describer and analyzer configuration each, paid for by the platform ([MediaSettings](../../systems/apps/salix_agent/lib/salix_agent/media_settings.ex),
stored at `ctl/system/media_settings.json`, edited on the dashboard's Media settings page).
Image input follows the chosen model. A catalog choice that the Tenant's own Codex subscription serves
generates images with `gpt-image-2` through that subscription pool instead
([billing-models](../billing-models.md#codex-subscription-images)). This adds no entity.

Members choose their own Profiles' models or Comma's built-in model (decided by 左子健, 2026-10-08), so the
Comma Model Selection Policy that listed selectable global templates is retired. The administrator support path
sets a catalog choice or the platform model. The `comma_model_selection_policy` table stays until a later release drops it.

The Model Catalog is separate from Profiles because a Profile binds models to one provider
connection. The catalog says that `openai/gpt-5.5` at OpenRouter and `gpt-5.5` at OpenAI are
the same model, which no account can express.
Its identity is the catalog model id, platform-wide. [SalixAgent.Models](../../systems/apps/salix_agent/lib/salix_agent/models.ex)
owns it as read-only data compiled from `priv/model_catalog.json`.
`scripts/generate-model-catalog.mjs` reads the committed models.dev snapshot. `scripts/refresh-model-catalog.mjs` updates that snapshot.
Source mappings and subscription limits stay in `scripts/model-sources.json`.
Context window caps by vendor and family stay in `scripts/model-limits.json`; a cap is a product limit, not a model fact.
Models and routes the snapshot lacks stay in `scripts/model-additions.json`. A model or route leaves the catalog only when its `removed` names it.
A release changes the catalog. No runtime path changes it.
Sources name what an account pool account connects to. Model choices and accounts may
reference catalog ids and source ids; the catalog references neither.

A Profile has one structure and one logic for Comma and its stations:
[systems/profiles](../../systems/profiles/src/lib.rs) holds the sources, the Profile, which Profiles
serve a request and in what order, and how a runtime is given one. Salix loads it as a NIF
([SalixAgent.Profiles](../../systems/apps/salix_agent/lib/salix_agent/profiles.ex)); a station loads it
in its mesh addon. Both store a Profile as that structure: an AccountPool record is the Profile
with the server's fields beside it (sealed credentials, versions, email); a station's config.json
profile is the Profile with the station's beside it (home, key, share). The APIs keep their earlier
shapes. This adds no entity.

A catalog choice is a Model Choice with a catalog model id, a reasoning effort
and `allow_paid`, and no endpoint or credential. [AccountPool](../../systems/apps/salix_agent/lib/salix_agent/account_pool.ex)
chooses the Profile for each request: enabled subscription accounts whose plan serves the
model first, then, when `allow_paid` is true, enabled API-key accounts whose source serves it.
Only the Tenant's own Profiles serve a catalog choice; the platform pays only for the Comma
model (decided by 左子健, 2026-10-08: members choose their own Profiles' models or one Comma
model, whose underlying model they do not see).
A platform Profile is an ordinary API-key Profile stored under the reserved platform Tenant
(`SalixStore.Ids.platform_tenant_id/0`).
A platform Profile serves three things: a Platform Model tier that pins it by id, the platform route table's
models (each on the first platform API key in serving order that serves it, `platform_key/1`), and each Tenant's platform Router
(every enabled platform key that serves its model, in serving order, failing over before output).
Serving order is the optional `priority` value on an API-key Profile, an integer from -1000 to 1000 (absent counts as 0),
higher first, then by id ([SubscriptionStore](../../systems/apps/salix_agent/lib/salix_agent/subscription_store.ex) `usable_api_keys/1`).
It is a value on the Profile, not an entity. A Tenant's own API keys use the same order, but the Comma API does not write `priority`, so they keep id order.
Salix operators add, edit (name, priority, key), disable and delete platform Profiles and turn their models off and on
on the dashboard's Platform Profiles page
([PlatformProfileLive](../../systems/apps/salix_web/lib/salix_web/dashboard/live/platform_profile_live.ex)).
The page reads one bounded projection, `AccountPool.platform_snapshot/1`: up to 50 platform API keys in serving order with the models each offers and serves,
and per model the first serving Profile, its fallbacks, and the Profiles that turned it off; it reads the Platform Model settings once and no Tenant configuration.
`agent.models` and the catalog choice never list or accept a platform Profile's models.
`agent.models` and the BFT model list use the local catalog and Profile state.
The routing editor uses that same local list, scoped to its optional tenant-owned Profile and product model policy.
Saving refreshes local account state. Inference keeps the normal model and Profile authorization checks.
A Profile's `disabled_models` lists the model ids its owner turned off, at most 500.
The Profile serves none of them: not automatically, not when an Agent keeps to it, and not in
`agent.models` or the Comma picker. The list holds exclusions, so a model added to the catalog
starts on.
A Cloud VM runtime bound to a subscription account receives the whole credential, so the
runtime's own CLI does not read the list either.
Every subscription provider is a plan. Its pool route sets the wire protocol;
the catalog route gives only the request id.
A request that fails before output moves to the next candidate, across providers.
It never falls back to platform credentials, and it is billed as tenant-funded.
A catalog route binds its Profile only at dispatch. Every step before dispatch therefore
stays provider-neutral: the request is not encoded for a protocol or a request id, and each
candidate's provider encodes it. Paths that post a resolved route themselves, such as the
site LLM proxy, send a catalog or subscription route through the same dispatch.
An Agent kept to an API-key Profile pays for it: its choice is stored with `allow_paid` true.
Where the Tenant's own Profiles will run a catalog choice that pins no Profile, the write asks `ModelChoice.choose/3` with `served: true`.
The choice is then stored only when an enabled Profile can serve it as asked (`AccountPool.choice_served/3`): an enabled subscription
whose plan serves the model, whatever its sign-in or usage state, or, with `allow_paid` true, an enabled API key or Custom endpoint
that serves it. Otherwise it refuses with `model_not_served`, or `pay_per_use_required` when only keys serve the model.
These writes ask: a Task Session's model (a Router's `task.create` model or an automatic route) in a standard Comma Workspace,
in BFT and in a standalone Salix Group, and a standard Comma Workspace's model settings (Agent models and the default Task model).
A Team Workspace does not ask, because its catalog choices run on platform keys; nor do migrations, seeds, management writes
and a Router that a platform Router mark replaces. With more than one bounded page of Profiles the check passes.
The Comma picker turns `allow_paid` on when a member picks, with an automatic account, a model only keys serve.
A stored choice can still lose its Profiles later.
When no Profile can serve the choice at all, the request fails without retries as `model_unavailable`,
and the stop notice tells the member to choose another model or enable an account that serves it.
When only the Tenant's API keys serve the model and the choice does not allow pay-per-use, the stop is still
`model_unavailable`, but it carries `pay_per_use_required` and says so. A Worker's Task report then tells the Router
to ask the requester before it allows pay-per-use ([WorkerTaskFailureReport](../../systems/apps/salix_agent/lib/salix_agent/worker_task_failure_report.ex)).
An OpenCode Go Profile can also be signed in with the member's OpenCode Console account ([OpenCodeConsole](../../systems/apps/salix_agent/lib/salix_agent/open_code_console.ex), a device code). It stays an `opencode-go` API-key Profile: the Console's access token is its key, the single-use refresh token is sealed beside it, and AccountPool renews the token three days before it runs out, one renewal at a time per Profile. A later sign-in to the same Console account renews that Profile. Requests through an OpenCode Go key carry `x-opencode-session`, one per Session.
A Custom Profile lists the model ids its endpoint serves. A catalog choice can also name
one of these ids when it is not in the catalog. Only that API key serves such an id, so the choice
is pay-per-use: it is stored and read with `allow_paid` true ([ModelChoice](../../systems/apps/salix_agent/lib/salix_agent/model_choice.ex)).
When that Profile is removed, a stored choice still reads as the model id: the settings page shows it, and
the Agent's input stops as `model_unavailable` until the member chooses another model. The Profile's optional `model_info` says, per
listed id, its context and output limits, whether it takes images and its reasoning efforts;
an id it says nothing of has no efforts, a 32,000-token output limit, no context limit and no
image input.

A runtime choice is a Model Choice for a Worker on a Codex or Claude Code
runtime. It holds a catalog model id that the runtime can run, the runtime provider
and a reasoning effort. It has no endpoint or credential, because the runtime uses its own login.
On a connected device, dispatch sends the Session's runtime choice, else the Worker's. The model,
model provider and effort that the device reports for the runtime, live or recorded in an older
binding, are observations and not choices. Without a choice, dispatch sends no model, and the
runtime runs its own default. BFT gives a new Codex or Claude Code Worker the provider's flagship
(`claude-fable-5-1`, `gpt-6-astra`) at `medium` effort ([BridgeForTeams.RuntimeModels](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/runtime_models.ex)).
Its Configure form changes the choice. Detect asks the Connector which models the runtime
lists now (`runtime_models`) and offers the catalog models among them.
The [Session kernel](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Query.lean) owns immutable internal Session values and their admission and lifecycle decisions.
The Actor and [PostgreSQL Store](../../systems/apps/salix_agent/lib/salix_agent/internal_session_store/pg.ex) select the current committed revision.
Materialized Session records retain canonical queue work fields in the immutable `accepted_input` tuple.
This value reuses the Session record and queue identity. It adds no ledger, lifecycle owner, or billing authority.
The [materializer](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Query/Materialize.lean) creates it, and model/compaction projections omit it.
[InternalSession](../../systems/apps/salix_agent/lib/salix_agent/internal_session.ex) exposes handles, event application, and consumer queries.
The [Session commands](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Command.lean) own input acceptance and activation across external observations.
The [command driver](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/CommandDriver.lean) retains the native Revision and continuation through staged writes and commit confirmation.
The [batch continuation](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/BatchExecution.lean) retains remaining events and reducer continuation until the captured batch completes.
These are operation-local Session projections, not new identities, durable records, or lifecycle owners.
The [pending revision](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/PendingRevision.lean) retains the baseline, working Session, events, and HWM.
The [native Revision](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Revision.lean) retains an absent or committed baseline and its pending work.
Its planning continuation retains materialization results. Activation reuses the pending revision before commit.
Wait expiry selects its control event inside the kernel.
The [storage delta](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/StorageDelta.lean) describes changes to existing Session facts.
The Store holds one frozen submission: Session address, expected revision, captured owner epoch, storage revision, and delta.
Unknown settlement reuses this submission. It does not rerun events or grant a new owner epoch.
Agent and Session row locks protect the authority check and commit together. Storage errors do not create a committed baseline.
The host Revision exposes read-only projections. It is not a second lifecycle authority.
The [archive publisher](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/ArchivePublication.lean) owns captured-window cuts, adoption, and archive-advance construction.
Its resident cursor is a request-local Session projection. It adds no identity, durable record, or independent lifecycle authority.
The [presentation policy](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Presentation.lean) owns diagnostic disclosure and repair transitions.
The [settlement policy](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Settlement.lean) owns terminal acknowledgments and onboarding completion.
The [restart planner](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Restart.lean) selects recovery batches from external observations.
The [request projection](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Request.lean) owns context selection, source annotations, attachment provenance, runtime-page sizing, and request guidance.
It encodes the final provider request from the resident Session. External attachment reads do not transfer the Session or intermediate message lists.
It is a transient projection of Runtime Session, not another Session identity or durable owner.
The [provider projection](../../systems/native/verified_kernel/runtime/VerifiedKernel/Provider/Dispatch.lean) owns agent-loop wire encoding, response parsing, stream reconstruction, and retry decisions.
Its stream value is request-local and resident in the kernel. It has no durable identity, storage format, or lifecycle outside the network request.
The [HTTP adapter](../../systems/apps/salix_llm/lib/salix_llm/http.ex) performs network I/O and delivers the kernel's callbacks.
The Actor executes requests through its [I/O adapter](../../systems/apps/salix_agent/lib/salix_agent/internal_session/command.ex).
Command continuations and Actor checkpoints are ephemeral values. They create no additional durable identity or lifecycle owner.
The [runtime failure-reply projection](../../systems/apps/salix_agent/lib/salix_agent/guard_failure_reply.ex) retains one notification attempt and its outcome for the current Session activation across compaction. Notification settlement does not complete accepted tool work or provider-card obligations. The Session owns the projection and retires it after acknowledgment. It is not another request or delivery owner.

[PrivateChatStatus](../../systems/apps/salix_im/lib/salix_im/private_chat_status.ex) projects Session Activity to native Telegram, WeChat and Signal typing indicators.
The current Router owner scopes this transient presentation to accepted source messages and the active IM Connect peer.
Provider tickets and refresh timers remain in memory. They add no Message, Task lifecycle, or durable identity.

[LarkSuiteProgressCard](../../systems/apps/salix_im/lib/salix_im/lark_suite_progress_card.ex) projects the same Session Activity to one Feishu or Lark interactive card per Router turn, for each request for the bot ([LarkMessageAck](../../systems/apps/salix_im/lib/salix_im/lark_message_ack.ex)): a person's message of a private chat, one that mentions the bot, one that answers an open question card, or a reply in a group thread where one person alone talks with the bot. Other group talk reaches the Router without a card or a reaction.
The request gets `OnIt` and the card as soon as the Router, in the cloud or on a CMFT machine, takes the message. The actor removes `OnIt` when that message's turn ends. A request in a Task thread gets `OnIt` alone, removed when the Worker's turn ends. It shows the elapsed time, the running step and the finished steps.
When the activation no longer holds the message, it collapses in place to the total time. It is never taken back, because Feishu and Lark show a "recalled a message" notice for a deleted message. A turn whose message the idle Router never showed ends at once when the Router sent a message or Task card in the chat, else after 2 minutes.
The turn has no fixed length: each read that shows the Router working renews it, and a turn not renewed for 30 minutes ends. A CMFT machine keeps a silent turn live with a `working` report every 2 minutes.
A CMFT machine's steps come from its tool calls through Comma's MCP gateway and from the tools it reports in its `cmft.draft` reports (`SalixAgent.ActivityEvent.external/3`).
It names a step only while every source of the activation belongs to the chat. The Router owner keeps the card address and timers in memory. They add no Message, Task lifecycle, or durable identity.

[SlackRouterStatusActor](../../systems/apps/salix_im/lib/salix_im/slack_router_status_actor.ex) is the only writer of a Slack thread's assistant status and of the `:eyes:` mark on a request for the bot: a DM, a mention, an answer to an open question card by its decider, or a reply in a thread where one person alone talks with the bot. A request in a DM or a one-to-one thread shows the status; any other request gets `:eyes:`, removed when that request ends (a reply, its turn, an error, or 30 minutes). Other thread talk reaches the Router without a status or a mark.
The Router owner keeps the window as a disposable record per connect. It adds no Message, Task lifecycle, or durable identity.

[ThreadPeople](../../systems/apps/salix_im/lib/salix_im/thread_people.ex) is the disposable record of who wrote in one Slack, Feishu or Lark thread, at most two people, which tells a one-to-one thread for the three surfaces above. Ingress owns it: it writes the author of every message it delivers or drops as addressed to someone else, and starts a record only at the thread's root or from a complete loaded history. A record not written for 7 days reads as absent, and an absent record is never one-to-one. The status window cannot hold it (20 threads per connect, rewritten on each status), and the thread participation markers record the bot, not the people. It adds no Message, Task lifecycle, or durable identity.

## 3. Conversations and messages

| Concept | Meaning and boundary |
| --- | --- |
| Assistant Chat / Router Conversation | Comma's fixed Router Conversation for the current Group. Group users share this Conversation. A person's message there that names a model (`[name](comma:model/<id>)`, with `?effort=<effort>` when one is chosen: the composer's @ model) reaches no Participant: it starts a Task with that model and the rest of the words ([ModelMentionTask](../../systems/apps/salix_im/lib/salix_im/model_mention_task.ex)). The person owns that Task and writes its first Message; the uploads the words name are shared into the Task agent's VFS at the same paths, while files on the person's computer stay with their one Message. The Router answers with the Task and is told about it without a round of its own. A message that names, and no model, a person the author may send Task requests to (`[name](comma:request/<grant id>)`: the composer's @ request) also reaches no Participant: the rest of its words go to each person it names as a Task request of their own from the Workspace owner ([RequestMention](../../systems/apps/salix_im/lib/salix_im/request_mention.ex), through `SalixIM.Ports.TaskRequests`), once per Message; its files stay in the chat. A message that names people of the author's People for a Collaboration (`[name](comma:share/<user id>)`: the composer's @ Collaborate group) reaches no Participant either: it starts one Collaborative Task with all of them, the rest of its words its first message ([ShareMention](../../systems/apps/salix_im/lib/salix_im/share_mention.ex), through `SalixIM.Ports.Collaborations`), carrying uploaded workspace files named in the message into the Collaborative Task's own `/task/<id>/uploads/` folder (visible to all participants, including invited guests) while stripping files kept on the sender's computer, and the Router answers with the Task and is told only that it started. A message naming both a shared task and requests starts and sends nothing. |
| Conversation | The aggregate for visible collaboration facts. Its main kinds are user_chat and agent_task. |
| Message | An ordered Conversation fact with an explicit sender, content, reply relationships, and optional attachments. Home can show owner-projected platform content. Views omit delivery control events and provider prompt envelopes. |
| Participant | A Conversation delivery target. An Agent target identifies an Agent and an explicit Session (reusing `task_worker_agent_id` across up to 6 Task worker Sessions via optional `target_key` / `slot`, where `target_key: nil` is the primary `"lead"` and non-nil slugs identify secondary Sessions without adding a new entity). It is not a Message sender alias. |
| Reply / Thread Reference | Relationships between messages. Internal replies use canonical Message IDs. |
| Delivery | Sending a committed Message to a Participant target. Message persistence and target receipt are different facts. |
| Draft | Transient Participant text. It is not a Message, append intent, delivery receipt, or success signal. |

Owners and entry points:
[Comma.AssistantChats](../../systems/apps/comma_core/lib/comma/assistant_chats.ex),
[RouterConversationInput](../../systems/apps/salix_im/lib/salix_im/router_conversation_input.ex),
[ConversationServer](../../systems/apps/salix_im/lib/salix_im/conversation_server.ex),
[ConversationActor](../../systems/apps/salix_im/lib/salix_im/conversation_actor.ex),
[ConversationMessage](../../systems/apps/salix_im/lib/salix_im/conversation_message.ex),
[Participant owner](../../systems/apps/salix_im/lib/salix_im/conversation_participant_actor.ex).

Conversation mutations pass through ConversationServer to ConversationActor.
Message body locations and `body_updated_at` are PostgreSQL projections of the same Message, not separate lifecycle owners.
[Conversation archival](../../systems/apps/salix_im/lib/salix_im/conversation_archive.ex) uses existing Message revisions and the Conversation revision for immutable addresses.
[Its worker](../../systems/apps/salix_im/lib/salix_im/conversation_archive_worker.ex) schedules bounded owner commands for idle or accumulated hot bodies.
Publication updates locations and evicts matching PostgreSQL bodies together. Body changes return that Message to the same archive path.
Conversation deletion retains current catalog and PostgreSQL cleanup.
Updated owners also remove visible retired or unpublished objects in the owned segments prefix.
Older owners can leave uncataloged objects after deletion, without later automatic cleanup.
Every Agent Participant consumes the Conversation's ordered log, including internal and external Router, Worker, and Meeting runtimes.
The existing Session owns progress by Participant ID and commits progress with pending input.
This progress is Session state, not another queue or domain entity. Session birth owns runtime placement.
Router reset transfers all source positions into the new Session generation.
Conversation owns the deployment start position. Participant activation owns the reassignment start position.
An existing Conversation initializes at its current tail before the first new append or source read.
The owner permits exclusion of predeployment unadmitted inputs. Stored history and already admitted Session work survive.
Reassignment uses the current tail, including reuse of an existing Router, Session, and Participant.
Provider ingress stores checked input facts with the Message. Context-only input retains its no-wake policy and original provenance.
Explicit redelivery is a Message request referencing the original Message, not a separate delivery owner.
See [ConversationSource](../../systems/apps/salix_im/lib/salix_im/conversation_source.ex)
and [ConversationConsumer](../../systems/apps/salix_agent/lib/salix_agent/conversation_consumer.ex).
Provider Participants consume the same Message log and own their completed cursor and exact platform receipts.
Provider commands and status projections are targeted app events, not a second queue or delivery entity.
The Conversation's `provider_status_version` deduplicates status publication and identifies committed recovery work. It is not an authorization value.
The product owner permits disposal of pre-cutover Agent and provider backlog. Stored Messages and admitted Session inputs survive.
The [Conversation recovery index](../../systems/apps/salix_store/lib/salix_store/conversation_log_recovery.ex) coalesces unfinished consumption by Conversation identity.
One PostgreSQL transaction publishes each append with its metadata tail, refs, search target, and recovery target.
Metadata changes also publish their target in the same transaction. Recovery consumes committed facts and retires the exact observed target after consumer progress.
Recovery does not complete prepared S3 publication or repeat a metadata mutation.
Participant filter or binding changes also register recovery. Owner-local membership revisions reject cleanup from a stale observation.
This is a discovery projection, not another Message, delivery queue, or lifecycle owner. Recovery queries only due rows, not the Conversation catalog.
Ordinary Message append does not mutate Participants. Explicit Conversation creation initializes metadata, Participants, and an optional first Message in one transaction. Participant owners retain subsequent lifecycle and delivery mutations.
Visible canonical replies require an explicit provider send operation. Plain model output does not append a Message.

`platform_message` is a presentation value on an existing Message, not another message identity or delivery authority.
It carries the messaging provider, display role, and safe body or attachment label for Home. A sent or received image may also carry the blob ref and owning Agent that Home reads it through.
Provider input keeps its original Agent target and private prompt. A successful Router send with a receipt identity records a display event with no delivery targets.
The Conversation owner stores the send value. Bounded reads derive the input value from its trusted sender body.
Home readers are every Group user. An unreadable Group record presents neither value.
WeChat replies reuse Message reply relationships. The owner resolves the checked input through its request identity and stores the parent Message ID.
This display relationship does not change the WeChat request or create a delivery target.
Implementation: [platform projection](../../systems/apps/salix_im/lib/salix_im/platform_message.ex),
[provider dispatch](../../systems/apps/salix_im/lib/salix_im/provider.ex),
[chat projection](../../clients/packages/core/src/chat/model/conversationChannel.ts).

A widget (`dynamic_ui`) is a versioned Message content value backed by existing attachment blobs, not a separate application entity.
Its `version` is the lowest runtime level that shows it. The Agent tool derives it from the card kinds and chart form the widget uses.
A client carries one runtime level. It shows the summary of a widget above that level, so an older client never shows a widget in part.
The [level contract](../../clients/packages/chat-contract/src/dynamic-ui/level.ts) states when a change raises the level.
It renders outside message bubbles and can fill the conversation width.
Its `ui_ref` projects the existing blob UUID rather than introducing another content identity.
The Message owns immutable HTML, JavaScript, initial data, and summary. Existing reply/thread relationships connect new versions.
The device owns temporary UI state, scoped by account, Workspace, and blob identity.
Existing Task and schedule owners retain business lifecycle authority.
A checklist item can carry actions. Like card actions, a click only proposes a request that the user sends; the Router then acts with its own tools, such as calendar, reminders or Routine.
A Worker composes UI content within its existing Task. Router routing and Task ownership stay unchanged.
Implementation: [Agent tool](../../systems/apps/salix_agent/lib/salix_agent/tools/dynamic_ui.ex),
[attachment owner](../../systems/apps/salix_im/lib/salix_im/conversation_attachments.ex),
[client widget](../../clients/packages/app/src/components/chat/dynamic-ui/DynamicUiWidget.tsx).

A question card (`question`) is an Agent Message content value, not an entity, and its answer is an ordinary user Message with a `question_answer` block.
It is not a Capability Request: the Agent's turn ends when it asks, so no tool call waits for the answer, and the transcript keeps both facts.
The Conversation owner admits an answer against the question it replies to. Clients read the card's state from the transcript; nothing stores it.
Implementation: [contract](../../systems/apps/salix_im/lib/salix_im/conversation_question.ex),
[client state](../../clients/packages/core/src/chat/model/questionStates.ts),
[card](../../clients/packages/app/src/components/chat/question/QuestionCard.tsx).

A Mac app card (`mac_app_item`) is an Agent Message content value, not an entity: one item a Mac apps tool made or found (an event, a reminder, a note, a person, a place), copied from the tool result.
The Mac app keeps the item. The card is a snapshot and is not updated when the item changes.
Salix keeps only the known fields, at most five cards, and adds a plain-text fallback block for clients that cannot draw them.
Implementation: [contract](../../systems/apps/salix_im/lib/salix_im/mac_app_item.ex),
[tool result cards](../../clients/apps/electron/src/main/modules/mac-apps/cards.ts),
[card](../../clients/packages/app/src/components/chat/mac-apps/MacAppItemCards.tsx).

A Mini App card (`mini_app`) is an Agent Message content value, not an entity: `{app_id, app_version, name, summary}` of one deployed [Mini App](#mini-app) Version.
The Task's worker Message carries a text block with the same summary, so Router delivery, Task Share and notifications see only the summary.
Clients draw the card with the Version inline and hide the duplicate text.
Implementation: [contract](../../systems/apps/salix_im/lib/salix_im/conversation_message.ex),
[client part](../../clients/packages/core/src/chat/model/conversationChannel.ts),
[card](../../clients/packages/app/src/components/apps/).

### IM question cards

A Slack, Feishu, or Lark send's `question` parameter is a send parameter, not an entity, like the Comma question card above.
It puts one to six options (the recommended one last and preselected) or a text field on the message, with a button that sends the answer.
It may name who decides (`assignee`: a provider user ID, or an email the provider directory resolves); without one, the sender of the message the send answers decides, when that message is of the same chat.
The card mentions the decider and says it waits for them; a Slack card also carries `:bell:` while it is open and `:white_check_mark:` once closed.
Anyone in the chat may answer. The first answer enters the Router as that person's message in the card's thread, through the same ingress as what they type there.
A delivered plain reply in the card's thread after the card, by the decider (by anyone, when the card names nobody), answers it too and closes the newest such card only.
The provider receipt keyed by the card's message takes one answer per card, press or reply; a later press only tells the presser.
The card then shows who answered what. That update is presentation: a failed update leaves buttons whose press the receipt refuses.
[OpenQuestionCards](../../systems/apps/salix_im/lib/salix_im/open_question_cards.ex) keeps the cards still open in each thread so a reply can find its card: a disposable projection of the card Messages, with no authority, at most 5 per thread, each forgotten after 7 days.
No Router turn waits for an answer: a card is only a message.
Agents cannot send interactive Slack blocks themselves; only the runtime draws the card.
QQ keeps its own buttons (`qq.send_message`), and Telegram keeps `question.request`.
Implementation: [contract](../../systems/apps/salix_im/lib/salix_im/question_card.ex),
[Slack card](../../systems/apps/salix_im/lib/salix_im/provider/slack/question_card.ex),
[ingress](../../systems/apps/salix_im/lib/salix_im/provider_http.ex),
[Lark ingress](../../systems/apps/salix_im/lib/salix_im/lark_inbound.ex).

## 4. Tasks

| Concept | Meaning and boundary |
| --- | --- |
| Agent Task | Durable delegated work represented by an agent_task Conversation. It is not a Runtime Session. |
| Task Lifecycle | The business state owned by Conversation.status. Session termination does not establish Task completion. |
| Human Review | Version-checked acceptance by a human. Router completion after verified delivery is a separate path, not evidence of human acceptance. |
| Task Label / Proposal | A Group's classification catalog and label approval decisions. |
| Archive / Restore | Shared Task archive transitions with a saved restore status. Archival is not deletion or an independent running lifecycle. Any ended Task can be archived. Archive clears a Task Schedule binding in the same write; the Schedule answers `inactive` at its next window and is deleted. Restore does not rebind it. |
| Task Share | A public, read-only link to one Task up to a saved Message cutoff. It is Comma product authorization, not a Task fact or a login. |
| Document Share | A public, read-only link to one Markdown file that an Agent sent in a Task. It is Comma product authorization, not a Task fact or a login. |
| Task Request Grant / Task Request | A Workspace owner's permission for one person to ask that Workspace for Tasks, and one such ask waiting for the owner's decision. Neither is a Task, a Membership or a Conversation. See [Task Request](#task-request). |
| Loop Task | A Task for work that repeats or keeps watching something. It is a Task that shows one Background Loop it requested, not another entity: the Loop holds the work's cadence, limits, runs and state. It is not a Task Schedule. |
| Task Panel Dismissal | A User's acknowledgement that clears one settled Task from the chat Task panel on every device. It is not Task lifecycle, Archive, or review acceptance. See [Task Panel Dismissal](#task-panel-dismissal). |

Owners and entry points:
[ConversationActor](../../systems/apps/salix_im/lib/salix_im/conversation_actor.ex),
[Task labels](../../systems/apps/salix_store/lib/salix_store/task_labels.ex),
[TaskArchive](../../systems/apps/salix_im/lib/salix_im/task_archive.ex).

Conversation status remains the sole Task lifecycle authority.
The owning Router may complete a plain one-shot Task after verified delivery with no pending work or human decision.
It completes a [Loop Task](#loop-tasks) the same way when the Loop Task's work is done. A Loop Task's Loop that ends at its run limit or end time completes it too.
Schedule-bound, product-assigned Triage and legacy Workflow Tasks cannot use this completion path.
Human acceptance of a Task without a bound Schedule checks the exact reviewed version before completion.
Scheduled runs cannot complete their parent Task through that acceptance command.

A user can end an in-progress or in-review plain Task or Loop Task by hand as completed or cancelled.
[TaskManualStatus](../../systems/apps/salix_im/lib/salix_im/task_manual_status.ex) checks the exact version in the Conversation owner and records `manual_status_change` on the Conversation.
The owner then appends a hidden runtime system Message (`task_manual_status`) to each active Router Participant unless the Task is router-isolated (Collaborative, privacy, cross-swarm ask, or dreaming), and on cancellation to each active Worker Participant.
The Worker notice is a soft stop: a running step can finish. Schedule-bound Tasks reject this path.
Triage and legacy Workflow Tasks accept only the review acceptance, `ready_for_review` to `completed`, as the accept command does.
While the Task keeps the manual status, its Router can change the status only in a turn started by a human Message sent after the change.
Any later status change clears `manual_status_change`.
This adds no Task, status or decision entity.

A Task milestone is a `milestone` block on an ordinary Agent Message, not an entity or a Task field.
Existing values cannot carry it: Task status is one lifecycle value, and Session records are disposable runtime history outside the transcript.
An Agent records one when it finishes a key step. Milestones only append, and the Message's time is the step's time.
Clients project them only as the Task's Activity, never in a transcript, grouped under the requests and Loop runs before them and linked to the shown Message with the result.
A milestone-only Message notifies no Participant and does not change Task status.
A station-hosted Task keeps the same value on its station's entries: a `chat_post` post carries the milestones, and a post of milestones alone is a `milestone` entry.
That entry kind is a storage layout for the same Message value, not an entity.
See [Task milestone content](../salix/conversation-owner-actor.md#task-milestone-content).

The Task Feed (`salix_task_feed_entries`) is an explicit read-only PostgreSQL projection of canonical `agent_task` Conversations and their Messages (initial briefs, milestone blocks, and visible Agent results). It adds no domain entity and holds no lifecycle authority: [SalixIM.TaskFeed](../../systems/apps/salix_im/lib/salix_im/task_feed.ex) updates rows inside the Conversation owner's source transaction ([ConversationPGStore](../../systems/apps/salix_im/lib/salix_im/conversation_pg_store.ex)), materializing the initial `brief` entry on Task creation and grouping each progression round (`brief`, `follow_up:<message_id>`, or `run:<wake_seq>`) in place while ignoring idle Loop wakes with no milestone or visible outcome. [SalixStore.TaskFeed](../../systems/apps/salix_store/lib/salix_store/task_feed.ex) serves keyset-paginated Group reads (`GET /v1/comma/groups/:group_id/task-feed` via [Comma.TaskFeed](../../systems/apps/comma_core/lib/comma/task_feed.ex)) that list only the newest round of each Task, excluding archived and deleted Tasks and enriching only the returned page with batched Loop and pull-request metadata.

A Task summary also carries `latest_agent_text`: the text of the Task's latest Agent Message that shows text, from its Worker or from the Router.
Clients show it as the second line of the Task in a list. It is a value on the Conversation, not another entity.
[SalixIM.TaskLatestText](../../systems/apps/salix_im/lib/salix_im/task_latest_text.ex) sets it in the transaction that appends the Message.
The value is the one-line excerpt that [SalixIM.ReplyPreview](../../systems/apps/salix_im/lib/salix_im/reply_preview.ex) makes of a Message: at most 180 graphemes, without Markdown framing, and without the parts no page shows (hidden context, a `[[comma-protocol]]` tail, a private `comma:` fence).
A handoff from one Worker to another Worker sets it too, because the Task's transcript shows that Message.
Each other Message keeps the text before it: a Message of milestones or files alone, hidden context, and a Message from a person or from the system.
The prompt that Salix writes in the Router's name after a Task's mail source changes (`metadata.message_type: task_mail_followup`) also keeps it.
A Task whose latest Agent Message came before Salix kept the value shows the reply of its Task Feed round, when the Conversation holds one. The next append keeps that reply as the value.
A station-hosted Task has no such value.

### Loop Tasks

A Loop Task is an Agent Task for delegated work that repeats or keeps watching something, such as a daily digest or the handling of each new comment on a pull request.
It adds no entity and no status. It is a Task that shows one [Background Loop](#6-files-and-proactive-work) that the Task requested.
The Background Loop is the only record of the work's cadence, limits, runs and state. The Task holds its Messages, its Router and its Worker, and shows the Loop.
Reuse is sufficient: the Task already owns the Messages and the Worker, and the Background Loop already runs unattended programs, wakes a Session, takes events and holds its own lifecycle.
A Loop Task is not a Task Schedule. A `task.create` with both `loop` and `schedule` is refused, and a `task.update` cannot add a Schedule to a Loop Task.
A proactive watch stays a Background Loop that follows one existing matter in Home. It belongs to no Task.

- Identity and scope: the Task's Conversation ID, in the Task's Group. The Background Loop keeps its own ID and records the Task as `task_conversation_id`.
- Owner: the Loop runtime owns the Loop row and every fact on it. The Task's ConversationActor owns the Task status and its Messages. The Task has no `loop` value.
- The request: `cadence` is exactly one of `every_minutes` (5 to 1440), `cron` (five fields) with an IANA `timezone`, or `events`. The optional limits are `max_runs` (1 to 1000), `ends_at` and `until` (a stop condition of at most 500 bytes). Unknown keys are refused. The Loop stores them as `trigger`, `max_runs`, `ends_at` and `stop_condition`.
- The `events` text is the `On updates` trigger rule that clients show. It is a label of 1 to 32 characters (graphemes). It names only the source and the change, such as `New comments on PR #12` or `PR #12 新评论`. The conditions, the people and the work go in the Task content, and the stop condition goes in `until`. The limit applies to new requests.
- A cron cadence without a timezone gets the request's device timezone, else its source timezone. With neither, the create is refused. The Router gives `ends_at` as RFC 3339 with an offset. It must be in the future.

The Router's request writes the Loop `pending` before the new Task and its command exist. A repeated create of an existing Task leaves its Loop alone.
The command carries the request, and the Worker's delivery of it tells the Worker how to run it.
The Worker gives the pending Loop its program with `loop.sdk`, `loop.build` and `loop.create`, with no cadence of its own. The Loop becomes `active`.
A timed program asks `loop.next_run` for each run. An events program waits for its events: a webhook URL, a Composio trigger, or a product event such as `meeting.completed` ("after every meeting").
The Worker posts one result Message for a change or a scheduled delivery. A verified unchanged watch stays quiet.
The Router owns Task status. On a sandbox Loop Task, a final wake concurrent with completion may not produce a report if the sandbox is reclaimed first.

The assigned Worker may use its consumed Task command to build in private Agent VFS and create the requested Loop while it has not ended.
Creation records the person behind that command as the Loop's creator for later Loop effects and wakes.
The consumed command, Task, Worker and Session must match. This setup delegation grants neither a Drive write nor an unrelated provider effect.
Later Loop effects retain the existing creator authority and provider permissions.
A Worker's tools other than IM operations, `internal.task.create` for a child Task included, need no execution grant; the Task's sandbox acts for the Task's person (its Comma owner, else `source_refs.ifc_requester`). IM operations other than the Task's own report path still need execution grants (`SalixIM.TaskExecution`). Composio operations need no grant (owner decision, Heyang Zhou, 2026-11-30).
The runtime's reminder to a Worker that stopped without a result (`task_worker_nudge`) authorizes that report path too, so the Worker can say what blocked it.
Execution grants (`execution_requests`, `SalixIM.TaskExecution`) act for the person who asked. IM operations come only from the personal Comma owner's request and only in the turn of the Task's first command.
`source_refs.ifc_requester` records the person whose Task it is (the key keeps its historical name). A sandbox station acts for its Comma owner, else for that person (`SalixWeb.StationTasks`). A Task that a Worker or station creates belongs to its parent's person.
The owning Router may use a consumed Worker report or owner-issued Loop notice to report in that Task or set it to `completed`, `escalated` or `failed`, including a same-status retry.
The bound Session and any protected external return target (the original Slack thread, or the original Feishu or Lark message and chat, on an unchanged installation) remain checked.

A run is counted when the Task accepts a deduplicated `agent.notify` wake. The owner appends each wake as a private `agent_input` Message in the Task, deduplicated by its source `loop:<id>:<dedup_key>`.
The Loop counts the run on its row (`run_count`, `last_run_at`). The same source counts once.
Lifecycle notices of the Loop (exited, failed, budget) reach the Worker the same way.
A Worker that checks a run wake and has nothing to report ends its turn with `end_turn(outcome: "done", no_reply: true)`. When every input of that activation was a run wake of the Task (not a lifecycle notice), the Round tells the Task owner through the Loop's port (`SalixAgent.Loops.TaskOwner.quiet/4`), and the owner keeps the latest settled wake's `seq` per Worker in the Task's `metadata.task_loop_quiet`. `TaskWorkerWatch` decides from the Messages and that record: it neither reminds the Worker nor tells the Router while every delegation after the Worker's last result, and after the Router was last told this Worker stopped, is such a wake at or below that `seq`. The record is Task metadata, not a Message: no new entity, nothing delivered or shown, and no `updated_at` change. A lost record leaves the stop to the reminder.
A Worker that takes its Task up in a new Session (a switch of the Task's model or place, `SalixIM.TaskRun`) keeps its Loop: the next wake moves the Loop to that Session and wakes the Worker there.
A Loop whose Worker left its Task pauses as `undeliverable`. The Reconciler's minute sweep takes one page of at most 20 such Task Loops (a partial index) and runs again each whose Task has its Worker again, in that Worker's Session. A Loop of an archived Agent stays paused.
A stranded Loop pauses as `undeliverable` at once when its Agent is archived, and only after one node sees the Agent missing for 24 hours when the Agent cannot be read. A rollout or data import can hide an Agent that exists. This pause sends one lifecycle notice.

- The run that reaches `max_runs` is counted and ends the Loop.
- The first wake, `loop.next_run` or load at or after `ends_at` ends the Loop. The Reconciler's minute sweep ends the rest. There is no dedicated deadline timer.
- A Loop that ends on its own keeps `task_settle_pending` until the Task owner takes the end. The Task then becomes `completed`, and the Router gets one notice. The Reconciler retries a page of at most 20 such Loops each minute. A Task that ended or is archived keeps its status.
- A Loop that stops on its own (`exited`, `failed`, `budget`, `quota`, `event_deadline`, `undeliverable`) does not change the Task. Its Worker says why in the Task.

| Task status | Effect on the Task's Loop |
| --- | --- |
| `active`, `escalated` | None. The Loop runs or waits on its own state. |
| `ready_for_review` | Refused while the requested Loop has not ended: one report is one run, not the end of the work. |
| `completed`, `cancelled`, `failed` | The status publication ends the requested Loop with the status as its reason, and deletes a Loop that the Task did not request. |
| `archived` | The status publication ends the requested Loop as `cancelled`. Restoring the Task does not run it again. |

Each status publication of the Task brings its Loop in line with the status. An indexed query by Task finds it. If this fails, the publication keeps its recovery row, and the sweeper tries again.
An ended Loop keeps its row, so the Task still shows it. Deleting a Task deletes its Loops.
While the requested Loop has not ended and is `active`, `TaskWorkerWatch` does not ask the Router to decide the status after a Worker result. A failed read of the Loop counts as active. When a Loop Task's Worker stops without a result (such as a billing or quota block), `TaskWorkerWatch` and `WorkerTaskFailureReport` branch on the Loop's state (a failed Loop read counts as `active`): an `active` Loop instructs the Router to keep the Task active so its Loop stays scheduled rather than marking it `failed`, a `paused` Loop instructs the Router to keep the Task active so it can resume rather than ending it, and a `pending` Loop notes that the Loop was never created and will not run on its own until setup is retried or the Task is failed. When `TaskWorkerWatch` sends `task_status_pending` after a Worker result on a Task whose requested Loop has ended, it states that the Loop ended and points to `internal.task.update` to restore automation.

A later human request can give an ended Loop Task a new Loop with `task.update`, `loop` and a full `command` for one run.
The owning Router and active Worker must remain in the Task. Archived Tasks must first be restored.
A Loop Task whose Worker runs on a non-sandbox station gets no new Loop: the Router creates a new Loop Task. A Loop Task on a sandbox may restart its Loop through `task.update` just like one inside Salix.
The server deletes the ended Loop and writes the new one `pending`, with a new ID and no runs. It then sets the Task active and appends the command.
A repeated request finds the new Loop pending and keeps it. The old program's ID is gone, so nothing it sends reaches the Task.

A Loop Task runs inside Salix or on a sandbox (`runs_on {"kind": "sandbox"}`). Inside Salix, the Worker calls `loop.build` and `loop.create` directly; on a sandbox, the Worker calls the same `loop.*` tools through `SalixAgent.StationToolCalls` (`task.tools` / `task.tool_call`), and an active sandbox receives `task_loop_wake` Messages via `task.put` (waking a parked sandbox while the Task is active, parking an idle active Loop sandbox after 3 minutes once its Worker owes no answer, and keeping a coding sandbox Task active rather than `ready_for_review` while its requested Loop has not ended). When a Loop's `max_runs` or `ends_at` marks the Task `completed` concurrently with a final wake, the sandbox is stopped and reclaimed immediately as `ended` under the existing `completed` rule: that final wake may not be delivered to the sandbox or may be reclaimed mid-run, so there may be no final Worker report (unbounded ongoing Loops without `max_runs`, such as repository monitors, are unaffected). A non-sandbox station's Session, and the Group Cloud VM's, has no Salix tool callback, so its Loop would stay `pending`.
A `task.create` with `loop` allows `runs_on {"kind": "sandbox"}` (explicit or via a sandbox-bound Worker) with a matching runtime model, and refuses a non-sandbox station or the Group Cloud VM (explicit or bound) and a runtime model without a sandbox place. The Group's default place (including `sandbox`) gives way to Salix for a Loop Task so routine Loop Tasks do not consume sandbox slots unless explicitly requested or bound.
The Worker can still run commands on the Cloud VM with `env.exec` where it is not retired. In every Group the Loop's Worker may create child Tasks for a run, in a sandbox or inside Salix (`im_api.internal.task.create` on its allowlist, whether or not sandboxes are set up; [Worker child Tasks](#worker-child-tasks)): the conversation the Loop Task came from is the new Task's parent, the Loop Task its origin, the Group's Router its delegator; the Group's live-sandbox limit and credits bound how many sandbox Tasks. One-shot Tasks keep the existing placement rules ([SalixIM.TaskPlacement](../../systems/apps/salix_im/lib/salix_im/task_placement.ex)).

Comma projects `loop` only for Tasks with a requested Loop: on list pages, `task_summaries`, pinned Tasks, the pin response and the single-Task read.
The Task copies that the status, review, edit, archive and activity responses return carry it too. The preview has none, and no public field is named `schedule`.

- The Loop row decides `state`: `pending`; `active`; `paused` with its pause reason (`budget`, `exited`, `quota` and `undeliverable`; a user or archive pause has no reason); `paused` with reason `failed` for a failed Loop; or `ended` with `reason` from `ended_reason`.
- The fields are `cadence`, `max_runs`, `ends_at`, `until`, `started_at`, `wake_count` (the run count) and `last_wake_at`. `next_run_at` is present only for an active Loop with a timed cadence. `ended_at` is present only when ended.
- Comma reads the Loops of a response's Tasks with one indexed read per 50 Tasks. A failed read fails the response.
- The projection never shows the Loop ID, config, program path, webhook or failure text.

Each Loop has a trigger type: `Scheduled`, `On updates`, or `Other trigger` for a cadence that the client cannot read. An ended Loop keeps its trigger type.
Desktop and iOS show that type on the Task card chip, the Properties heading, the accessible names and the Loop type filters.

Desktop Properties, the desktop hover card and the iOS details card show the same Loop details below the type:

- An active Loop shows only its trigger rule, or `Running` if the client cannot read the rule.
- A pending Loop shows its trigger rule and `Setting up`.
- A paused Loop shows its trigger rule and the paused state with its reason (`Stopped` for a Loop that stopped on an error).
- An ended Loop shows only `Ended`.
- A rule that the client cannot read does not show. A cron rule shows its time zone only when the UTC offset of that zone is not the reader's offset.

A paused Loop does not change its Task's status, so the Task stays in progress while nothing runs.
On desktop, every place that shows such a Task as running shows the Loop's state instead of the spinner and `In progress`: the Task card, the chat's Tasks panel, the Tasks list row, the Task header and the Task's tab.
A Loop that stopped on an error (`failed`, `exited`, `undeliverable`) shows the error glyph in the error colour and `Stopped` with its reason. Any other paused Loop shows the pause glyph in the warning colour and `Paused` with its reason. Properties and the hover card use the same glyphs.

An active, pending, or paused Loop Task whose server status is active folds into the peer `loops` (`Automated` / `定时与监控`) status bucket ordered after `In progress`, `Needs review`, `Done`, and `Cancelled`, keeping one-shot work separate from recurring/watching Loops across the Home switcher, Tasks board/list, and mobile status filters. While waiting between runs on desktop, the Task card, the chat's Tasks panel, the Tasks list row, the Task header and the Task's tab show its static trigger glyph (`CalendarIcon`, `EyeIcon`, `CircleDashedIcon`, or `InfinityIcon`) and standing trigger rule or `Setting up` without shimmer; on a Task card, live Worker progress temporarily restores the spinner and shimmering step while a run executes. Scheduled active Loop Task cards show `Next run {time}` in the card footer. The Notch does not list Loop Tasks.

The clients do not show the last run, run count, end time or stop condition of a Loop, including hover and accessibility text, and keep next run off Properties and hover cards.
The trigger rule filter excludes ended Loops.
Reopening the Task alone does not restore the details of an ended Loop. A new Loop supplies its own details.

The Router's `internal.task.list` carries a compact `loop` from the Task's Loop: `cadence`, `status`, `runs`, the limits, `last_run_at` and `ended`. The `task.create` and restart results carry the same from the request, with `status` `pending`. `internal.update_conversation` status updates on a Loop Task return that compact `loop` as well, and attach `task_loop_notice` when setting `status=active` on an ended Loop or ending a Loop Task; `internal.send_message`'s `task_status_notice` on an ended Loop Task points to `internal.task.update` with `loop` and `command` to resume automation. Only an `active` Loop runs: `pending` means the Worker has not created it yet.
The Router recognizes Loop requests as [Task delegation](PRODUCT_MODEL.md#task-delegation) describes.

Implementation:
[TaskLoop](../../systems/apps/salix_im/lib/salix_im/task_loop.ex),
[ConversationActor](../../systems/apps/salix_im/lib/salix_im/conversation_actor.ex),
[Task Loop port](../../systems/apps/salix_im/lib/salix_im/ports/task_loops.ex),
[Background Loops](../../systems/apps/salix_agent/lib/salix_agent/loops.ex),
[Task owner port](../../systems/apps/salix_agent/lib/salix_agent/loops/task_owner.ex),
[Task owner binding](../../systems/apps/salix_web/lib/salix/bindings/task_loop_owner.ex),
[Comma projection](../../systems/apps/comma_core/lib/comma/conversations.ex),
[placement](../../systems/apps/salix_web/lib/salix/bindings/agent_conversations.ex),
[Router policy](../../systems/apps/salix_agent/lib/salix_agent/tool_policy.ex),
[tests](../../systems/apps/salix_im/test/task_loop_test.exs),
[end-to-end tests](../../systems/apps/salix_cluster/test/loop_tasks_test.exs).

### Task Share

A Workspace owner can publish one `agent_task` Conversation at a public URL, `/s/<token>` on the Comma Web origin.
The link shows the visible Messages and lets a reader download the files that Agents sent in the Task.

Reuse is insufficient. An Auth Session is a login for a known User with a short expiry. A share reader has no User, and the link lasts until revocation.
A Participant is a delivery target, not a read audience. Archive is Task lifecycle state. A Salix Site serves Agent VFS files without Conversation authorization.
Conversation metadata cannot hold the link: the public lookup needs a unique token index, and the link must not pass through ConversationActor.

- Identity: a row ID and a unique 32-byte random token. The token is the only public authority.
- Scope: one `agent_task` Conversation in the Workspace's current Group. At most one active share exists per Task.
- Owner: [Comma.TaskShares](../../systems/apps/comma_core/lib/comma/task_shares.ex), table `comma_task_shares` in Comma PostgreSQL.
- Lifecycle: active, then revoked. Update moves the cutoff and keeps the token. Reset revokes the token and issues a new one with the same cutoff. Workspace or creator deletion removes the row. Task archive does not revoke it.
- Relationships: it references the Workspace, Group, Conversation, and creating User. It holds no Message or blob copy.

The share stores `through_seq`, the Conversation's Message tail when the owner creates or updates it.
Readers see only Messages at or before that sequence. Later follow-ups stay private until the owner updates the link.

The canonical Salix log stays the only history. The `snapshot` column is a disposable projection that Update rebuilds.
It holds the public Message count and an artifact manifest of at most 500 entries. Its scan reads at most 5,000 Messages in pages of 1,000.
Downloads do not trust the manifest. They reread one canonical Message by sequence.

Every public read resolves the token, then checks that the creator still owns the ready Workspace of that Group.
It also checks that the Conversation still resolves as an `agent_task`. Any failed check returns the same `404`.

A Task a station hosts (`station:<station_id>:<thread>`) has no Salix log. Its chat is its station's, read over the station's Connector as the Router reads it (`task.read`), and the Group's Task index must hold it.
Its link opens while the station is connected; otherwise a read fails with `503`. The station gives its Messages' words alone, so such a share has no artifacts.
Its `snapshot` also keeps the Task's title, which the owner's list shows while the station is offline.

The public projection is an allowlist. It keeps `seq`, role, creation time, and content blocks.
It drops system rows, internal deliveries, app events, and Comma context Messages.
It removes private `comma:` fences, text after the protocol marker, and a user's workspace upload list.
These markers apply to the whole Message, in block order. A fence or marker in one block also hides the text of later blocks. Attachment blocks keep their original index.
It returns no user, Agent, Participant, Group, Workspace, Conversation, or Message ID, and no VFS path or blob ref.

Artifacts are downloadable `file` and `image` blocks of Agent Messages. A widget shows only its summary. A `conversation_ref` block, a `[title](comma:task/<id>)` mention, and a bare `comma:task/<id>` all become an unlabeled Task reference.

[Public endpoints](../../systems/apps/comma_web/lib/comma_web/task_share_endpoints.ex) under `/v1/comma/public/shares/` read no Cookie or bearer credential.
A Redis token bucket limits each peer and each link. If the limiter cannot decide, the request fails with `503`.
Responses send `no-store`, `no-referrer`, and `noindex`. Downloads also send `attachment`, `nosniff`, and `sandbox`.

The owner API under `/v1/comma/groups/:group_id/conversations/:conversation_id/share` needs a full Workspace owner session.
The share is a human disclosure by an authorized reader.

`GET /v1/comma/groups/:group_id/task-shares` lists the active shares of the Group, most recently shared first.
It needs the same owner session. The query reads the share rows of one Workspace through its index.
A page holds at most 50 shares and resolves their Task summaries through `task_summaries`, one Task read per share. A share whose Task no longer resolves leaves the page.
Settings > Shared tasks reads this list and stops a link through the owner API.

Implementation: [Task Share page](../../clients/packages/app/src/components/share/PublicTaskShareApp.tsx),
[Share dialog](../../clients/packages/app/src/components/tasks/TaskShareButton.tsx),
[Shared tasks settings](../../clients/packages/app/src/components/tasks/useSharedTasksCategory.tsx),
[client core requests](../../clients/packages/core/src/task-shares.ts).

### Document Share

A Workspace owner can publish one Markdown document of an `agent_task` Conversation at a public URL.
The URL has the same form as a Task Share URL, `/s/<token>` on the Comma Web origin.
The link shows that file as a page and lets a reader download it. It shows no Message and no other file of the Task.

Reuse is insufficient. A Task Share publishes the whole Task up to a cutoff, and a Task has at most one.
An owner who shares one document must not publish the conversation around it.
A Task also holds many documents, and each link must stop without the others.
A Document Share discloses no more than a Task Share of the same Task can.

- Identity: a row ID and a unique 32-byte random token. The token is the only public authority.
- Scope: one document of one `agent_task` Conversation in the Workspace's current Group. A document is its Conversation and its file name. At most one active share exists per document.
- Owner: [Comma.DocumentShares](../../systems/apps/comma_core/lib/comma/document_shares.ex), table `comma_document_shares` in Comma PostgreSQL.
- Lifecycle: active, then revoked. Publish moves the share to another version and keeps the token. Reset revokes the token and issues a new one for the same version. Workspace or creator deletion removes the row.
- Relationships: it references the Workspace, Group, Conversation, creating User, and one Message by ID with a block index. It holds no Message or blob copy.

The share stores the `message_id` and `block_index` of one version: the `file` block of an Agent Message.
A later Message that sends a file of the same name is a later version. It stays private until the owner publishes it.
A file that the owner sent is a Group upload, not a Message attachment. It has no Document Share.
A Task that a station hosts has no artifacts. It has no Document Share.

Every public read resolves the token, then checks that the creator still owns the ready Workspace of that Group.
It checks that the Conversation still resolves as an `agent_task`.
It rereads the canonical Message and applies the Task Share public projection.
The block at the stored index must be a public `file` artifact with the stored file name.
Any failed check returns the same `404`.

The public summary returns `kind: "document"`, the file name, the size, and the share time.
It returns no user, Agent, Group, Workspace, Conversation, or Message ID, and no VFS path or blob ref.

The public endpoints are under `/v1/comma/public/shares/`, with the Task Share endpoints.
`GET /v1/comma/public/shares/:token` answers for a Task token or a document token. `GET /v1/comma/public/shares/:token/document` streams the file.
The Task Share rate limit, response headers, and CORS rule apply. The Message and attachment routes return `404` for a document token.

The owner API under `/v1/comma/groups/:group_id/conversations/:conversation_id/document-share` needs a full Workspace owner session.
`GET`, `DELETE` and `POST …/reset` name the document with the `file_name` query parameter. `PUT` names a version with `message_id` and `index`.
`GET /v1/comma/groups/:group_id/document-shares` lists the active shares of the Group, most recently shared first.
A page holds at most 50 shares and resolves their Task summaries, one Task read per distinct Task.

Implementation: [share page](../../clients/packages/app/src/components/share/PublicTaskShareApp.tsx),
[Share dialog](../../clients/packages/app/src/components/chat-sidebar/DocumentShareButton.tsx),
[Shared tasks settings](../../clients/packages/app/src/components/tasks/useSharedTasksCategory.tsx),
[client core requests](../../clients/packages/core/src/document-shares.ts).

### Task Request

A person can ask another person's Workspace for a Task. The request runs nothing until the Workspace owner accepts it; then it becomes an ordinary Task of that Workspace.

Reuse is insufficient. A Membership gives authority in the Workspace: its chats, Tasks and settings. A sender gets none of it. A Task cannot wait for a decision before it exists, and a Task Share is a read link with no sender. A Router chat Message (the Linear path) lets an Agent decide; here only the owner decides.

- Identity: a grant has a `trg_` row ID and, while it is an invite, a unique 32-byte random token. A request has a `trq_` row ID and is unique per sender and `client_request_id`.
- Scope: a grant names one `standard` Workspace and, once accepted, one User. A request names its grant, the Workspace and the sender. A request a person sends to their own Workspace names no grant (see below).
- Owner: [Comma.TaskRequests](../../systems/apps/comma_core/lib/comma/task_requests.ex), tables `comma_task_request_grants` and `comma_task_requests` in Comma PostgreSQL.
- Grant lifecycle: `invited` (seven days), `active` once a signed-in person other than the owner accepts the invite, then `revoked`. Accepting clears the token, so an invite works once. A second grant accepted for the same person and Workspace revokes the first. Revoking declines the grant's pending requests.
- Team Workspace colleagues (owner decision, 2026-12-03: colleagues of one organization reach each other by default, and an owner can block one): in a Team Workspace every other active member's active Team Workspace of the organization is a target without a grant, `colleague:<workspace_id>` (at most 200, by the organization index, as `list_colleagues/3`). The first request to one makes its org-scoped `review` grant on the server (`Comma.TaskRequests.ensure_org_colleague_grant/2`); the request is still reviewed by the owner and keeps the grant's daily and pending limits. Nothing is made for every member when one joins. The People page's earlier Connect step is gone. The owner of a Team Workspace blocks a colleague from People (`POST /v1/comma/workspaces/:id/task-request-blocks`, `DELETE …/task-request-blocks/:user_id` unblocks, `GET` lists): the block is a grant row in status `blocked`, one per organization, Workspace and colleague. Blocking revokes the colleague's grant to the Workspace and declines their waiting requests; until the owner unblocks, the colleague is not a target of the Workspace, and making the grant again (a first request or the old `team-colleagues/connect`) is refused with 403 `task_request_blocked`. Block and grant take the Workspace row first, so neither passes the other. Each block and unblock is written to the organization's audit log (`team_workspace.colleague_blocked`, `team_workspace.colleague_unblocked`, `CftBridge.record_colleague_block/1`) after it commits; a failed audit write is logged and does not undo it.
- Request lifecycle: `pending`, then `accepted`, `declined` or `withdrawn`. These four race for one decision: each leaves `pending` only if the request is still there. `accepted` is the decision, taken before the Task or Router Message is made; accepting again finishes what it started (both are idempotent by `client_request_id`), and a start that fails returns the request to `pending`, or declines it when its grant was revoked meanwhile. A pending request older than seven days reads as `expired` and can no longer be accepted; nothing rewrites it.
- Relationships: an accepted request names its Task (`group_id`, `task_id`). The Task's `source_refs.task_request` and `metadata.task_request` name the request and the sender (User id and name); the Task summary shows it as `origin: task_request`, `requested_by` (their name) and `requested_by_id` (their User id). Account deletion removes the grants the User created or held and the requests they sent.

Authority: a grant needs its Workspace owner's act: creating an invite, or accepting one that grants back. The owner creates an invite and gives its link (`/#/settings?category=task-requests&invite=<token>` on the Comma Web origin, which opens Settings › Task requests with the token filled in) to the person. Without an active grant a send answers `404` and the owner sees nothing.
Before accepting, the person reads whose invite it is and what accepting gives the inviter (`GET /v1/comma/task-request-invites/<token>?workspace_id=`, answering `back`: the Workspace and mode, or null). One invite connects both ways: the person accepts it naming a Workspace (`workspace_id`), and when they own it, accepting also grants the inviter that Workspace in `review` mode with the default limits, so either can then send the other requests. A grant the inviter already holds there keeps its settings; a Workspace the person cannot grant from, or one at its grant limit, grants nothing back (the answer's `reciprocal`). Each side is an ordinary grant that its own Workspace's owner changes or revokes alone.
The owner can also give an invite to someone nearby (Settings › Task requests › Add someone nearby): Main scans AirDrop for Comma receivers (OpenDropKit `receive --model Comma`) and sends the picked one a new invite link as an AirDrop link. On the other Mac, an offer of exactly that one link is held, not saved to a chat: the connect card reads and accepts the invite in the core, then answers the offer, so the sender's send succeeds only once the invite is accepted. On any desktop the same happens on the local network: Main advertises `_comma-nearby._tcp` under the AirDrop name while the person is shown nearby, browses for it, and posts the link to the receiver's HTTP endpoint, whose response is the answer. The sender tries each address the receiver advertises, those on its own subnet first, and sends the link to the first that takes a connection, never to a second. When none does, it sends the link over AirDrop if the advertisement names an AirDrop receiver in reach; otherwise the list says the person's computer could not be reached, which is not a decline. The receiving computer opens or brings forward its main window, which shows the connect card as soon as the offer is held and says so when the invite cannot be read; a receiver both ways find is listed once, by AirDrop, matched by the AirDrop receiver id its advertisement carries (OpenDropKit's `listening` `service`), never by name. Either way carries the link and nothing else; the token, read by the server, says whose invite it is, not the advertised name ([NearbyService](../../clients/apps/electron/src/main/modules/airdrop/nearby.ts), [LanNearby](../../clients/apps/electron/src/main/modules/airdrop/lan-nearby.ts), `nearby.*` native leaves). This adds no entity.
Each grant has a mode, a daily limit (1-200 sends in a sliding 24 hours) and a pending limit (1-50). Only the owner's full session reads, changes or decides; an Agent cannot accept a request.

Accepting creates the Task through `SalixIM.TaskPlacement.create_task_conversation/4`, delegated by the Group's Router, owned by the Workspace owner, with the owner as the first Message's author. The owner can edit the title and words and choose a place and model, checked as any Task's are. The Task's `client_request_id` is `comma-task-request:<id>`, so accepting twice answers the same Task. The owner pays for it as for any of their Tasks.
The server endpoint also retains `to: router` compatibility (sending the request to the owner's Router chat as their own Message with the same `client_request_id`, recorded in `accepted_as`: `task` or `router`), though clients only offer accepting directly into a Task or declining.
A grant in `auto_accept` mode accepts each request when it arrives, at the Workspace's default place and model. If that place is a station (the owner's own machine), the request stays pending for the owner instead.

Clients call it a Request. Someone who takes the owner's own invite link is an Inbox notification of the owner's, among the Tasks by when they joined, and raises a toast in an open window: the grant says it was taken from an invite (`from_invite`), which a grant made back does not; opening it shows that person in People, and the owner can hide it. Waiting requests are Inbox notifications among the Tasks, by when they came, with the attention dot until answered. A Request filter of their own narrows the Inbox by person: each person who asked something of the person (their waiting requests and the Tasks made of them), each person the person sent requests to, or neither; the Tasks page's narrows by the person each Task's request came from, or to Tasks from no request. People are told apart by their User id. A row or card names the person by avatar and name. A request has no platform or Loop, so those filters leave it out. Clients read them when the Inbox opens, when the window regains focus, and when the owner's task list stream, opened with `?with=task_requests`, says `task_requests_invalidated`: a request to the Workspace came or was withdrawn (a Phoenix PubSub broadcast per Workspace). In a Team Workspace, People lists the org's colleagues among the Workspace's targets (members whose Team Workspace is active, see Team Workspace colleagues above). A task list stream opened with `?with=team_colleagues` says `team_colleagues_invalidated` when a member's Team Workspace becomes active or is suspended (a Phoenix PubSub broadcast per org, [Comma.TeamWorkspaces](../../systems/apps/comma_core/lib/comma/team_workspaces.ex) `colleagues_changed/1`), and each shown People page reads its people again. While the person's own Workspace is still being set up, its reads answer 202 `workspace_provisioning`: People keeps loading and reads again after `retry_after_seconds` (clamped to 1–10 s), the Task Request routes included ([CommaWeb.TaskRequestEndpoints](../../systems/apps/comma_web/lib/comma_web/task_request_endpoints.ex)). Any other failed read shows an error with Retry, and the page reads again by itself after 5 s, doubling to at most 60 s while reads keep failing. A page runs one read at a time: asked again meanwhile (each task stream reconnect resyncs), it reads once more after the running read, so a newer ask never discards a running read's answer; only a switch to another workspace drops the running read. A request that comes while a window is open raises a toast there with the sender's avatar and name, the request's words and View, which opens it in the Inbox. Opening one shows it in the detail pane as the Task it would become: the Task's header, a placeholder conversation behind a blur, and the New task window as a card where the Task's message box would be. There the owner edits the words, chooses where and on what the Task runs (Comma's cloud on a catalog model or the Workspace's Task model, a coding sandbox with a repository, or a station), and creates the Task or declines the request. Making the Task opens its conversation in the same pane. The window's choice goes to the server as `runs_on`, `model`, `repo` and `account_id`, checked as any Task's are.

A Workspace owner can also name the recipient in their Router chat's @ menu (see Assistant Chat / Router Conversation). A sender writes a request in the New task window: where they hold an active grant, its title switches to New request, which names the recipient instead of a place and model and takes no files. Settings › Task requests opens the same window for one recipient.

The sender follows each request as the Task they asked for: a receipt kept with the request (`task_status`, `task_reply`, `task_updated_at`), not a Conversation of their own. Salix's Task status observer ([CommaWeb.TaskStatusObserver](../../systems/apps/comma_web/lib/comma_web/task_status_observer.ex)) queues one check per published status of a Task made from a request ([CommaWeb.TaskRequestReceipts](../../systems/apps/comma_web/lib/comma_web/task_request_receipts.ex)); the check keeps the Task's status. Once the Task waits for review, needs input or ended (and has not reported yet), the check wakes the owner's Router with the Task's latest reply as another Agent's words (event `task_request_report`, source id `task-request-report:<id>:<status>`). The Router decides what the sender gets and sends it with `task_request.report`. Only that report goes back, once: `task_reply` and `reported_at` hold it, and the same transaction queues telling it. A different report later is refused. A request sent to the Router names itself in its Message. The Router's Task names it (`task_request_id` of `internal.task.create`, checked at creation, kept in the Task's source refs, and bound onto the request's `group_id`/`task_id` when unset) so its status changes reach the sender and wake the owner's Router the same way; another Task is refused. A report needs a finished Task; the Router's own replies stay in its chat. Reading sent requests queues one idempotent status backfill for any accepted request whose Task has not recorded a `task_status` yet, preserving the Task's historical `task_updated_at` without waking the owner's Router or raising a live result toast. The owner's decision (including declining by revoking the grant, and an acceptance undone when its Task could not be made) and each kept change reach the sender's task list stream (`task_requests_invalidated`). The sender's Inbox shows each request they sent and did not withdraw or hide among the Tasks, with what came of it, and a result raises a toast. A request row's menu withdraws a sent request while it waits and declines a waiting one. For a decided sent request, the sender can hide it from their Inbox on this device (an Inbox deleted mark until its decision or Task status changes) or delete it from their own lists on the server (`DELETE /v1/comma/sent-task-requests/:id`, setting `sender_hidden_at`): it disappears across People, Inbox, Settings and every device, while the recipient's Task and limit accounting stay untouched. A request names the sender's Group it was written in (`sender_group_id`: the Router chat it was named in, or the Workspace of the New task window); that Router is told a new result without a round of its own: that there is one and the Task's status, never the reply's words, which are another person's Agent's and could pass in the Router's input for the person's own. The kept reply stays with the request after the Task is deleted. The sender reads nothing else of the Task.

A Router can send a request for the person it serves (`task_request.targets`, `task_request.send`, [SalixAgent.Tools.TaskRequests](../../systems/apps/salix_agent/lib/salix_agent/tools/task_requests.ex)): the requester is the sender of the message the turn answers, from its server-sealed principal, never from the model. A Comma user is the requester only in their own Workspace's Group. A chat app's user (a Slack user of one connect, as in a Comma for Teams swarm) is the Comma account linked to them.
Such a chat user's targets also hold their own `standard` Workspaces, by `workspace_id`: the Router is how they reach their own Comma from the chat. Owning the Workspace is the authority, so the request names no grant. It waits in their Inbox like a `review` request, unless the owner set their own requests to accept automatically (the Workspace's `own_request_mode`, `review` by default, Settings › Task requests under the linked chat accounts; then it is accepted as an `auto_accept` grant's request is, a station place still waiting). It counts against the default limits per Workspace and is not among their sent requests.
A request a chat user sends, to their own Workspace or through a grant, names the chat message it was asked in (`source`, a value on the request: the Router's Group, the provider, the message id and the provider's reply coordinates such as Slack's channel and thread, never who sent it). When the owner's Router reports a result, a queued job wakes that Router with a product-authored input (`provider_system`, event `task_request_result`, source id `task-request-result:<id>`, so a retry is the same input) at those coordinates: the request, the Task's status, the report quoted as another Agent's words, and, for a request to their own Workspace, the Task's link. The Router replies there as it answers any message. The chat user is the sender, who reads that reply in their Inbox anyway; the person who asked in the chat chose to ask there.
In a Comma for Teams organization's Group a member also reaches their own personal Comma, with or without a Team binding, while the organization allows it (`allow_cft_to_personal`) and the member has a personal link (below), a role in the Agent Swarm and a conversation whose audience is `:internal_only` ([Comma.CftPersonalHandoff](../../systems/apps/comma_core/lib/comma/cft_personal_handoff.ex)). Such a target has `kind: "personal_link"`, an opaque `target_ref` and the neutral name `Personal Comma` (nothing of the personal account reaches the organization's chat); a Team Comma target in that Group has `kind: "team_workspace"`. Both say who pays; the Router asks the person when they have both and never chooses. A send names its target one way only: a `target_ref` (with a matching `kind`) or a `workspace_id`/`grant_id`; anything mixed sends nothing. Comma asks BridgeForTeams for the member by `resolve_personal_sender` (the chat identity rules above, no Team binding needed, with `identity_source`: `organization`, or `chat_link` when only the person's privately confirmed link names them); a BridgeForTeams from before answers `bft_subsystem_unavailable` and only the personal target is missing. The request is an own request of the personal account in its `standard` Workspace (`org_id` `NULL`), and its `source` keeps `cft_origin: true`, `cft_kind`, the organization and Agent Swarm, the asking member, the recipient snapshot (`cft_recipient_membership_id`, `cft_recipient_personal_link_version`) and, for `chat_link`, the link (`cft_provider_link_id`). It always waits for the owner's review: `own_request_mode` does not apply. Sending, accepting and publishing each run the live checks and refuse on any failure: the switch, the snapshot with the account (`verify_personal_recipient`), the Comma account `active`, the member's Agent Swarm role, the conversation `:internal_only` (`:unknown` is `audience_unknown`), the kept chat link still active and confirmed, and a thread to answer in (Slack `channel_id` with `thread_ts` or `message_ts`, Feishu/Lark `chat_id` with `root_message_id` or `message_id`; never a channel's top level). What the owner's Router reports is a draft, never `task_reply`: `cft_reply_draft` with `cft_reply_status` `pending_review`, written once (`cft_reply_status IS NULL`, with `reported_at`, so neither the Router nor a release from before reports it again), and nothing is told to anyone. The owner's Inbox view of the request (`cft`) shows the organization, the Agent Swarm, the destination (provider, chat and thread ids) and the draft; sent views and pushes never carry it. The owner publishes it, as is or edited, up to 4,000 characters (`POST /v1/comma/workspaces/:ws/task-requests/:id/cft-reply/publish`, full session): the checks run, the words are frozen in `cft_reply_published_content` by the update itself (only while unfrozen or the same words; other words are `cft_reply_frozen`), the reply becomes `publishing` and one job ([CommaWeb.CftPersonalReplies](../../systems/apps/comma_web/lib/comma_web/cft_personal_replies.ex)) runs the checks again. While `publishing` nothing has gone out: a decision makes it `suppressed`; an unread audience or an unavailable BridgeForTeams or connect is retried, and after the last attempt the reply returns to `pending_review` (publishing a reply left `publishing` queues it again). The write is at most once: the reply becomes `publish_uncertain` before it starts and `published` (with `cft_reply_published_at`) only when the provider confirms it; it posts the frozen words alone as the connect's bot in the asking message's thread (Slack, Feishu, Lark, tagged `cft-personal-reply:<id>`). A write that fails, raises, times out or dies leaves `publish_uncertain`: it may be in the chat, so nothing sends it again by itself (Feishu and Lark forget a uuid after an hour), a later refusal changes nothing, it cannot be suppressed, and Comma never sends it again: the owner, having looked, closes it as posted (`confirm_posted: true`: `published_confirmed`, with `cft_reply_published_at`, nothing sent and nothing told to the organization), once no delivery job of it may still be writing (else `cft_reply_in_flight`; a job left `executing` past five minutes lost its node), and posts words that never arrived themselves; `confirm_posted` on any other reply is `cft_reply_not_uncertain`, and a plain publish of an uncertain one `cft_reply_uncertain`; other words are `cft_reply_frozen` in every state after the first publish. Once `published` the Agent Swarm's Router gets it as context without a round (`no_wake`, from "the member who asked"; a lost append is made again). Or, while it is `pending_review`, the owner suppresses it (`.../cft-reply/suppress`): `suppressed`, nothing goes to the organization. Rollout: new requests need the release switch `comma.cft_to_personal_handoff_enabled` (`:comma_core, :cft_to_personal_handoff_enabled`, read on every node whatever its subsystems; off in prod unless the JSON turns it on), turned on only once every Comma node runs this release, since a release from before would write such a request's first report to `task_reply`; roll back past it only with the switch off and `CftPersonalHandoff.rollback_check/0` answering `:ok` (no request to a personal Comma `pending`, or `accepted` with its reply not yet drafted, in review or `publishing`, and no delivery job of one queued or running; a reply left `publish_uncertain` holds no rollback, since its `reported_at` keeps a release from before off `task_reply` and nothing sends it again).
In that Group a member also reaches a colleague's personal Comma, through the grant the colleague gave the member's personal Comma account, under the same sender conditions and a switch of its own (`kind: "personal_link_grant"`, [Comma.CftPersonalHandoff](../../systems/apps/comma_core/lib/comma/cft_personal_handoff.ex)). Such a target is an active personal-domain grant (`org_id` `NULL`, a `standard` Workspace) whose grantee is the member's personal link and whose Workspace owner is the personal link of another active member of the same organization. Comma reads the organization's members with a personal link from BridgeForTeams (`CftBridge.list_org_personal_link_members/2`, pages of 200 by membership id, at most 10 pages: a colleague past them is not found) and looks only for grants from their accounts, so no account of Comma's own, such as a private friend's, is ever named to BridgeForTeams, and no number of other grants hides a colleague's. A grant from anyone else (a private friend, a member of another organization, a colleague without a personal link here) is never listed in the organization's chat and never sent to. The chat sees the colleague's name in the organization (else `A colleague`), the neutral `Personal Comma`, `pays: "personal"`, the review hint and an opaque `target_ref` `personal_link_grant:<grant_id>`; never the personal account's email or Workspace name. A plain `grant_id` from that Group names only a grant of the organization's domain, so a personal grant is refused there. The request is the grant's (`grant_id`, sent by the member's personal Comma account, `org_id` `NULL`), and its `source` is the snapshot above with `cft_kind` `personal_link_grant`, the asking member (`cft_sender_bft_user_id`, `cft_sender_membership_id`, `cft_sender_personal_link_version`), the colleague (`cft_recipient_bft_user_id`, `cft_recipient_membership_id`, `cft_recipient_personal_link_version`) and the grant (`cft_grant_id`). The grant's `auto_accept` does not apply: the colleague reviews each one. Sending, accepting, publishing and the delivery job run the live checks above for the colleague as the recipient (the Agent Swarm role is the asking member's), and also: the asking member is still the same membership with the same personal link (version) to the sending Comma account, which is `active` (else `sender_inactive`: an unlink and relink of the same account ends the requests from before), and the grant is still `active`, the sending account's and the colleague's Workspace's (else `grant_revoked`). Revoking the grant declines its pending requests; a draft of an accepted one that the colleague then publishes becomes `suppressed`, and a queued delivery is suppressed too. The delivery's move to `publish_uncertain` holds the grant row (`FOR UPDATE`, the lock revoking takes first) and moves only while the grant is active; a grant revoked meanwhile suppresses the reply and nothing is written. A published reply (any request to a personal Comma) reaches the Agent Swarm's Router only after the live checks run again, right after the provider confirms the write and on every later append: a refusal (such as a grant revoked while the write was out) keeps it `published` and tells the Router nothing, and an unread check is retried without writing to the chat again. The draft, publishing, at-most-once delivery and `confirm_posted` are the same; the request is among the member's sent ones in their personal Comma, with its status and never the draft (`task_reply` is never written). The Agent Swarm's Router gets a published reply as context from "the colleague a member asked". Rollout: new requests also need `comma.cft_to_personal_colleague_handoff_enabled` (`:comma_core, :cft_to_personal_colleague_handoff_enabled`, read on every node; off in prod unless the JSON turns it on), turned on only once every Comma node runs this release: a release with only the member's own personal Comma takes such a request for a plain grant's (accepted automatically, its report written to `task_reply`). Roll back to such a release only with that switch off and `CftPersonalHandoff.colleague_rollback_check/0` answering `:ok` (no such request `pending`, or `accepted` with its reply not yet drafted, in review or `publishing`, and no delivery of one queued or running); `rollback_check/0` counts both kinds. A BridgeForTeams from before has no `list_org_personal_link_members/2`, so no colleague is listed and every send is refused.

A **Provider User Link** (`comma_provider_user_links`, [Comma.ProviderUserLinks](../../systems/apps/comma_core/lib/comma/provider_user_links.ex)) names that account. Reuse is insufficient: a Login Identity signs a person in, and a channel link (Telegram, WeChat) binds one Workspace's own connection; this binds a chat user of any connect to a Comma User. Identity: a `pul_` row ID, unique while active per (connect, chat user). It keeps which chat account it is as the chat app says it (`subject_name`, `subject_email`, `subject_workspace`: a Slack, Lark or Feishu user's name, email and their Slack workspace's or tenant's name, else the Comma for Teams organization of the connect) and through which bot (`subject_bot`), which tell apart a person's links to several swarms on one chat app ([SalixIM.ProviderAccounts](../../systems/apps/salix_im/lib/salix_im/provider_accounts.ex)), read when the Router starts the link, or the next time it resolves one made before; Settings shows them with the link. Lifecycle: `pending_private` with a one-hour 32-byte token, made when a Router needs the account, with the Group it was asked in (`subject_group_id`) and the kind of id the server sealed (`subject_type`); it opens only once the token reached the chat user privately (`delivery_mode`, `delivered_at`, [CommaWeb.ProviderLinkDelivery](../../systems/apps/comma_web/lib/comma_web/provider_link_delivery.ex)): `ephemeral` (Slack, asked in a channel; in its thread only when the request was a reply there), `direct_message` (Slack, Feishu, Lark; a valid link asked for again is sent again, the same token, to Slack as a direct message) or `verified_direct_chat` (Telegram, WeChat, iMessage, LINE, only when the chat asked in is itself the person's sealed private chat with the bot). In any other chat nothing is made and the Router gets plain guidance. The token never reaches the model, the Router's history, a group chat or a log. A `pending` link (from before) opens nothing, and a release from before reads only `pending`, so mixed releases neither give out nor accept a private link. `active` once a person opens the link signed in and confirms (`/#/settings?category=task-requests&link=<token>`), which records `confirmed_privately_at`, ends any earlier link of that chat user and tells the chat user privately which account they now are; the confirmation commits only while the link is still that unexpired, sent token. In a Comma for Teams organization's Group the account must first agree with the member the organization knows the chat user as (Feishu/Lark SSO identity by its sealed kind, or the email of a full member of a Slack connect whose people are the organization's): their active Team binding's account or their personal link's account (`org_memberships.personal_comma_user_id`, below), or, with neither, one no other member holds by a binding or a personal link; else `identity_conflict`, audited with any account it would replace. An identity that cannot be read (a gone or disabled connect, Slack refusing or failing or missing a scope or a full member's email, a Feishu/Lark id whose kind cannot be told) is refused (`identity_unavailable`), never taken for "not a member"; a member whose BridgeForTeams user is no longer `active` is refused too (`member_inactive`), so their chat link never stands in for them; only Slack saying the person is no full member, or an external connect, settles that. Comma asks it by its own name (`resolve_verified_member_binding`), so a BridgeForTeams from before fails closed. Comma for Teams resolves a sender by that organization identity and takes a link only where it agrees; an active link without `confirmed_privately_at` (from before) serves the person's own Comma but never Comma for Teams identity until confirmed again ([BridgeForTeams.ChatIdentity](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/chat_identity.ex), [CommaWeb.PrivateProviderLinks](../../systems/apps/comma_web/lib/comma_web/private_provider_links.ex)). Removed by its User in Settings or by account deletion. Until linked, the tool call answers `link_required` without the link and stays open as an `account_link` capability request recorded on the link (`waiting_requests`: every conversation that asked). Linking completes them all ([SalixAgent.CapabilityRequests](../../systems/apps/salix_agent/lib/salix_agent/capability_requests.ex) `complete_account_link/3`), and a wait recorded after the link completed ends at once, so each Router goes on with the request without the person asking again; an unlinked request expires with the link.

Implementation: [endpoints](../../systems/apps/comma_web/lib/comma_web/task_request_endpoints.ex),
[Task create](../../systems/apps/comma_web/lib/comma_web/salix_client.ex) (`create_requested_task/3`),
[client core requests](../../clients/packages/core/src/task-requests.ts),
[Task requests settings](../../clients/packages/app/src/components/tasks/useTaskRequestsCategory.tsx),
[Inbox requests](../../clients/packages/app/src/components/inbox/TaskRequestInbox.tsx).

### Swarm Task Request

A Swarm Task Request is a person's request from a standard or Team Workspace to a CFT Swarm.
A regular Task Request needs a recipient Workspace. A Swarm has a Group in its organization's tenant.
[Comma.SwarmTaskRequests](../../systems/apps/comma_core/lib/comma/swarm_task_requests.ex) owns the sender's `srq_` record and reads it through the Workspace's `swarm-requests` API.
CFT checks the personal link or the Team binding and the member's current access to the Swarm.
While the Swarm's [inbound whitelist](#inbound-whitelist) is on, only an Organization owner or a holder of an explicit grant on the Swarm may send; anyone else gets `inbound_whitelist_denied` (HTTP 403 with `code: "inbound_whitelist_denied"`).
The person submits the title and text from a full session or a direct turn with their Workspace's Router.
Each organization member can send 20 requests in 24 hours and have 10 pending, queued or running at a time.
The member's Personal and Team Comma accounts share that quota within the organization.

The dispatch job creates one Task in the Swarm's Group and binds it to the request.
The Task's status updates the request. The organization pays for Cloud execution, with the member ID recorded on the usage ledger.
A CMFT workers-only binding keeps the Router in Cloud.
In CMFT full mode CFT creates no Cloud Task: [CommaWeb.CmftSwarmRequests](../../systems/apps/comma_web/lib/comma_web/cmft_swarm_requests.ex) sends the request to the Swarm's machine (an L4ES station over `/v1/station`, or the bound Monoid workspace over `/v1/connect`) in its own thread `cft_req:<srq_id>`, with `outbound_mode: "mcp_only"`.
Before the first frame leaves, it binds the request to that thread (`task_conversation_id`) and claims the thread's `CmftChannelThread` mapping (Project, request id, machine) once: a concurrent sender gets the first claim back. A resend goes to that machine only; retries and reconciliation never look the request up or create it in Cloud. A request with a Cloud reservation is never handed to CMFT.
Once bound, turning the switch off or running out of hosted quota stops resends only: the request waits as `dispatch_uncertain`, where its report or the timeout ends it. A dispatch job left `executing` by a dead node for over five minutes no longer holds reconciliation back.
The machine's ACK makes the request `queued`; a `working` draft on that thread from the mapped machine makes it `running`, also before the ACK. A late ACK never moves a running or ended request back.
CFT admits the dispatch only with a bound workspace (its own credentials) or an L4ES station with an enabled hosted subscription Profile that is not rate limited; otherwise the request fails with `cmft_profile_unavailable`. It never falls back to Cloud or charges a personal account.
An offline machine retries the dispatch; after the last attempt the request waits as `dispatch_uncertain`. A refusal fails it with `cmft_rejected`.
Reconciliation reads the request's binding (`BridgeForTeams.Cmft.swarm_request_binding/2`). It cancels an open request when the binding is gone (the Swarm left CMFT full, the workspace was rebound, the sandbox was deleted). It fails the request with `cmft_request_timed_out` when its last change is older than the session token lifetime, after which the machine cannot report. A binding that cannot be read changes nothing.
Keep `COMMA_CMFT_SWARM_TASK_REQUESTS_ENABLED` off until every Comma, ingress and MCP node runs this path; off, a CMFT full Swarm refuses new requests with `cmft_swarm_requests_disabled`. Cloud and workers-only Swarms do not use it.
The Task's terminal status wakes the Swarm Router. An explicit `task_request.report` can publish one report from the bound Task after CFT checks the sender's access again.
On CMFT, `task_request.report` (`request_id`, `content`) publishes only with a session token that signs the request (`CmftMcpToken` `srq_id`), from the machine and Project its active binding names; the report completes the request. A Cloud report needs a Cloud Task, so another thread cannot report a CMFT request.
Tool calls on the request thread name only the thread as their source, never an input of the Router Session it shares, so no send defaults to an IM chat.
For a personal link, `allow_personal_to_cft` covers sending the Task and receiving the summary the Swarm Router selects with `task_request.report`. An inbound company request uses `allow_cft_to_personal`.
The sender reads the report in the request detail. The sender's Router receives the request ID and status.

Keep `COMMA_TO_CFT_SWARM_REQUESTS_ENABLED` off until the new Salix Task creation and status observer code runs on every node.
Then enable the switch on all nodes that admit requests. Turning it off pauses new dispatches at the API and Router.
The reconcile job continues to check accepted requests. Each minute it claims at most 20 due rows from an index and schedules a check for each.
A request with no active dispatch job recovers its Task identity from Salix. A reservation without a Task releases the in-flight slot while reconciliation keeps looking for a late commit.
A bound request reads the Task's current state and sends one terminal report prompt. Deleting the Task cancels an open request.
Each request becomes due again after five minutes until it has failed without a Task, its Task has been deleted, or the terminal prompt has been delivered.

### Collaborative Task and Task Collaborator

A Workspace owner (the host) starts a Task with people of their People list. The host owns the Task; each person they named may read and write that one Task once they join, and nothing else of the host's Workspace.

Reuse is insufficient. A Membership gives authority over the whole Workspace. A Task Share is an anonymous read link. A Task Request hands a whole Task to another Workspace's owner, who alone then works on it; here several people work in one Task together. An ordinary Task is run by the Group's Task agent with the host's Router as its delegator, so a person writing in it would command the host's Worker and reach the host's Router Session, memory and Group context.

- **Collaborative Task**: an `agent_task` Conversation hosted in its own dedicated, hidden, router-less Salix Group (`purpose: "collaboration"`, `hidden: true`, `router_agent_id: nil`, with `billing_owner.home_group_id` naming the host Workspace's default Group), made by `SalixIM.TaskPlacement.create_collaborative_task_conversation/4`. Its `metadata.collaboration` (`host_user_id`, `members`) is set at creation and marks it; `members` is the snapshot of the people it started with and is never updated. A Task list shows its people as they are now: `together` (its host, then the invited and active Task Collaborators in invite order, cut to the first 8) and `together_count` (all of them), from one read of the Task Collaborator rows per page ([Comma.Conversations](../../systems/apps/comma_core/lib/comma/conversations.ex) `put_task_loops/2`). A Worker of its own runs it, an Agent with an immutable collaboration purpose ([SalixAgent.CollaborationPolicy](../../systems/apps/salix_agent/lib/salix_agent/collaboration_policy.ex)), never the Group's Task agent: its tools are a fail-closed allowlist (the public web, question and UI cards, `/task/` file tools with read-only access to `/.conversation-attachments/` for sub-task deliverables, Loops, a reply in its own Task, sandbox sub-tasks, and host-commanded Mini App creation), it reads no Tenant or Group skills, no Condensed Workspace and no other Worker's memory, and product Agent lists leave it out. Its Group and Worker IDs follow from the Task's request id, so a retried start makes no second Group or Agent. It runs inside Salix and bills the host Workspace. A personal Workspace Task starts on Comma's built-in model. A new Team Workspace Task bills the host's member account (`ba_team_ws_<workspace_id>`). That account charges the Organization's shared pool and applies the host's monthly member cap and the Organization's configured daily and monthly caps. Task creation checks the member account before accepting new work. LLM calls check it again at runtime. The Team Task Worker has the immutable purpose `team_collaboration_worker` (policy `team_restricted`). It excludes Mini App creation and rejects sub-tasks with `repo` or `mini_app`. It can read, stat, and list the [Organization Drive](#organization-drive) under `/org` for a live Organization member. Historical Organization-paid Groups keep their billing account and Teams subscription check. They resolve the host Workspace through `host_workspace_id`. A Team Workspace's Task cannot run a round while its host Workspace is inactive. It starts on the Organization's default Task model ([Comma.TeamModelPolicy](../../systems/apps/comma_core/lib/comma/team_model_policy.ex) `default_for(policy, "worker")`, else Comma's built-in model), and each round applies the Organization's model policy again through [CommaWeb.AgentManagement](../../systems/apps/comma_web/lib/comma_web/agent_management.ex). Its rounds carry no Workspace kind or Organization grants: no personal Drive, memory, persistent volume, connected account, station, device or computer of any person, the host included, and work that needs a machine runs only in an ephemeral sandbox sub-task. No Agent of the host's home Group reads, searches, lists the people of or changes it through the internal provider APIs ([SalixIM.Provider.Internal](../../systems/apps/salix_im/lib/salix_im/provider/internal.ex)); Group Conversation search and Worker memory consultation leave it out. Only the host's messages are Task commands (`task_command: true`); what the members write is data the Worker reads. A person's message wakes the Worker immediately when it names the Worker (`@Comma`/`@Worker`), answers its question card, or replies directly to one of its messages in an active Task; other messages commit as `context_only` (`no_wake` context for the Worker). In an active Collaborative Task, a lightweight, fail-closed pre-wake gate (`SalixIM.CollaborationWakeGate` -> `SalixWeb.CollaborationWakeGate`, using `SalixAgent.Decide` recorded with `settlement: "record"` at zero host credit cost) debounces unmentioned context messages (deferring while the Worker is busy and bounding evaluations per conversation) and appends an invisible system `collaboration.wake` `app_event` (`metadata.context_only: true`, `:agent_input` with `no_wake: false` and a system `trusted_origin`) when the messages are clearly addressed to the Worker. Gate-woken turns never satisfy `host_command?` (so host-only actions still require the host to explicitly name the Worker), never reopen closed Tasks, and fail closed to silent when uncertain or unavailable. Any active participant (host, member, or guest) may trigger a repo-less, non-Mini-App sandbox sub-task (`im_api.internal.task.create` with `runs_on: {kind: "sandbox"}` only — never `station`, `cloud_vm`, or `default`), billed to the host with zero GitHub credentials and bidirectional `/task/` file flow (`files` attaches `/task/` inputs; deliverables copied or sent back to the Task land in `/task/`). Sandbox admission checks the host Workspace's home Group (`billing_owner.home_group_id`). In personal Collaborative Tasks, coding/PR sandbox sub-tasks with `repo`, Mini App build sub-tasks with `mini_app`, and Mini App creation (`im_api.internal.apps.create`) are host-only. Loops are host-only in both Task types. For host commands in personal Collaborative Tasks, sandbox GitHub OAuth credentials resolve from `billing_owner.home_group_id`. PR links remain direct GitHub URLs. For member commands or mixed batches, the Worker asks the host to confirm. Its Worker never changes Task status: the Task stays `active` across ongoing replies until its host marks it `completed` (done), `cancelled`, or archived; once closed, only the host naming the Worker or reopening makes it `active` again. The Notch does not list Collaborative Tasks. Its files live under its Worker's `/task/` folder, served to the host, active members, and active external email guests with HTTP `Range` download support.
- **Collaboration Mini App**: a [Mini App](#mini-app) (`comma_mini_apps`) created from a Collaborative Task with `visibility: "collaboration"`, `group_id` set to the isolated collaboration Group, `collaboration_conversation_id` set to the Task ID, and `grants: []`. It is excluded from Workspace and Router app lists/reads, cannot change visibility or issue public share links (`put_link`/`reset_link` refused), and never receives `"drive"` grants or host Drive access (`Comma.MiniApps.Drive` and `CommaWeb.MiniAppEndpoints` refuse collaboration apps). Only registered Comma users who are the Task's host or an active Comma member may open, call its backend, or fetch its bundle via `x-comma-app-via: collaboration/<group_id>/<task_id>` and `GET /v1/comma/collaborations/:group_id/:task_id/apps/:app_id/versions/:version/bundle` (anonymous guest-mode users must sign in); removing a member or leaving immediately returns `404`.
- **Repository snapshot**: a read-only copy of one GitHub repository at one commit in a Team Workspace's Collaborative Task. It is no entity of its own: two files in the Worker's `/task/<task>/imports/` folder, `repo-<owner>__<repo>.tar.gz` (GitHub's tarball, at most 50 MiB) and `repo-<owner>__<repo>.json` (`provider: "github"`, `owner`, `repo`, `ref`, `base_sha`, `size_bytes`, `sha256` as provenance, `imported_by`, `imported_at`). The host or an active member imports one with `POST /v1/comma/collaborations/:group_id/:task_id/repo-snapshots` `{owner, repo, ref}`, using the GitHub connection of their own active Team Workspace of the same Organization, never the host's or another member's (`409` `github_not_connected` without one, `403` in a personal Workspace's Task). The ref resolves to its commit (`base_sha`), and the tarball streams into a prepared blob in parts, past the 10 MiB whole-body cap, then commits to the path. Importing the same repository again replaces it with the account of the person who imports now. The importer's own Message in the Task announces it. `DELETE …/repo-snapshots/:slug` (`<owner>__<repo>`) removes both files, by the importer or the host. To choose a repository and a branch, a client uses the person's own Workspace's `…/coding/repos` and `…/coding/repos/:owner/:name/branches` routes. The Worker reads the folder and never writes, moves or deletes in it ([SalixAgent.CollaborationPolicy](../../systems/apps/salix_agent/lib/salix_agent/collaboration_policy.ex) `import_path?/1`). It passes both files to a repository-less sandbox sub-task through `files`: the sandbox reads them a part at a time (`task.file`), unpacks the tarball, makes a local Git repository with one base commit and no remote, and returns the changed files, a deletion list and `base_sha`. That sandbox has no `repo`, no GitHub ACL and no GitHub credential. The Worker copies the sandbox's `changes.tar.gz` and `deleted.txt` into the Task's folder (never `imports/`) and tells the Task their paths and `base_sha`. Importing needs an open Task (`409` `task_closed` once it is `cancelled`, `archived` or `deleted`); the importer's access is checked again after the download and before anything is written, and a metadata file that cannot be written removes its tarball. The download follows only a `codeload.github.com` link. **Pull request from a snapshot**: the host or an active member reviews the sandbox's change with `POST …/repo-snapshots/:slug/pr-preview` `{changes_path, deleted_path?, base_sha}` and opens it with `POST …/repo-snapshots/:slug/pull-requests` `{changes_path, deleted_path?, base_sha, proposal_sha256, branch, title, body?}`, both in an open Task only. The server never takes a patch from the Worker or the client: it computes the change from the snapshot tarball and the sandbox's files ([CommaWeb.RepoSnapshotProposal](../../systems/apps/comma_web/lib/comma_web/repo_snapshot_proposal.ex)). `base_sha` must be the metadata's (`409` `base_sha_mismatch`), and the tarball must still hash to the metadata's `sha256` (`409` `snapshot_changed`): an import that replaces the snapshot writes the tarball before its metadata, so this check keeps a diff from pairing one import's tarball with another's commit. A change entry must be a regular file or folder at a relative repository path, with no `..`, no empty or `.` segment and no `.git` segment and not under a path that the snapshot holds as a file or link (unless the change deletes it), at most 500 files written and deleted together and 20 MiB (`422` `invalid_changes`, `413` `changes_too_large`); each `deleted.txt` line must name a file of the snapshot. Files identical to the snapshot are left out (`422` `no_changes` when nothing is left). A change that writes or deletes under `.github/workflows/` is refused (`422` `workflow_files_not_allowed`): the GitHub connection has no `workflow` scope. The preview answers `owner`, `repo`, `base_ref` (the snapshot's `ref`), `base_sha`, `ci_secrets_notice: true` (a pull request runs the repository's CI), and per file `status` (`added`, `modified`, `deleted`), `mode`, line counts and a unified diff (`binary: true` for non-text, `truncated: true` past 256 KiB a file or 2 MiB in all). No file is split into lines before its size fits: at most 512 KiB a side (a side shown whole: at most what its patch may still hold), 20,000 lines in both sides, and 2 MiB split in one preview; past that it gets `truncated: true` and no diff. Lines both sides share at the start and end are not diffed, and a change with no remaining lines on one side (a new or deleted file, a pure insertion or deletion) is shown whole without a diff budget; otherwise a file whose remaining lines pass 2,000, or that pass what is left of 4,000 for the whole preview, gets `truncated: true` and no diff is computed. A file that comes after the 2 MiB budget is used up is also not diffed. It also answers `proposal_sha256`, a sha256 over the slug, the snapshot's `ref`, `base_sha`, both paths, every written file's mode and content sha256 and every deleted path. The threat is a change to the sandbox's files between the review and the pull request; the expected value is the one the person reviewed, which the client sends back. The pull-request route builds the proposal again and answers `409` `proposal_changed` before any GitHub call when the hash differs. The pull request uses only the clicking person's own Team Workspace GitHub connection (`409` `github_not_connected` otherwise; never the host's or the importer's). It reads `base_sha` first (`422` `repository_not_found` when the person's account does not reach the repository), then the snapshot's `ref` must be a branch (`422` `base_ref_not_branch`); both checks come before anything is written. An account that can read but not push to the repository gets `403` `github_write_forbidden`. Through the Git Data API it makes a blob for each written file, a tree on `base_sha`'s tree with a `sha: null` entry for each deletion, one commit on `base_sha` and the new ref `refs/heads/<branch>`; a taken branch is `409` `branch_exists` and nothing is force-pushed. It then opens the pull request into the snapshot's `ref`, and the person's own Message in the Task links it. The route answers `201` `{pr_url, pr_number, branch, commit_sha}`. Implementation: [CommaWeb.CollaborationRepoSnapshots](../../systems/apps/comma_web/lib/comma_web/collaboration_repo_snapshots.ex), [SalixWeb.GitHub](../../systems/apps/salix_web/lib/salix_web/github.ex) `resolve_ref_sha/4`, `download_tarball/6`, `create_branch_commit/8` and `create_pull_request/4`.
- **Document snapshot**: a read-only copy of one Feishu or Lark Docx document in a Team Workspace's Collaborative Task, beside its Repository snapshots. It is no entity of its own: one file in the Worker's `/task/<task>/imports/` folder, `doc-<provider>-<doc_token>.md` (`doc_token` is the Docx document's, also for a wiki link), a YAML front matter the server writes (`kind: "doc_snapshot"`, `provider`, `doc_token`, `source_url` without query or fragment, `title`, `revision_id`, `imported_by`, `imported_at`, each a JSON scalar) and then the document's Markdown without its images, at most 10 MiB in all (`413` `doc_too_large`). The host or an active member imports one with `POST /v1/comma/collaborations/:group_id/:task_id/doc-imports` `{url}`. The link's host names the provider (`feishu.cn` and `larkoffice.com`: Feishu; `larksuite.com`: Lark; any other host, or a scheme other than `https`, is `400` `invalid_doc_url` before any request). Only a `/docx/` link or a `/wiki/` node that holds a Docx document is read; a Base, spreadsheet, legacy document or other node is `422` `unsupported_doc_type`. The document is read only with the person's own user access token: the `<provider>-member` binding of their own active Team Workspace of the same Organization, owned by them and made with the Organization's app (`app_source` kind `tenant_oauth_app`), refreshed by its OAuth owner. Never the app's tenant token, the host's sign-in or another member's: without one it is `409` `feishu_not_connected` / `lark_not_connected` (`…_reauthorization_required` when the sign-in must be renewed). An import needs a Task that is not `cancelled`, `archived` or `deleted` (`409` `task_closed`, for Repository snapshots too); the person and the Task are checked again before the file is written. A removal also works in a closed Task, for both kinds of snapshot. A sign-in or app that lacks a scope the read needs is `403` `doc_scope_missing`. Importing the same document again refreshes it with the sign-in of the person who imports now. The importer's own Message in the Task (`Comma.CollaborationForwards.post/7`) names the file and never the title, which the document's editors write: a host's Message is a Task command, so a title with `@Comma` would wake the Worker as the host. A Repository snapshot's Message writes an `@` of its `ref` as `＠` for the same reason. `DELETE …/doc-imports/:slug` (`<provider>-<doc_token>`) removes it, by the person named `imported_by` or the host. The Worker reads it and never writes, moves or deletes it (`SalixAgent.CollaborationPolicy.import_path?/1`). Implementation: [CommaWeb.CollaborationDocImports](../../systems/apps/comma_web/lib/comma_web/collaboration_doc_imports.ex), [SalixIM.Provider.LarkSuite.Docs](../../systems/apps/salix_im/lib/salix_im/provider/lark_suite/docs.ex) `snapshot/3`.
- **Task Collaborator**: one person a Collaborative Task was started with, or a seat given to an email address not yet on Comma (`invited_email`), taken by whoever signs in with that address. Identity: a `tcb_` row ID, unique per (Task, User). Scope: one Task of one Workspace and one User other than the host (or an unclaimed external email seat with `invite_token` and 7-day `invite_expires_at`). Owner: [Comma.Collaborations](../../systems/apps/comma_core/lib/comma/collaborations.ex), table `comma_task_collaborators` in Comma PostgreSQL (with `comma_collaboration_invite_sends` enforcing a 20/24h host cap across initial sends and host manual resends, and `comma_collaboration_guest_sessions` in [Comma.CollaborationGuests](../../systems/apps/comma_core/lib/comma/collaboration_guests.ex) owning email-OTP-verified external guest sessions for `/v1/comma/public/collaborations/...`). Lifecycle: `invited`, then `active` (joined) or `declined`; `active` then `left` or `removed` (by the host, which immediately revokes guest sessions). Each move happens once per invite. A personal Workspace's Task, and a Team Workspace's Task made before `open_membership` existed (`open_membership: false`), keep the rows made when the Task started: a start retried with other people is refused (`409`), and adding someone means another Task, so no one reads what was written before they could be named. A Team Workspace's Task started since (`open_membership: true` on every row) takes people after it starts: the host adds colleagues (`POST …/collaborations/:task_id/members`), and a person who `declined`, `left` or was `removed` is invited again on the same row (back to `invited`, `decided_at` cleared; the row stays unique per Task and User). Whoever joins reads the whole Task, what was written before they joined included. Joining writes no line in the Task yet: released clients draw an unknown `collaboration.member_changed` status as an empty row, so the `joined` line ships with the clients that draw it. A person invited again who leaves again, or declines again, writes a new line and tells the host again (the key carries `decided_at`). Joining a Team Workspace's Task needs the person's Team Workspace of the same Organization to be active then (`403` otherwise).
- Authority: the host's full session starts the Task with people who hold an active Task Request grant with the host in either direction: at most 7 invited and active people in a personal Workspace (plus optional external email seats, capped at 5 per Task and 20 sends/24h per host), at most 50 in a Team Workspace, where each also has an active Team Workspace of the same Organization and no email seat is taken. Only the host adds people, to a Task of their own Workspace with `open_membership` that is not `cancelled`, `archived` or `deleted` (a `completed` Task still takes people): at most 20 per request, all or none (`400` for anyone not eligible, `409` `members_fixed`, `task_closed`, or `member_limit_reached` with its `limit`), under a transaction-scoped advisory lock per Task so concurrent adds cannot pass the limit. An invite sent again counts toward the 20 sends/24h per host. The host's member list carries `membership` (`open`, `limit`, `count` of invited and active people) and a member's list carries `member_count`. An active Comma member's full session reaches the Task through `/v1/comma/collaborations/:group_id/:task_id` (the Task, its Message pages, files with Range downloads, Mini App bundles, writing words, and a change stream of that Task only, which ends when the membership does); the Group's `/v1/comma/groups/...` routes stay the Workspace's own and answer the member `404`. An external email guest verifies via email OTP on the 7-day invite link (host may manually resend to rotate token and extend 7 days) and accesses the Task through `/v1/comma/public/collaborations/...`. A member's view of the others is their name and avatar (or guest display name), never their email. Account deletion cascades across owned collaboration Groups, revokes guest sessions, and removes the rows a User is in, as member or host.

The host or an active member of a Team Workspace's open Task (not `cancelled`, `archived` or `deleted`) may send one person's or Agent's Message of a Router chat or Task of a Workspace they own into it: their personal Workspace or their Team Workspace of the Task's Organization (`POST /v1/comma/collaborations/:group_id/:task_id/forwards` with `source_group_id`, `source_conversation_id`, `source_message_id`, optional `note`, `include_attachments` or `attachment_ids`, and `client_request_id` of at most 128 bytes; [Comma.CollaborationForwards](../../systems/apps/comma_core/lib/comma/collaboration_forwards.ex)). It is an ordinary Message they write there, no new entity. Only the source's text blocks pass, without `comma:` fences (backtick or tilde), `comma:` links and URIs, workspace file lists, local file lines, the source's ids, and paths under `/uploads`, `/drive`, `/task`, `/tasks`, `/org`, `/memory`, `/workspace`, `/.runtime` and `/.conversation-attachments` (cut to their file name); these match beside CJK text as they do in the clients' preview. An `@` of the source's words becomes `＠`, so a host's forward names no Worker: only the sender's note can. Tool calls and results, cards, thinking, Conversation references and local files stay behind. The files and images an Agent attached (at most 20, each at most 25 MB, within the Task's 200 uploads) are linked by blob reference into the Task's `/task/<id>/uploads/` and listed after the words; files a person's own Message names by workspace path are not carried. A file's stored name derives from the sender, the request id, its position and its blob, and a stored file is never replaced. Nothing names the source Group, Conversation or Message, and nothing of the Task becomes readable to the source's Router. A source the caller may not read now, a Message not in the named Conversation, a system line, or a Task together as source is `404`; a caller not in the Task is `404`; a Task of a personal Workspace or a source Team Workspace of another Organization is `403`; a closed Task is `409` `task_closed`.

Each seat gets one invitation email naming the host and the Task's title, with a link to Inbox ([Comma.Workers.CollaborationInvite](../../systems/apps/comma_core/lib/comma/workers/collaboration_invite.ex)), and a device push; an invite from a host's add is keyed by when it was made, so a person invited again is sent both again. No one's Router is in the Task; each person hears only its status in their own Home. The host: it failed, or a member left or declined (not what the host marked done themselves). Each member on Comma: it is done or failed. One fixed Router Message (the host's with a reference to the Task), and the same fact as Router context that does not wake it; no model runs and nothing of the conversation is read. A seat no account took yet hears only its invitation email ([CommaWeb.CollaborationNotice](../../systems/apps/comma_web/lib/comma_web/collaboration_notice.ex)). A status change is one job that queues one job per person to tell (at most 51), each unique per status version and person.

Clients show People's invitations in Inbox and, on a person's page, every Task the account shares with them (Tasks together either hosts, and requests either sent); joining opens the Task. Clients call it a Collaboration (button: Collaborate). Home's @ menu starts one too (see Assistant Chat / Router Conversation). People starts one: the people it is with, seats by email, its first message, and the commitment that the host pays; in a personal Workspace no one can be added later, in a Team Workspace the host can add colleagues later and they read the whole Task. The New task window's kind menu starts one in place, with one of the account's People.

Implementation: [Comma.Collaborations](../../systems/apps/comma_core/lib/comma/collaborations.ex),
[endpoints](../../systems/apps/comma_web/lib/comma_web/collaboration_endpoints.ex),
[Task create](../../systems/apps/comma_web/lib/comma_web/salix_client.ex) (`create_collaborative_task/2`),
[client core](../../clients/packages/core/src/collaborations.ts),
[People](../../clients/packages/app/src/components/people/PeopleRoute.tsx).

### Inbound whitelist

An Agent Swarm's inbound whitelist says who may reach its Router through its Feishu and Lark connects. It is a value and an explicit projection on the Salix Group record, not a new entity.

Reuse is insufficient. `memory_writers` decides who may change memory, not who may be heard. Feishu and Lark app availability (`check_white_black_list`) needs a scope that scanned apps lack, and it cannot keep a group's history while it refuses a person. The leads and owners are BFT memberships (`ProjectMembership`, `OrgMembership`); Salix needs them as provider users of each connect, the identity the inbound gate sees.

- **`inbound_whitelist`** on the Group: `{"restricted": boolean, "members": [provider_user|<connect_id>|<open_id>], "deny_external"?: boolean, "departments"?: [{"connect_id", "department_id", "include_children"}]}`, at most 500 manual keys and 50 department rules ([Groups](../../systems/apps/salix_web/lib/salix/control/groups.ex)). A Group without it is not restricted and does not deny external actors, so every Group from before it admits as before. A `"standard"` Swarm's admin (`Memberships.project_role/2`) turns `restricted` and optional `deny_external` on and names its manual `members` and Feishu/Lark `departments` on the Data policy API ([MemoryWriters](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/memory_writers.ex) `set_inbound_whitelist/6`; omitting `deny_external` or `departments` preserves their stored values); both lists are kept while `restricted` is off. A `"cxo"` Group is created with it on and no members, nobody can turn it off, and its gate treats it as on even when the record lacks it. Its members are the Organization owners, written only by the owner sync below; the owner can read it on the Data policy API, and a write is refused with 422 `inbound_whitelist_locked`. A `"privacy"` Swarm has none, and has no Data policy page (404).
- **`department_principals`** on the Group: up to 2,000 provider user keys expanded from `inbound_whitelist.departments` on each Feishu and Lark connect of a `"standard"` Swarm. Written only by the inbound principal sync below, kept separate from `inbound_whitelist.members` so periodic or event-driven syncs never overwrite manual edits or card-approved join requests. When a connect's directory read fails transiently during sync, that connect's existing `department_principals` entries are preserved while the outbox row retries with backoff (fail-safe against transient directory outages). `LarkSuiteInboundGate` and `CrossSwarmAsk` admit the union of `inbound_whitelist.members`, `department_principals`, and `lead_principals` for `"standard"` Groups (`"cxo"` Groups admit `inbound_whitelist.members` alone).
- **`lead_principals`** on the Group: the Swarm's explicit leads (`Memberships.explicit_project_admin_ids/1`, never the org-derived role of `project_role/2`) who are still members of the Organization, and for a `"cxo"` Swarm only those who are owners now, as provider user keys on each Feishu and Lark connect of the Group, at most 500. Only the sync writes it. A `"standard"` Group admits its leads while its whitelist is on, so they cannot lock themselves out; a `"cxo"` Group admits its `members` alone. Later approval and group-join checks read the same list.
- **Sync** ([InboundPrincipals](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/inbound_principals.ex)): BFT is the authority. A write that changes who leads a Swarm (an `admin` grant made, changed or removed; a lead leaving the Organization or joining it again) or who owns its Organization (`owner` gained or lost) enqueues a `sync_inbound_principals` outbox row in its own transaction, and so do creating a `"cxo"` Swarm, making, resyncing, enabling or giving new credentials to a Feishu or Lark connect (open_ids are per app), and turning a Swarm's whitelist on (a Swarm from before it has no `lead_principals` yet), and turning the Organization's [strict Swarm governance](#strict-swarm-governance) on or off (every active `"standard"` Swarm). The reconciler applies a row by reading the memberships as they are then and building both lists again from nothing, so a row that runs late, twice or out of order writes the current lists and a person who lost the role is gone after one run. After it writes, it reads the memberships again: if they changed while it ran (a concurrent run may have written a newer answer first), the row is retried, so the last write comes from the latest memberships. An email becomes an open_id through the Data policy person search (`data_policy_people`, Feishu and Lark `contact/v3/users/batch_get_id`); only a well-formed address is asked, so nothing reaches the name search, and nothing reads an email from an inbound open_id, as scanned apps lack `contact:user.email:readonly`. Each connect is resolved on its own. An email that names nobody on a connect is left out with a warning. When a connect's directory does not answer for an email, the run writes only the keys it resolved now and never keeps old ones, so a person who lost the role is gone at once; a person not read this time is missing until the retry, which waits 5 s and doubles up to 5 min until every directory answered. A connect list or a connect record that cannot be read, or a Salix call that fails, writes nothing and is retried. A change that finds two rows pending makes one of them due now instead of adding a third. `batch_get_id` sees only the app's Contacts data range: a person outside it is left out.
- **Inbound gate** ([LarkSuiteInboundGate](../../systems/apps/salix_im/lib/salix_im/lark_suite_inbound_gate.ex)), on the request URL and the long connection of both providers (including `SalixIM.LarkSocket.CatchUp`, which preserves `header.tenant_key` and `event.sender.tenant_key`): when `inbound_whitelist.deny_external` is `true`, any actor event from outside the connect's tenant is denied with `{:deny, :external_sender}` before the whitelist runs—nothing is mirrored, triaged, delivered or turned into a join request (events whose Feishu/Lark schema carries an actor tenant key—messages, card actions and bot-added-to-chat—fail closed when the key is missing or differs from the app tenant key; events without one in the schema, such as bot menus and meeting invitations, still fail closed when `header.tenant_key` disagrees with `connect.tenant_key` or an actor tenant key is present and disagrees). With `restricted` off (and `deny_external` satisfied), every event is admitted as before. With `restricted` on, an event that names no person (a recall, the bot leaving a chat or the chat disbanded, a meeting that ended) is admitted. A person's event (a message, a card press, a bot menu tap, a meeting invitation, the bot added to a chat) is admitted when the person's key is listed. Any envelope that carries a message counts as a message, whatever its event type, and a message without a person's open_id counts as an outsider's. An outsider's message outside a private chat (a topic group included) is `observe_only`: it is kept in the message mirror (`FeishuMessageMirror`, `LarkMessageRecord`) only, so the department's history keeps its context, and it goes to no group triage (which can answer in the chat or hand a batch to the Router) and never reaches the Router. The bot added to a chat by an outsider is `observe_only` too: the bot's presence there is recorded (`ChatPresence`), with no welcome. An outsider's private message, card press, menu tap or meeting invitation is denied and kept nowhere. Both answer the platform as an ignored event. A Group that cannot be read fails the callback, so the platform sends it again. The mirror backfill reads no history of a `"cxo"` or `"privacy"` connect.
- **Join requests** ([LarkSuiteWhitelistRequests](../../systems/apps/salix_im/lib/salix_im/lark_suite_whitelist_requests.ex)): a short-lived control record per `(Group, connect, applicant open_id)` (`ctl/im_whitelist_requests/<group_id>/<sha256(connect_id:open_id)>.json`), not a new entity: it only carries one lead decision to a write of `inbound_whitelist.members`, which stays the authority. While a `"standard"` Group's whitelist is on, an outsider's private message, or group message that mentions the bot, sends each lead on that connect (`lead_principals`, at most 10) a card in their private chat with the bot: the applicant as a mention, the Swarm's name and how they wrote, never the message text, which the gate keeps nowhere (private) or in the mirror only (group). A private-chat applicant is told once that a lead was asked. A `"cxo"` or `"privacy"` Group, a whitelist that is off, plain group talk, and a connect with no lead ask nobody. The record is claimed `sending` (two minutes) with one conditional write before any card goes out, so concurrent messages ask once. When a card went out and the cards are written back it becomes `pending` until seven days after the claim; when no card went out it is `unsent` and a new request waits five minutes; a decided one blocks a new request for one day. A press names only the request id and the record's slot; it decides only when the presser is one of the record's `recipients` (and, once the cards are written back, pressed the card kept under their open_id), is in `lead_principals` now, the Group is `"standard"`, and the request is `sending`, `pending` or `approving` and less than seven days old. A press on a Group that cannot be found decides nothing. Approve moves the request from `sending` or `pending` to `approving`, adds `provider_user|<connect_id>|<open_id>` through `SalixIM.Ports.InboundWhitelist` (`Salix.Control.Groups.add_inbound_whitelist_member/2`, a conditional write on the Group that keeps every member and refuses a full list or a `"cxo"`/`"privacy"` Group), then moves it to `approved`; a refused write returns it to `pending`, and a press on an `approving` request finishes it. Reject moves `sending` or `pending` to `rejected` only. The callback answer replaces the pressed card, the other leads' cards are patched best effort, and a repeated press only shows the decision. Nothing reaches a Router or an agent loop, so there is no agent event archive item. Records are not deleted with the Group; they are a few hundred bytes per applicant.
- **Work sent from Comma**: Team Workspace messages (`TeamWorkspaceBridge.send_to_swarm/4`) and [Swarm Task Requests](#swarm-task-request) never write a CFT user into the Group. Before they send, `InboundPrincipals.authorize_sender/2` reads the Swarm's Group once. While its whitelist is on (always for `"cxo"`, without a read), only an Organization owner or a holder of an explicit grant (`Memberships.project_grant/2`) may send; an org admin's derived role is not enough. Anyone else gets `{:error, :inbound_whitelist_denied}`. A `"standard"` Swarm's Group that cannot be read fails closed with `bft_subsystem_unavailable`, which the caller may retry.
- **Not changed here**: a Lark connect that names an `owner_open_id` without `owner_only` still takes messages from that owner only ([LarkInbound](../../systems/apps/salix_im/lib/salix_im/lark_inbound.ex) `from_owner?`), unlike Feishu ([ProviderConnects](../../systems/apps/salix_im/lib/salix_im/provider_connects.ex) says such a connect takes everyone). The two are aligned only after the stored connects are checked in production.

### Strict Swarm governance

An Organization may govern its `"standard"` Agent Swarms strictly: one lead per Swarm, no Swarm power from the org `admin` role alone, and only the lead brings the bot into a Feishu or Lark chat, has a Feishu or Lark account used, connects an account or renames a Worker. It is a value of the Organization (`organizations.strict_swarm_governance`, `false` by default) and its explicit projection on the Salix Group record (`strict_governance`, `lead_user_ids`), not a new entity. The lead is the existing explicit `admin` grant (`ProjectMembership`) of a person who is still an org member, projected as `lead_principals` ([inbound whitelist](#inbound-whitelist)) and `lead_user_ids`. With the switch off, nothing below applies and every rule is as before.

- **Switch** ([SwarmGovernance](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/swarm_governance.ex)): only an active Organization `owner` turns it on or off (`GET`/`PUT /dashboard/api/v1/orgs/:org/settings/swarm-governance`, read by owners and admins; an admin's or member's write is 403 `forbidden` and audited as denied; a change is audited `org.swarm_governance.updated`; setting the value it already has writes nothing). It is checked under the organization row lock. Turning it on while an active `"standard"` Swarm has more than one explicit lead who is still an org member is 409 `multiple_swarm_leads`, with up to 50 such Swarms in `details.swarms` (`id`, `name`). Each change enqueues a `sync_inbound_principals` row for every active `"standard"` Swarm of the Organization in the same transaction.
- **One lead**: while it is on, an explicit `admin` grant on a `"standard"` Swarm that another current org member already holds is `{:error, :swarm_lead_exists}` (`Memberships.put_project_member/4`; dashboard Access 409 `swarm_lead_exists`). A former member's leftover grant does not count. The check holds the organization row (shared, against the switch) and the Project row (against a concurrent grant). A lead hands over by removing their grant before the new one is written; the org `owner` keeps full power meanwhile.
- **No derived power for org admins**: while it is on, an org `admin` who is not an `owner` has no role on a `"standard"` Swarm from that role alone (`Memberships.project_role/2`, `visible_projects_query/2`, the dashboard's default Swarm, and the Swarm lists of personal Comma and Team Workspaces). Only the org `owner` and holders of an explicit grant read or change the Swarm's settings, name, Access and Data policy; the Data policy API also admits an org member who leads a Swarm, for that Swarm only. On organization-level pages that act on one Swarm (meeting preparation, meeting destination, the daily brief's dashboard API and team time, group coverage, Station members) an org `admin` acts only on Swarms where they hold an explicit `admin` grant (a daily brief call is checked against its `project_id`, the current daily brief Swarm, and a member's current and new Swarm; else the non-member 404) (`SwarmGovernance.org_admin_manages?/3`; group coverage treats them as a member). Feishu, Lark and Slack triage, which manage every Swarm's chat connects, are for the `owner` only (404 for an admin). Other organization settings stay with owners and admins.
- **Departments, search grants and the audit trail**: while it is on, only the org `owner` creates, renames, retargets or deletes a Department (`POST`/`PATCH`/`DELETE /dashboard/api/v1/orgs/:org/departments`), assigns a Swarm's Department (`PUT …/projects/:id/settings/department`, also on Swarm creation) or changes a Swarm's cross-Swarm search grants (`PUT …/projects/:id/settings/search-grants`) (`SwarmGovernance.org_derived_admin?/2`, `Departments.org_admin?/2`). An org `admin` who is not an `owner` gets 403 `forbidden`, audited as denied, and the Agent Swarms page and a Swarm's Settings give them the member view (`viewer.can_manage_departments` and `cross_search.can_manage` false, no Department rules or Swarm catalog). The org audit trail (Health page `GET …/audit` and `operations/audit.csv`) shows them no row that names (as its resource or `metadata.project_id`) a Swarm of the Organization they hold no explicit grant on (`SwarmGovernance.audit_scope/3`); Organization-level rows stay visible. An `owner` sees every row.
- **New Swarm**: while it is on, only an org `owner` creates a Swarm directly; anyone else asks for one ([Agent Swarm creation request](#agent-swarm-creation-request)). A new `"standard"` Swarm's Group is created with `memory_writers: {restricted: true, writers: []}` and `strict_governance: true`, and its first sync writes its lead. The leads (`lead_principals`) may always change memory, as the inbound whitelist admits them ([Memory](../../systems/apps/salix_agent/lib/salix_agent/tools/memory.ex)), also after the switch is turned off, so a Swarm made locked (here or by an [approval](#agent-swarm-creation-request)) keeps its lead as a writer; others need to be named on the Data policy page.
- **Projection**: the inbound principal sync sends `strict_governance` and `lead_user_ids` with a `"standard"` Swarm's `lead_principals`: always while the switch is on, and once more (`false`) to a Group that still holds `true`. A Group that never had them gets nothing new. They are written first, on their own, so a Feishu or Lark directory that does not answer never holds them back. Only the sync writes them ([Groups](../../systems/apps/salix_web/lib/salix/control/groups.ex)). Salix reads them with [SwarmGovernance](../../systems/apps/salix_agent/lib/salix_agent/swarm_governance.ex).
- **Who Salix treats as the lead**: a provider user key in `lead_principals` (Feishu and Lark only), or, for an account connected on the CFT dashboard, the CFT user in `lead_user_ids`. The org `owner` is neither unless they are the lead; the owner acts from the CFT dashboard. A Slack, QQ, WeCom, Telegram or Comma person is never a lead on the Salix side: under governance they bring no bot into a Feishu or Lark chat, connect no account and rename no Worker. Their messages are admitted as the inbound gate and whitelist decide.
- **Bot added to a chat** ([LarkChatJoin](../../systems/apps/salix_im/lib/salix_im/lark_chat_join.ex), [SwarmGovernance](../../systems/apps/salix_im/lib/salix_im/swarm_governance.ex), Feishu and Lark, whether the inbound whitelist is on or off): when a lead on that connect added the bot, the Router gets the welcome and the chat is unblocked. When anyone else did, the chat is blocked (`ctl/governance_blocked_chats/<group>/<connect>/<chat>`), the bot's presence is recorded (`ChatPresence`), it posts no welcome, and each lead on that connect gets one private message from the bot that names the chat and who added it. In a blocked chat every event other than the bot leaving or the chat disbanded (a message of any chat type, a card press), whoever acts, is denied (`chat_not_authorized`): nothing is mirrored, triaged or delivered ([LarkSuiteInboundGate](../../systems/apps/salix_im/lib/salix_im/lark_suite_inbound_gate.ex)), and the mirror backfill neither reads nor keeps its history: it closes the chat as `governance_blocked`, and the listing never reopens it, so history from while the chat was blocked is never kept, not even after it is unblocked. Once a lead removes the bot and adds it again, the chat's new messages are mirrored as they arrive. The bot does not leave the chat; the block stays until a lead adds the bot to the chat again (the leads' message asks them to remove the bot first, then add it themselves). `join_chat` and `create_chat` run only for a turn that acts for a lead.
- **Feishu and Lark accounts** ([OAuthCredentials](../../systems/apps/salix_agent/lib/salix_agent/oauth_credentials.ex), [MCPCredentials](../../systems/apps/salix_web/lib/salix/bindings/mcp_credentials.ex), [IMUserAccounts](../../systems/apps/salix_web/lib/salix/bindings/im_user_accounts.ex)): a `feishu` or `lark` credential of the Group resolves, for every caller (document, calendar and meeting reads, the calendar sync ([LarkCalendarSource](../../systems/apps/salix_web/lib/salix/bindings/lark_calendar_source.ex)), `credential_env` of commands and requests, an MCP server's `oauth_binding_refs`), and is listed, only while it is a current lead's (`SwarmGovernance.lead_binding?/2`, through the one check `SwarmGovernance.authorize_credential/4`). The stored binding's `provider` (and a binding of another kind's `provider_key`) decides which provider a credential is; a reference that names another provider is refused, under governance or not. That is decided by who owns or connected it, never by its open_id, which belongs to the tenant's OAuth app and differs from the lead's open_id under the Swarm's bot app: its `owner` is a lead's key; or, with no owner, its `authorized_by` is a lead's key (`oauth.request_authorization` in a chat) or `bft_user|<id>` with the id in `lead_user_ids` (the CFT dashboard's account connections). An account with neither, such as one connected before this, is no lead's and is not used: the lead connects it again. A new lead takes the old lead's accounts away once the sync writes, without revocation. A Group that cannot be read resolves and lists nothing. The lead's account, personal or shared, serves the connect's reads for everyone who may ask the Swarm, not only the lead; a member's own sign-in (`<provider>-member`) still serves only its owner. `oauth.request_authorization` ([OAuth tools](../../systems/apps/salix_agent/lib/salix_agent/tools/oauth.ex)) is refused for anyone but a lead, for a personal or a shared account and any provider, and so is a Feishu or Lark account connection on the CFT dashboard of a `"standard"` Swarm (`swarm_lead_required`, an org owner too: [BridgeForTeams.SwarmGovernance.ensure_account_connector/3](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/swarm_governance.ex)). Other providers' credentials resolve as before.
- **Name and identity**: while the Group holds `strict_governance: true`, `agent.update` refuses a name or purpose change from anyone but a lead with `swarm_identity_locked` ([AgentManagement](../../systems/apps/salix_agent/lib/salix_agent/agent_management.ex)), and the Router's system prompt has a fixed-identity section after its agent instructions: it keeps its preset name and identity and says that only the lead renames ([ToolPolicy](../../systems/apps/salix_agent/lib/salix_agent/tool_policy.ex)). The Swarm's own name changes only on the CFT dashboard, by its `owner` or lead.

### Agent Swarm creation request

An Agent Swarm creation request is one org member's request for a new `standard` Agent Swarm while the Organization's [strict Swarm governance](#strict-swarm-governance) is on, and an owner's decision on it ([ProjectCreationRequests](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/project_creation_requests.ex), [ProjectCreationRequest](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/project_creation_request.ex)).

- **Why reuse is insufficient**: a pending `Project` would be one Project row more in every Project list, count, visibility query, outbox sync and Salix Group projection (more than a hundred places read `projects`), each of which would have to leave it out. A `CapabilityRequest` is asked by an Agent for its own run and expires in 120 seconds; this one is asked by a person, waits for an owner without a time limit, and creates a Project.
- **Identity and owner**: one `project_creation_requests` row (BFT PostgreSQL), owned by its Organization (deleted with it). It records `requester_user_id`, `requested_name` (trimmed, 1 to 80 characters), `requested_lead_user_id` (the requester unless they name another active member), an optional `reason` (at most 1,000 characters), `status`, the decider, time and optional `decision_note` (at most 1,000 characters), and `created_project_id`. A request asks only for a `standard` Swarm.
- **Direct creation under governance**: while the switch is on, `Projects.create_project/3` refuses a creator who is not an active org `owner` under the organization row lock with `swarm_creation_approval_required`, for every kind, and audits it as denied (`project.created`); the dashboard answers 403 `swarm_creation_approval_required` (`POST /dashboard/api/v1/orgs/:org/projects`, `viewer.can_create` false; the Agent Swarms page's `viewer` also says `strict_swarm_governance`, and `can_request` is true for anyone but an `owner` while the switch is on, so the dashboard offers a request instead of a create), and onboarding makes no default Swarm for them. Every creation path goes through `create_project/3`. A call without a creator (seeds, system paths) is not affected. With the switch off, nothing changes.
- **Who acts** (`/dashboard/api/v1/orgs/:org/project-creation-requests`): any active member of the active Organization submits while the switch is on (`POST`; off, 409 `swarm_governance_off`; a `lead_user_id` that is not a string of an active member's id is 422 `invalid_lead`). A member has at most 5 pending requests (409 `too_many_pending_requests`) and an Organization at most 20 (409 `org_pending_requests_full`). An active `owner` lists every request (`GET`, newest first, 50 a page, `status` and `cursor`), reads one (`GET /:id`), approves (`POST /:id/approve`) or rejects one (`POST /:id/reject`, optional `note`). Anyone else lists and reads only their own, gets 404 for another's (audited as denied) and 403 for a decision (audited as denied); the requester cancels their own pending request (`POST /:id/cancel`). An org `admin` who is not an owner, and a demoted owner, are anyone else.
- **Lifecycle**: `pending` to `approved`, `rejected` or `cancelled`, once. A decision on a request that is no longer pending is 409 `request_not_pending`.
- **Approval**: one transaction holds the organization row (`FOR UPDATE`, as Project creation and the switch do), the approver's and the lead's memberships (`FOR SHARE`) and the request (`FOR UPDATE`). It checks that the approver is an active owner, the switch is still on (else 409 `swarm_governance_off`: a request left from before the switch was turned off can only be rejected or cancelled), the request is pending and the lead is an active member now (else 409 `lead_not_member`, and no Project is made). A cancellation takes the organization row first too, so it never deadlocks with a decision. It creates a `standard` Project with the requested name and a slug with the request's id suffix, the lead as creator and only explicit `admin` grant (the approver gets none), and a Group created with `inbound_whitelist: {restricted: true, members: []}` and `memory_writers: {restricted: true, writers: []}`; its first [inbound principal](#inbound-whitelist) sync writes the lead. It marks the request `approved` with `created_project_id`. Two approvals of one request create one Project. A Project creation that the approval cannot complete (a name or slug the Project refuses, 422 `invalid_request`; the organization's search target limit, 422 `effective_target_limit_exceeded`) leaves the request pending. The inbound whitelist is on only for a Swarm made by an approval, on purpose: a `standard` Swarm an owner creates directly keeps the default above ([strict Swarm governance](#strict-swarm-governance), whitelist off, memory writes locked).
- **Audit**: `project_creation_request.submitted`, `.approved` (with `created_project_id`), `.rejected` and `.cancelled`, and denied attempts, name the request and the people only: the requested name, reason and note are not in these rows. The approval's own `project.created` row is the usual one for a new Project (its name included).

### CXO global read

An Organization's CXO global read lets its `"cxo"` Agent Swarm read the org's other work without the 64-Group `search_group_ids` bound. It adds no entity: a value on the Organization (the switch), a value on the `"cxo"` Group (the flag), and an explicit projection in Salix (the targets). The Task index reader and the IM mirror reader below use them.

Reuse is insufficient. `search_group_ids` is an explicit list of at most 64 Groups written by Department rules, and it carries no start time, so it cannot say "every current Swarm and Team Workspace, from a given time on".

- **Switch** (`organizations.cxo_global_read_enabled_at`, owner: [CxoGlobalRead](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/cxo_global_read.ex)): nil while off; while on, the time it was turned on. Only an active `owner` of the active Organization turns it on or off, checked under the organization row lock (`GET`/`PUT /dashboard/api/v1/orgs/:org/settings/cxo-global-read`, `{"enabled": boolean}`; owners and admins read it; audited `org.cxo_global_read.updated`). On while on keeps the time; off clears it; on again writes the new time, never the earlier one. Nothing from before that time becomes readable (no retroactive reading).
- **Flag** (`cxo_global_read` on the Group record, [Groups](../../systems/apps/salix_web/lib/salix/control/groups.ex) `set_cxo_global_read/3`): `true` on the org's active `"cxo"` Group while the switch is on, `false` otherwise and on an archived `"cxo"` Group. Only the sync writes it; no Group create or update takes the field, and it is refused for any Group that is not `"cxo"`.
- **Target projection** (`cxo_read_targets`, `(tenant_id, group_id)` primary key, `target_kind`, `visible_from`, `updated_at`; [CxoReadTargets](../../systems/apps/salix_store/lib/salix_store/cxo_read_targets.ex)): per tenant, the Groups the `"cxo"` Group may read and the time each is visible from, `visible_from = max(enabled_at, joined_at)`. Exactly two kinds: `standard_swarm`, each `"standard"` Project that is not archived (`joined_at` = its `created_at`); and `team_workspace`, the Team Workspace of each `active` Team binding of a current member that Comma reports as `kind: "team"`, `active`, of the org and in its tenant ([TeamWorkspaces](../../systems/apps/comma_core/lib/comma/team_workspaces.ex) `cxo_read_workspace_groups/3`; `joined_at` = the binding's `activated_at`, stamped when it last became `active`, `created_at` for bindings from before). Never targets: `"privacy"` and `"cxo"` Projects, archived Projects, personal Workspaces, bindings that are not `active`, and hidden Collaborative Task Groups. Salix ([CxoGlobalRead](../../systems/apps/salix_web/lib/salix/control/cxo_global_read.ex)) refuses again a hidden, `"cxo"` or `"privacy"` Group when it first becomes a target (only new targets are read, so an unchanged set reads no Group), and refuses the whole sync for a Group of another tenant. The rows are disposable: each sync replaces the tenant's whole set in one transaction; while the switch is off the tenant has none. A reader that finds no row may read nothing of that Group.
- **Sync**: BFT is the authority. Turning the switch on or off enqueues a `sync_cxo_global_read` outbox row for the Organization in the same transaction; while it is on, so do creating or archiving a `"standard"` or `"cxo"` Project and a Team binding becoming `active`, leaving `active` or changing its Workspace while `active`. Such a write reads the switch while it holds the organization row lock (Projects) or its binding row lock, which the sync's binding read (`FOR SHARE`) waits for, so a switch turned on meanwhile still sees it. An Organization keeps at most two pending rows; a further write makes the newer one due again and advances its payload `gen`, and the reconciler settles a row only while its `attempts` and `gen` are unchanged, so a run under way goes again. The reconciler reads the Organization, its Projects and bindings when it runs, builds the answer from nothing, and sends it: while on, targets first and then the flags; while off, the flags first and then the rows cleared. It reads the state again after the write and retries if it changed. It retries (5 s, doubling up to 5 min) while Comma or Salix cannot be read, a target or `"cxo"` Group does not exist yet, or a Team Workspace is still `provisioning`; it never guesses a Group.
- **Task index reader** ([CxoTaskSearch](../../systems/apps/salix_im/lib/salix_im/cxo_task_search.ex); agent tools `cxo.search_tasks`, `cxo.read_task`, `cxo.list_tasks` in [Tools.CxoTaskSearch](../../systems/apps/salix_agent/lib/salix_agent/tools/cxo_task_search.ex)): only a `"cxo"` Group whose flag is `true` has or runs them, and only for a Group with a target row of its tenant; a row left while the flag is false, or the flag without the row, gives nothing. Each call reads the flag and the rows again, and the tools refuse a turn with a request that is not from a current supervisor of the `"cxo"` Group, as `group.*` does, who is also an Organization owner now: in the Group's `inbound_whitelist.members`, which on a `"cxo"` Group only the [owner sync](#inbound-whitelist) writes. A supervisor who lost the `owner` role or left the Organization, and a schedule or Loop they made, is refused at the next call, though the hand-set Supervisors list still names them. The same owner rule holds for every supervisor tool of a `"cxo"` Group (`GroupSearch.admit_supervisor!/2`), so `group.*` under a plain search grant of the `"cxo"` Swarm and `dreaming.*` follow it too. The exception is a round of the `cxo` Group's Dreaming Worker in a started [Dreaming run](#dreaming-schedule-and-run)'s Task, where CFT checks the run owner's role itself: there CFT admits `cxo.list_tasks` inside the run's window and `cxo.read_task`, within the run's read budget (`SalixAgent.Ports.CxoDreaming.authorize_read/1`). The plain cross-Swarm search (`search_group_ids`, `GroupConversationSearch`) does not change.
  - **One query per tenant**: the Task-search projection ([ConversationSearch](../../systems/apps/salix_store/lib/salix_store/conversation_search.ex) `search_cxo_targets/3`, `cxo_window/4`) joins the tenant's target rows in one SQL statement, with the reader's 250 ms statement timeout and bounded `LIMIT`s. Search reads each target on the Group-leading indexes of `conversation_search_documents` (the `short_grams` GIN index and the Message-time B-tree `conversation_search_documents_group_message_time_idx`); a target with no visible Message costs one index probe. The time-window listing reads the tenant-leading Message-time B-tree (the tenant body of `agent_group_id`, `split_part(agent_group_id, '_', 2)`, so no new column and no backfill). The number of statements does not change with the number of targets. Search ranks hits across the tenant (title hits first, then newest), not per Group. Without a ready projection the tools fail; they do not fall back to a per-Group scan.
  - **No retroactive reading**: a Message hit needs a Message created at or after the target's `visible_from`. A title hit needs a Task created at or after it (`task_created_at` on the projection state, from the Task's `created_at`); the title of an older Task is left out of hits, reads and listings. A state written before the release that added `task_created_at` gives no title hit until its next projection write: its Task is older than any `visible_from`. A read (`cxo.read_task`) checks the flag and the target again and drops each Message created before `visible_from`, also in the window around a newer hit; a Message without a creation time is dropped.
  - **Origin**: a Task of a `privacy` chat (`Conversations.privacy_task?/1`), a [cross-Swarm ask](#cross-swarm-ask)'s Task (`Conversations.cross_swarm_ask_task?/1`) or a Collaborative Task is never returned. A Task made from a private chat (a Router `user_chat`, a `p2p` or `D*` chat), or created from one, is returned only for a `team_workspace` target: Team Workspace Tasks are made that way. A `standard_swarm` target keeps the origin rules of `GroupConversationSearch` (`admissible_task/2`) until the people of a Swarm's private chats are told of the CXO global read. `GroupConversationSearch` itself does not change. Search, read and listing apply the same rules.
  - **Time-window listing** (`cxo.list_tasks`, `CxoTaskSearch.list_window/2`, for scheduled distillation): the Tasks of the targets with a visible Message created in `[since, until)`, at most 31 days, in `(group_id, conversation_id)` order, at most 100 per page, with a cursor bound to its window and a `hit_id` for each Task. The origin rules drop Tasks after the index page, so a page can hold fewer Tasks than its size while `next_cursor` is set. It counts only the Messages the projection still holds (a Task's latest 64).
- **IM mirror reader** ([CxoImMirrorSearch](../../systems/apps/salix_im/lib/salix_im/cxo_im_mirror_search.ex); agent tools `cxo.search_im_messages`, `cxo.read_im_context` in [Tools.CxoTaskSearch](../../systems/apps/salix_agent/lib/salix_agent/tools/cxo_task_search.ex)): the Feishu and Lark message mirrors (`FeishuMessageMirror`, `LarkMessageRecord`) of the bots of `standard_swarm` targets only. A `team_workspace` target gives no IM message. The gates are those of the Task index reader, except that a Dreaming run's Task gets no run exception here: only a supervisor's turn reads IM messages. Each call also reads the target Group again and refuses a `"privacy"` or `"cxo"` Group, whatever the rows say, and a read needs the hit's connect to be an active Feishu or Lark connect of that Group now. `GroupConversationSearch` does not change.
  - **One mirror query per provider**: the reader reads the tenant's target rows in one statement, then each target's connects (eight Groups at a time, under the 8 s search deadline). It sends every app of one provider in one ClickHouse query ([LarkSuite.Reader](../../systems/apps/salix_analytics/lib/salix_analytics/lark_suite/reader.ex) `search_group_chats/3`, `tenant_id = ? AND app_id IN (...)` on the `(tenant_id, app_id, chat_id, message_id)` sorting key), so a search sends at most one Feishu and one Lark query, whatever the number of targets. Feishu and Lark message ids are the same for every app of one provider tenant: a message is returned once, for the lowest `group_id` whose target admits it. The query reads the whole `(tenant_id, app_id)` range of the apps with `ILIKE`, as `group.search_conversations` does per app, under the ClickHouse read budgets of `ClickHouseRead`.
  - **No retroactive reading**: each app carries the earliest `visible_from` of the targets that connect it, and the query drops older rows. A row is then given only to a target whose own `visible_from` is at or before it. A read (`cxo.read_im_context`) asks for rows at or after the target's `visible_from` and drops older rows again, also in the window around a newer hit. A row without a creation time is dropped. A read with no visible row left is refused.
  - **Group chats only**: a chat is read only when one of its rows of the target apps has the chat type `group` or `topic_group` and none has another non-empty type. A chat with no such evidence (only history pages or bot sends) is left out. A department bot's private (`p2p`) chats are not read, by search or by a forged `hit_id`, until the people of those chats are told of the CXO global read; `CxoImMirrorSearch.admissible_chat_row?/1` and the chat-type condition of `search_group_chats/3` are the only places that open them.
  - The plain cross-Swarm search (`group.search_conversations`, `group.read_conversation`, [GroupConversationSearch](../../systems/apps/salix_im/lib/salix_im/group_conversation_search.ex)) reads its Feishu and Lark mirrors through the same query (`search_group_chats/3`, one app per query, no time floor), so it too finds and reads no chat that is not a proven group chat. A read of a chat with no such row is refused.

### Dreaming Skill proposal

A Dreaming Skill proposal is a Skill that the CXO proposes for some `standard` Agent Swarms of one Organization. It waits for an Organization owner's decision, sometimes for days ([DreamingSkillProposals](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/dreaming_skill_proposals.ex), [DreamingSkillProposal](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/dreaming_skill_proposal.ex)).

Reuse is insufficient. A Capability Request is one permission, OAuth, plugin or runtime-auth request of an Agent's Session, with its own expiry; it holds no Skill text, targets or delivery result. A Skill in the store is already visible to Agents, so a pending proposal cannot be one. The proposal is the only record of the decision, its targets and the result per target.

- **Identity and owner**: one `dreaming_skill_proposals` row (BFT PostgreSQL), owned by its Organization (deleted with it). `source_window_key` is optional and unique per Organization: a second proposal with the same key returns the first. A scheduled distillation that proposes Skills is a Task in the `cxo` Group; its schedule and windows are the [Dreaming schedule and run](#dreaming-schedule-and-run).
- **Fields**: `skill_name` (lowercase letters, digits and `-`, at most 64; also the Skill id), `skill_description`, `skill_body` (Markdown without frontmatter, at most 50,000 bytes), `target_project_ids` (1 to 20), `evidence_refs`, `delivery_results`, the deciders and times. Salix builds the `SKILL.md` frontmatter from the name and description only, so a proposal cannot set activation, roles or any other Skill field.
- **Evidence**: `evidence_refs` holds references only (keys `kind`, `id`, `ref`, `project_id`, `group_id`, `session_id`, `conversation_id`, `message_id`, `task_id`, `hit_id`, `score`, `occurred_at`). A string value is an id: 1 to 200 ASCII letters, digits and `._:@/-`, with no spaces. `occurred_at` is an ISO 8601 time or a Unix time, and `score` is a number. Free text, message text and conversation text are refused, and no card shows evidence.
- **Authority**: only an Organization `owner` creates, reads, approves, rejects or revokes, read live on each call (`FOR SHARE` on the membership row during a decision). Anyone else gets the non-member 404 and reads nothing. A refused write records a `denied` audit row. Audit rows name the proposal only and carry the `cxo` Project id when there is one, so the audit trail hides them from non-owners.
- **Targets**: active `standard` Projects of the Organization, checked on create. A `cxo`, `privacy`, archived or foreign Project is refused. A target that is no longer eligible at delivery gets `error` with reason `target_not_eligible`.
- **Lifecycle**: `pending` to `approved` or `rejected`; `approved` to `revoked`. A pending proposal is in no Group, so no Agent sees it. The same decision again changes nothing (an approve retries undelivered targets, a revoke retries failed removals); any other decision on a decided proposal is refused (`invalid_state`).
- **Delivery**: for each target, while holding the proposal row and only while it is `approved`, Salix publishes a read-only Group skill with `source: "cxo_dreaming"` and the `proposal_id` ([SkillCatalog.publish_cxo_dreaming/2](../../systems/apps/salix_agent/lib/salix_agent/skill_catalog.ex), [SkillStore](../../systems/apps/salix_agent/lib/salix_agent/skill_store.ex)). Salix takes the Tenant from the target's Group id (`SalixStore.Ids`); a `tenant_id` from CFT that names another Tenant writes nothing. The store never replaces or hides another skill at publish time: when, at publish time, the Group has a skill of the same id or name that this proposal did not publish, or a layer below it that its sessions see has one (built-ins, global, the Tenant's skills, plugin skills included), the target is `skipped_conflict` and that skill stays as it is. A skill added to a lower layer later is not checked again. Approving writes a `deliver_dreaming_skill` outbox row in the same transaction. An API approve delivers at once and the row finds nothing left; a card press only moves the proposal and answers the platform at once, and the reconciler delivers from the row (`deliver_from_outbox/1`, the same per-target lock and `approved` check, so a revoke that commits first stops it), then changes the cards to show the result. A target whose Salix write failed is retried by the row (5 s doubling to 5 min) up to 5 tries in all, and again by the next approve. Agent tools (`skill.delete`, file writes, upserts) and the Skills page delete refuse the skill. Results per target: `distributed`, `skipped_conflict`, `revoked` or `error`.
- **Revoke**: removes from each target, except `skipped_conflict` ones, only the Group skill whose `source` is `cxo_dreaming` and whose `proposal_id` is this proposal's. A commit drops the session skill cache (`SkillProjection.invalidate_cache/0`), so the next round of the Swarm's Agents does not see it.
- **Approval cards**: when the Organization has an active `cxo` Project, each owner whose email names an open_id on a Feishu or Lark connect of its Group, and whose key is in that Group's inbound whitelist, gets a card in their private chat with the bot (at most 10): the Skill name, description and text (the first 1,500 characters; CFT sends the limit with the card view as `body_limit`, and the card shows no text without it), and the target Swarm names, all as plain text with no link that renders ([DreamingSkillCards](../../systems/apps/salix_im/lib/salix_im/dreaming_skill_cards.ex)). The recipients (`card_recipients`) are stored before any card goes out; the sent cards (`card_messages`) are added after, best effort. A press goes through `SalixIM.Ports.DreamingSkillProposals` to `decide_from_card/1`. It decides only when the connect belongs to the Organization's `cxo` Group, the operator open_id is a stored recipient on that connect (and, once the cards are stored, pressed the card sent to them), and that recipient's user is an owner now. It uses the same state machine as the API. An approved card says the Skill is being delivered until the outbox row has a result for every target. A Skill text longer than `body_limit` (1,500 characters) cannot be approved on a card: the card has no approve button, the press is refused too, and an owner approves it through the API after reading all of it. A card that fails to go out does not fail the create. The answer replaces the pressed card and the other cards change best effort. Nothing reaches a Router or an agent loop.
- **Dashboard API**: `GET/POST /dashboard/api/v1/orgs/:org/dreaming-skills`, `GET …/:id`, `POST …/:id/approve|reject|revoke`.
- **Agent tools**: `dreaming.propose_skill` and `dreaming.list_proposals` ([Tools.CxoDreaming](../../systems/apps/salix_agent/lib/salix_agent/tools/cxo_dreaming.ex)) exist only in a Group whose record says `project_kind: "cxo"`, read again on each call; a `standard` or `privacy` Group neither sees nor runs them. In a round of the Dreaming Worker in a started Dreaming run's Task the call acts as the run's owner with `source_window_key` `org_dreaming:<since>..<until>:<skill_name>`; in any other round, the Router's included, every request of the turn must be from a current supervisor of the `cxo` Group, and the supervisors must resolve to one live owner on their connect. `evidence_refs` from the tools takes only `conversation_id`, `group_id` and `message_id` values that are valid Salix ids, and `occurred_at` times. A proposal from a tool is `pending` like any other.

### Dreaming schedule and run

An Organization's offline Dreaming schedule starts, once per period, a distillation Task in its `cxo` Agent Swarm that reads one time window through the CXO global read and proposes Skills ([DreamingDistillation](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/dreaming_distillation.ex), [DreamingSchedule](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/dreaming_schedule.ex), [DreamingRun](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/dreaming_run.ex), [Worker](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/dreaming_distillation/worker.ex)).

Reuse is insufficient. A Salix Schedule fires as its creator's principal and reads no CFT membership before it fires, so it cannot check that the owner it runs as is still an owner, or the CXO global read, before anything is read; it also keeps no window cursor. A Daily brief run is a written brief of one Swarm. The Task holds the work and its messages; the run row only says which window it covers, as whom, and what it may still read.

- **Schedule** (`dreaming_schedules`, one row per Organization, deleted with it): `enabled` (default `false`), `period` (`daily` or `weekly`), `owner_user_id` (the owner who turned it on, whom it runs as), `last_window_until_at` (the cursor), `next_run_at`, `paused_reason`. Only a live `owner` reads it, turns it on or off, changes the period or starts one window now; anyone else gets the non-member 404 and a `denied` audit row. Turning it on needs an active `cxo` Project and the CXO global read on, and sets the cursor to that time, so the time it was off is not distilled.
- **Run** (`dreaming_runs`, owned by its Organization): one per window `[window_since, window_until)`, whole seconds, unique per Organization. `status`: `claimed`, `started` (the Task exists, `conversation_id`), `skipped` (a live check refused it before anything was read; `reason`) or `failed` (the Task create failed; a scheduled window claims the same run again after 5 minutes, and a `claimed` run older than 10 minutes too). `read_calls` (at most 60) and `proposals` (at most 5 new proposals) count what the Task did; its authority ends at `expires_at`, 2 hours after it started, or at once when a live check fails.
- **Window**: `since` is the cursor, never earlier than `cxo_global_read_enabled_at` (no retroactive reading); without a cursor (a manual window of a schedule never turned on) it is one period before now. A scheduled window is one period long and starts once it has ended; a manual one ends now at the latest. The cursor moves only forward and only when a Task was made.
- **Live checks** (each scheduled or manual window, under the schedule row lock and `FOR SHARE` on the organization and membership rows): the Organization is active, its `cxo` Project is active, the CXO global read is on, and the owner it runs as is an active `owner`. When one fails, a scheduled window is `skipped`, the schedule turns itself off with `paused_reason`, and a `dreaming_run.skipped` audit row is written; no Task is made, so nothing is read. A manual window answers the refusal.
- **Task**: created in the `cxo` Group with its Router as delegator (`SalixIM.TaskPlacement.create_cxo_dreaming_task_conversation/4`, `client_request_id` `cxo-dreaming:<run id>`, so a retry makes no second Task), after the Organization's Teams billing check. It runs in the `cxo` Group, so it is billed to the Organization and archived like any Task. The Router is its delegator in name only (`conversation_metadata.cxo_dreaming`, `Conversations.cxo_dreaming_task?/1`), as for a cross-Swarm ask's Task: its delegator participant takes no message and no status, the Router writes nothing into the Task but its opening, and it is told nothing when the Worker stops; the Task goes into review by itself once the Worker published a result (`TaskWorkerWatch.self_reviewing?/1`). So nothing the Worker read or wrote wakes the `cxo` Router. An owner reads the run's Task and its proposals directly.
- **Dreaming Worker**: the Task runs on the `cxo` Group's one Dreaming Worker, never on its Task agent: a hidden Worker with the fixed `purpose` `cxo_dreaming_worker`, made on first use with an id derived from the Group, left out of product lists and memory consultation, whose purpose, `disabled_tools`, `runtime_config` and `inspector_policy` cannot change ([CxoDreamingPolicy](../../systems/apps/salix_agent/lib/salix_agent/cxo_dreaming_policy.ex), `AgentControl`). Its rounds are fail-closed on one allowlist in the tool disclosure, the execution dispatch (`SessionToolDispatch`) and `RoundConfig`: `cxo.list_tasks`, `cxo.read_task`, `dreaming.propose_skill`, `dreaming.list_proposals`, `help`, the `tool_call.*` controls and `im_api.internal.send_message` (only into a Conversation it is in). No web tool, no write or delete of files, memory or skills, no message to another chat, no Task, Loop or schedule, no sandbox or station, no OAuth credential or MCP tool, and no `cxo` search of Tasks or IM messages. The Group's Task agent and Router keep their tools.
- **Run authority**: the run's turns carry no supervisor's request. Salix asks CFT for a run only in a round of the Dreaming Worker (role `worker`, purpose `cxo_dreaming_worker`), naming the run by the turn's sealed Task `conversation_id`; CFT admits the call only when that conversation is the run's Task and the live checks hold. Any other round, the `cxo` Router woken by that Task included, must come from a current supervisor. Nothing in a run approves or delivers a proposal.
- **Worker**: each minute, at most 5 due schedules in `next_run_at` order; about one Task create per enabled Organization per period.
- **Dashboard API**: `GET /dashboard/api/v1/orgs/:org/dreaming` (schedule and the latest 20 runs), `PUT …/dreaming` (`enabled`, `period`), `POST …/dreaming/runs` (one window now).

### Cross-Swarm ask

A cross-Swarm ask is one question that the Router of a `standard` Agent Swarm (the source, A) asks another `standard` Swarm of the same Organization (the target, B) for a person in one of A's chats, and B's answer to it ([CrossSwarmAsks](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/cross_swarm_asks.ex), [CrossSwarmAsk](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/cross_swarm_ask.ex)).

Reuse is insufficient. A [Swarm Task Request](#swarm-task-request) is a Comma user's request: its identity is a Comma account and a CFT member with a `bft_user_id`, it is billed to that member, and its report goes back to a Comma Workspace through the Swarm's Router. The person who asks A in a Feishu or Lark group often has no CFT account, B's Router must not take part, and the answer goes back to a chat of another Swarm. A Task alone holds no source, no requester, no approval and no delivery state.

- **Identity and owner**: one `cross_swarm_asks` row (BFT PostgreSQL), owned by its Organization and its two Projects (deleted with any of them). It records `source_project_id`, `target_project_id`, both Group ids, `source_requester_principal` (the asking person's sealed `provider_user|<connect_id>|<open_id>`), `source_reply_context` (the provider context of A's chat), `question` (at most 4,000 characters), `target_conversation_id` (B's Task), `draft_reply` (at most 20,000 characters), the decider and time, `card_recipients`, `card_messages`, `cards_sent_at`, `source_notified_at`, `source_notify_attempts` and `expires_at`. The requester and the chat come from the sealed origin of A's Router turn, never from the model, and are written once.
- **Eligibility**: A and B are active `standard` Projects of one active Organization, and `A != B`. A `cxo` or `privacy` Project is never a source or a target. Another Organization's Project, an unknown id, a restricted or an archived Project is refused with the same `target_unreachable`. B takes asks only while `projects.cross_swarm_ask_enabled` is on (off by default); off, an ask is `target_not_accepting` and makes no row, Task or card.
- **Who asks**: `swarm.list_askable_departments` and `swarm.ask_department` ([CrossSwarmAsk tool](../../systems/apps/salix_agent/lib/salix_agent/tools/cross_swarm_ask.ex)) are disclosed only to the Router of a `standard` CFT Group (made by CFT, no `project_kind`). Each call reads the Group again and checks that every asking input of the turn has a sealed origin that is a person's own provider message (`provider_user`). While A's inbound whitelist is on, each such person is in `inbound_whitelist.members` or `lead_principals`. A schedule, a Loop, a Task report, a product notice, a bot and a Worker ask nothing.
- **No loops**: B answers in a Task, never in a Router turn of a person, and a Worker is refused by the tool. The outcome reaches A's Router as a product notice that names no person. So an ask never leads to another ask, without a hop counter.
- **B's Task**: `SalixIM.TaskPlacement.create_cross_swarm_ask_task_conversation/4` makes a Task of B's Group with request identity `cross-swarm-ask:<ask_id>`, inside Salix, with the immutable `metadata.cross_swarm_ask` (`ask_id`, source ids). B's read-only ask Worker runs it, never B's Task agent: one hidden Agent per Group (`purpose` `cross_swarm_ask_worker`, made on first use) under [CrossSwarmAskPolicy](../../systems/apps/salix_agent/lib/salix_agent/cross_swarm_ask_policy.ex), a fail-closed allowlist in disclosure and dispatch. It may read files it can see (Group skills and `/org` included) and answer in a Task it is in; every web call (so nothing it read leaves in a URL or query before a lead sees the draft), write or delete (files, memory, skills), message to a chat, Task, Loop, schedule, sandbox, station, command, OAuth credential, MCP tool and `swarm.*` tool is refused, so nothing in A's question changes or sends anything of B before a lead sees the draft. Its purpose and the settings that widen tools are fixed. B's other Agents keep their tools. B's Router is its delegator in name only: it receives no message and no status, writes nothing into it, and is told nothing when its Worker stops. Nothing goes to B's Router Session. The Task keeps no Task-search projection (`ConversationSearchProjection`, as a privacy chat's Task), and no search finds or reads it: not B's own Agents, not another Group's `group.*` with a search grant on B, not the CXO global read, so A's question and an unapproved or rejected draft stay in the Task. The Task goes into review by itself once its Worker published a result ([CrossSwarmAskTask](../../systems/apps/salix_im/lib/salix_im/cross_swarm_ask_task.ex)), and its status publication sends only the Worker's last result to CFT. A never reads B's memory, files or chat mirrors. The Task is billed as any Task of B's Group in the same Organization.
- **Lifecycle**: `pending_execution` to `pending_approval`, `delivered` or `failed`; `pending_approval` to `delivered`, `rejected` or `failed`. At settlement B's current `cross_swarm_ask_reply_mode` decides: `lead_approval` (default) waits for a decision; `auto_reply` delivers at once. A Task without a result, or a B that turned asks off or is no longer eligible, fails the ask. Only the first settlement moves an ask; the Task and Group must be the ask's own.
- **Expiry**: a `pending_execution` ask expires 30 minutes after it is made, and a `pending_approval` ask 72 hours after the draft arrives (configurable). `CrossSwarmAsks.expire_due/0`, run on each drain of the BFT reconciler in bounded batches, fails it as `failed` with `failure_reason` `expired`, tells A's Router that no answer will come (without B's text), and changes the cards. A Task result, card press or API decision after `expires_at` expires the ask instead, even before the sweep ran.
- **Deciding**: a live lead of B (an explicit `admin` grant, `Memberships.project_grant/2`, of a current Organization member) or a live Organization owner decides, holding `FOR SHARE` on the membership rows and `FOR UPDATE` on the ask. The same decision again changes nothing; another is `invalid_state`.
- **Approval cards**: B's explicit leads whose email names an open_id in B's `lead_principals` on a Feishu or Lark connect of B (at most 10) get a card in their private chat with B's bot: A's name, the question (first 500 characters) and the draft (first 1,500 characters), as plain text ([CrossSwarmAskCards](../../systems/apps/salix_im/lib/salix_im/cross_swarm_ask_cards.ex)). The recipients are stored before any card goes out; a card that fails changes nothing else. When no lead can be asked on a card, both sides get a `cross_swarm_ask.approval_card_no_recipients` audit row, and a lead or owner can still decide through the API until the ask expires. A press decides only when the connect is B's, the operator is a stored recipient on that connect and pressed the card sent to them, and that user is a lead or owner now. A draft longer than 1,500 characters has no approve button on the card, and such a press is refused; it is approved through the API. The answer replaces the pressed card and the other cards change best effort. Feishu and Lark behave the same, on the request URL and the long connection.
- **Delivery**: the outbox op `cross_swarm_ask_progress` (also run inline after a commit) does what the state owes once: it creates B's Task, sends the cards, or tells A's Router the outcome ([CrossSwarmAskReplies](../../systems/apps/salix_im/lib/salix_im/cross_swarm_ask_replies.ex)) as a `provider_system` input of A's chat with source id `cross-swarm-ask:<ask_id>`. A delivered ask carries B's answer, marked as that department's answer; a rejected or failed ask carries only that no answer will come, never B's text. After 12 failed tries (A's Group gone, for example) the ask stops trying and records `cross_swarm_ask.source_delivery_abandoned`.
- **Limits and audit**: at most 20 asks per hour from A to B, 60 per hour to B, and 10 per hour to B from one person (configurable), counted under a lock on B's Project row (`rate_limited`). Each step writes one audit row for A and one for B (`metadata.project_id`), naming the ask, both Projects and the status only. A refused ask is recorded for A only.
- **Risk of `auto_reply`**: B's answer then goes back with no person reading it. When A's inbound whitelist is off, anyone in A's chats can ask, so a lead should turn on `auto_reply` only for questions B may answer to anyone in A.
- **Dashboard API** (B's leads and owners; anyone else, and a `cxo` or `privacy` Swarm, gets `project_not_found`): `GET/PATCH /dashboard/api/v1/orgs/:org/projects/:project/cross-swarm-asks/settings` (`enabled`, `reply_mode`), `GET …/cross-swarm-asks`, `GET …/:id`, `POST …/:id/approve|reject`.

### Privacy chat binding

The `privacy` Agent Swarm of an Organization is its global privacy Feishu and Lark bot. Each chat the bot is in gets a Worker and a Task of its own, and the bot keeps no record of what it hears or says.

Reuse is insufficient. A Feishu or Lark thread binding names one thread of a Task that the Router made, and the Router still reads the rest of the chat. The Router Conversation holds the talk of every chat in one Session. A Collaborative Task needs a host and an isolated Group of its own. The privacy bot needs one Session per chat, with no Router input, in the Swarm's own Group.

- **Privacy chat binding**: a routing fact of one `(Group, connect, chat)` of a `privacy` Group (`ctl/privacy_cft_bindings/`), owned by [PrivacyCftRouter](../../systems/apps/salix_im/lib/salix_im/privacy_cft_router.ex) and stored by [SalixStore.PrivacyCftBindings](../../systems/apps/salix_store/lib/salix_store/privacy_cft_bindings.ex). It holds the chat's `external` flag, the Worker and Task IDs, a nonce from which those IDs follow, and the last active time. It holds no message content. Lifecycle: `provisioning`, then `active`, then `retiring` when the bot leaves the chat (`im.chat.member.bot.deleted_v1`, `im.chat.disbanded_v1`), when the bot is added to the chat again (`im.chat.member.bot.added_v1`: a leave event that never came; a membership event whose `create_time` is before the binding was made is a late or repeated delivery and changes nothing), when an internal group turns external, or when the binding is idle for seven days (`PrivacyCftRouter.sweep/2`, a bounded step after the last key it read, each time a binding is made; it keeps a binding that a message made active after it read the page). Retiring deletes the Task (a tombstone through `ConversationServer`), archives the Worker, deletes the Worker scope and then the binding. A later message of the same chat makes a new binding with a new Worker and a new Task. `external` is `false` only when Feishu or Lark says `external: false` for the group, or the sender of a private chat is of the app's own tenant. A failed read makes a new binding external. Each taken message of an internal group reads the group again: `external: true` retires the binding and makes an external one, and a failed read keeps the last answer.
- **Privacy chat Worker**: a hidden Agent with the immutable purpose `privacy_cft_worker`, made through [SalixIM.Ports.PrivacyCftWorkers](../../systems/apps/salix_im/lib/salix_im/ports/privacy_cft_workers.ex). Its scope (`ctl/privacy_cft_workers/<agent_id>`) names its one connect and chat, the `external` flag, and `chat_type` (`p2p` only for a binding of a private chat, else `group`). A scope written before it carried `chat_type` gets it from the binding on the chat's next message; until then, and whenever it is missing or unknown, the chat counts as not private. Product Agent lists, the activity stream and other Agents' Worker consultation leave it out.
- **Privacy chat Task**: an `agent_task` Conversation in the Swarm's Group, made by `SalixIM.TaskPlacement.create_privacy_task_conversation/4` and marked by `metadata.privacy_cft` (provider, connect, chat). It opens with context only. A message for the bot (any message of a private chat, or a group message that mentions the bot or replies to a message of the bot) enters it through the chat's provider Participant (`role_label` `feishu_chat` or `lark_chat`), with the platform message ID as its source ID. The Worker's answer goes to the chat through that Participant. The Group's Router is its delegator in name only: it gets no message and no status of it (`notification_filter` none), and no runtime notice. The Router writes nothing into it except its context-only opening. It is never put in the Task search projection (`ConversationSearch`), and Group Conversation search, cross-Swarm search (`GroupConversationSearch`) and the CXO global read (`CxoTaskSearch`) refuse it. It runs inside Salix on the Group's default Task model and is billed like any Task of the Swarm.
- **Inbound path**: [LarkSuiteInboundGate](../../systems/apps/salix_im/lib/salix_im/lark_suite_inbound_gate.ex) answers `{:privacy, category}` for a message or the bot leaving a chat of a `privacy` Group's connect, and admits no other event; the bot added to a chat goes the same way. [ProviderHTTP](../../systems/apps/salix_im/lib/salix_im/provider_http.ex) (Feishu) and [LarkInbound](../../systems/apps/salix_im/lib/salix_im/lark_inbound.ex) (Lark) hand that event to `PrivacyCftRouter` only, on the request URL and the long connection. Group talk not for the bot is answered as ignored and kept nowhere. The connect writes no message mirror row, no Lark message record (received or sent), no `ProviderObservations` chat or user, no receipt, no Lark thread mark or Feishu thread participation mark, and no triage batch. Its Operations diagnostics ([SalixIM.Diagnostics](../../systems/apps/salix_im/lib/salix_im/diagnostics.ex)) keep only connect-level fields (no chat, message, thread or event ID), and an ignored event of it, such as group talk not for the bot, writes no diagnostic. Long-connection catch-up (`SalixIM.LarkSocket.CatchUp`) reads no history of the connect, and the mirror backfill refuses it. The Feishu first-message smoke check refuses it (`router_not_configured`).
- **Tool policy**: [SalixAgent.PrivacyCftPolicy](../../systems/apps/salix_agent/lib/salix_agent/privacy_cft_policy.ex), put by `SalixAgent.RoundConfig` on every round of every Agent of a `privacy` Group, whatever its purpose. `internal`: the public web, a reply in its own Task, the person's own read-only sign-in in a private chat (`privacy_im.sign_in`, which no other Agent has, an `external` Worker included), `get_chat_history` of its own connect and chat only, in an internal private chat the person's own documents read-only (below), and read-only `/org` (`fs.read_file`, `fs.list_files`, `fs.stat_file`) with the Organization and Group skills. `external`: the same without `/org` and without the Organization and Group skills. `unbound` (any other Agent of the Group, or a Worker whose scope is missing): the public web only. No `/memory`, no Condensed Workspace, no other Worker's memory, no other conversations or chats, no stations, no Loops, no MCP. [OrganizationDriveMount](../../systems/apps/salix_agent/lib/salix_agent/organization_drive_mount.ex) refuses every `/org` write of a privacy round and every `/org` read of an `external` or `unbound` one.
- **Personal read-only sign-in**: a person in an internal private chat with the privacy bot (the Worker's scope and the chat's binding both `external: false`; an external or unknown chat is refused) signs in to Feishu or Lark for themselves through the Worker's tool `privacy_im.sign_in` ([PrivacySignIn](../../systems/apps/salix_agent/lib/salix_agent/tools/privacy_sign_in.ex), `action` `start` or `status`, no other argument). It is not a new entity: it is an ordinary OAuth connection and Group OAuth Binding. Who signs in is the person of the sealed origin of the call, a user of the Worker's own connect; the model names nobody, and no `oauth.*` tool is offered. The sign-in is a device code ([LarkDevice](../../systems/apps/salix_store/lib/salix_store/oauth/lark_device.ex)) with the privacy connect's own app (`app_source` kind `privacy_im_connect`, which its refresh also uses, never the tenant's app or the deployment default) and only `LarkDevice.privacy_readonly_scopes/1`: documents, comments, wiki, Drive, spreadsheets, Base and Minutes, read only. Only that person's own account can confirm it (`SalixWeb.OAuthFlow.poll_privacy_device/6`): a confirmation by another open_id is refused and nothing is kept. A token whose granted scopes name anything beyond the read-only ones (Feishu and Lark keep earlier grants to the same app) is refused the same way. The binding's alias (`<provider>-priv-<hash>`) and id follow from `(connect, open_id)` (`PrivacyCftBindings.sign_in_alias/3`), and its owner is that person. A sign-in begun and not finished is a pending record at `ctl/privacy_cft_sign_ins/<group>/<hash>` holding the device code; a new `start` replaces it, and a finish, refusal or expiry deletes it. [IMUserAccounts](../../systems/apps/salix_web/lib/salix/bindings/im_user_accounts.ex) reads a `privacy` Group's sign-ins only by that fixed id, never by listing the Group (nor does a refused token's note, `OAuthCredentials.note_response/6`), and gives a read only the sign-in of the person it acts for through the same connect; strict Swarm governance never applies to a `privacy` Group (`SalixAgent.SwarmGovernance.strict?/1`). An app that does not offer the device-code sign-in or those user scopes is refused with what an administrator turns on.
- **Personal document reads**: only a Worker whose scope says `chat_type` `p2p` and `external: false` (`PrivacyCftPolicy.personal_docs?/1`) sees and calls, through its own connect, the read-only operations of `LarkDevice.privacy_readonly_api_names/1`, the same for Feishu and Lark: `fetch_doc`, `list_doc_comments`, `list_wiki_spaces`, `list_wiki_nodes`, `get_base`, `list_base_fields`, `list_base_records`, `get_sheet`, `get_sheet_range`, `get_minute`, `list_minutes`, `search_docs` and `list_drive_files`. Each reads only with scopes of `privacy_readonly_scopes/1` (checked when `LarkDevice` compiles). No write, comment, access request, media download, chat, message, directory, meeting or calendar operation, and no `list_accounts`. A group chat, an external chat, and a scope without a known `chat_type` get none of them; the public web (`web.search`, `web.read_pages`) stays in every case. [SalixIM.Provider](../../systems/apps/salix_im/lib/salix_im/provider.ex) checks again before it runs one, for any Agent of a `privacy` Group, whatever its tool policy says: the Worker's scope names the connect, the scope and the chat's binding both say `p2p` and `external: false`, the operation is in `OperationRegistry.privacy_readonly_api_names/1`, and the person the call acts for has their own active sign-in (read by its fixed id, `IMUserAccounts`). It then runs the operation on an in-memory member connect (`member_only`, never stored) that names that sign-in, so it acts only as that person whatever `account` the call names, and `LarkSuite.API` gives it no app token, app id or app key. A person without a sign-in, or whose sign-in expired or was revoked, gets an error that tells the Worker to call `privacy_im.sign_in` with `action` `start`; nothing is read as the bot. Every other Feishu or Lark operation of the Group's Agents is refused there, except `get_chat_history` of the Worker's own chat.
- **What is kept**: the privacy bot keeps no Group memory, no observation of the chats and no message mirror. What a Worker reads (a document, a table, Minutes, a search result, a web page) is a tool result of its Task Session: it stays in that chat's Task until the binding retires (after seven idle days at most, or when the bot leaves the chat), and it is archived, encrypted, like every tool result (below). The guarantee is not that nothing read is kept.
- **Not changed**: every LLM request and response, tool call (refused ones too), tool result, inbound delivery and visible reply of these Agents is archived at its seam like any Agent's (`SalixAnalytics.EventArchive`), with the Worker's identity. The guarantee is that the business side (people, Agents, the CFT console) cannot search or read the chats, not that nothing is archived. A department bot in the same chat is another app on another connect: its own mirror, records and Router are outside this guarantee.
- **Platform limits**: the history read returns top-level messages only, so replies inside a topic (thread) of a group are not read. Feishu refuses the bot's history read of some external groups. A message sent while the long connection is down is lost: there is no catch-up.

### Task Panel Dismissal

The chat Task panel docks the Tasks a chat created. A running Task always shows.
A done, cancelled, or archived Task leaves the panel without a dismissal, and shows again when it runs again.
A User clears one that waits for review or input, or that failed, with Dismiss, or with Reveal in Chat. The dismissal records the run that the User acknowledged: the Task's `run_started_at`, or 0 for a Task from before Salix kept it.
Salix sets `run_started_at` on the Conversation when a Task's status becomes `active`, at creation or later. It is a value, not another entity.
Every device hides the row until the Task's latest run started after the acknowledged one. A Task that runs again shows again, and no device has to see it run. A Router dismisses its own completed or cancelled non-Loop Task for the Task's `owner_user_id` through `im_api.internal.task.dismiss`; a Task without one owner is refused. A rename, a label, or a review acceptance starts no run, so it does not bring the row back.

Reuse is insufficient. Archive is shared Task lifecycle state for the whole Group, and this choice belongs to one User.
The client core's device-local marks are lost on another device, another profile, or a reinstall.
Task review acceptance changes Task status. A dismissal changes only what one User's panel shows.

- Identity: the User and the Task (`task_id`). The Task id is an opaque value. A dismissal reads no Task and grants nothing.
- Scope: one User, across Workspaces and devices.
- Owner: [Comma.TaskPanelDismissals](../../systems/apps/comma_core/lib/comma/task_panel_dismissals.ex), table `comma_task_panel_dismissals` in Comma PostgreSQL.
- Lifecycle: Dismiss creates the row or moves `dismissed_at` to now. The `revision` never moves back. The Task's next run ends its effect, and the row stays until it is among the oldest. Each User keeps the 300 most recently dismissed rows. User deletion removes the rows.
- Relationships: it references the User. It holds no Task, Workspace, or Message copy.

In Telegram, Clear on a failed, completed, or cancelled Task card makes the same dismissal for the bound owner, at the Task's current run. [TelegramTaskCards](../../systems/apps/comma_web/lib/comma_web/telegram_task_cards.ex) re-resolves the sender for each click, as it does for review acceptance. `/tasks` leaves out the owner's dismissed settled Tasks by the same rule. The Mini App stays read-only and its All tasks list still shows every Task.

`GET` and `POST` on `/v1/comma/me/task-panel-dismissals` need a full session. A write takes 1 to 300 `{task_id, revision}` pairs, with ids of at most 256 bytes. Each answer lists the User's rows, most recently dismissed first.

The [client core](../../clients/packages/core/src/task-panel-dismissals.ts) keeps a copy in the account database with the other marks, so the panel shows at once and works offline.
It reads the server's list when the panel's marks topic goes live, and again when the User comes back to the window, at most once per 30 seconds.
It sends each dismissal in the background. A dismissal made while a read is out is laid over its answer. A failed send is sent again on the next dismissal or read.
The first read of an account sends the dismissals that the device kept before the server kept them. Ones kept before dismissals recorded a run go at 0, never at the device's time, so no device clock hides a later run. The account remembers this handover only after the server takes them.

### Cloud browser resource of a Runtime Session

Browser Run reuses Runtime Session identity. The `(agent_id, session_id)` key owns one provider binding, not another Session or Conversation.
[BrowserBindings](../../systems/apps/salix_store/lib/salix_store/browser_bindings.ex) owns durable command admission and control state.
[Browser](../../systems/apps/salix_agent/lib/salix_agent/browser.ex) creates and closes the remote resource.
Cloudflare owns the live browser and inactivity expiry. Local driver processes own CDP connections only.
[BrowserStorage](../../systems/apps/salix_store/lib/salix_store/browser_storage.ex) owns encrypted cookies and first-party local storage under the existing `(tenant_id, group_id)` Group identity.
This is Group-owned credential data, not another profile identity or disposable projection. Router and Worker Runtime Sessions share it across Tasks.
Group admission permits one active browser until confirmed closure or bounded lost-create recovery. Driver loss, command inactivity, or lease expiry cannot transfer ownership.
Background saves do not claim command admission. Writes compare provider identity, pending state, and command/save times to reject stale results.
Creation restores saved storage before publishing readiness. A 1 MiB Group budget evicts least recently used cookies or whole origins.
Admission recovers known provider bindings, including the caller’s own, only after a scoped lookup confirms expiry. Lookup failure retains ownership.
Lost creates without a provider ID permit recovery after the configured idle timeout plus 60 seconds, under the row lock.
Recovery rejects changed bindings and fences late create results.
Self-open preserves live browsers/tabs and restores saved storage after confirmed expiry. Live browsers remain owned during task pauses and human handoff until provider expiry.
Passive streams/checkpoints cannot renew or restart the ten-minute idle driver. Explicit commands can.
An active human-control lease retains the driver until lease expiry. Pending handoff alone does not.
Idle expiry checks one binding, then rechecks at lease expiry while control remains active.
Close retains saved data. An authenticated human can clear it after provider deletion or from Settings when no browser is active.
Group deletion holds admission while cleanup runs. It removes saved storage and records the tombstone only after successful cleanup.
Same-identity provider migration retains storage. Group replacement requires an explicit retained-data decision, not an implicit profile merge.
The binding retains uncertainty across process loss and permits explicit close before reuse. Human disconnect never transfers control to the agent.
[BrowserSettings](../../systems/apps/salix_store/lib/salix_store/browser_settings.ex) extends provider-credential configuration with a global default and tenant override.
It does not create another tenant or credential identity. See [storage and recovery](../storage-search.md#browser-run-settings-and-runtime-resources).

## 5. Capabilities, integrations, and information authority

| Concept | Meaning and boundary |
| --- | --- |
| Capability Request | An existing durable permission, location, OAuth, plugin install, or runtime-auth request. Its owner stores expiry and the winning result; the Session separately owns execution and result publication. A request an Agent raises in a Comma Conversation records that Conversation (`surface_kind` `conversation`); Comma clients show it there as a request card, a projection of the request and not an entity ([routes](../../systems/apps/comma_web/lib/comma_web/agent_request_endpoints.ex), [card](../../clients/packages/app/src/components/chat/requests/AgentRequestCard.tsx)). An `oauth_authorization` request may carry `input`, what the person fills in on its card first: a `secret`, or a Workspace's own Lark or Feishu `app` (Comma cards and Workspace owners only). The value is never logged, kept with the request, or returned. A sandbox Worker's request has its card in the Task and its call waits for the answer. A CLI login in a sandbox (the station's `login` tool) shows the same card with provider `cli`, its `input` a device code, a page, or a code to paste back; a finished login's files are kept as the Task person's secret credential `cli-login-<program>` and restored on their next login, outside tool calls. |
| Tool / Provider Operation | An operation available to an Agent. An invocation is not a durable capability definition. |
| Skill | Instructions and resources projected into runtime files. Packaged built-ins belong to the running node. Stored user skills overlay them. Regular skills preload catalog entries. Miniskills use per-message selection. A Group skill with a control-plane `source` (`cxo_dreaming`) is read-only: no Agent tool or dashboard delete changes it, and only its own source removes it ([Dreaming Skill proposal](#dreaming-skill-proposal)). |
| Plugin Definition | A capability package with metadata and references. Referenced domains still own their resources. |
| Group Enablement | The Plugin enablement choice for a Group. This does not establish OAuth, MCP, or device readiness. |
| Plugin Installation | Comma's explicit installation evidence. It is separate from a default-enabled runtime capability. |
| IM Connect | A messaging integration connection and its provider context. It owns App-scoped Slack command aliases and synchronization state through [SlackCommands](../../systems/apps/salix_im/lib/salix_im/slack_commands.ex). A Group's single `voice` connect lists verified caller numbers and receives Router replies for every [Voice Call](#voice-call). A Group's single `signal` connect lists the Signal peers (people and Signal groups) bound to it on a [Signal Account](#signal-account). A Feishu or Lark connect keeps one stored copy of its app's Contacts data range ([Feishu](../../systems/apps/salix_im/lib/salix_im/provider/feishu/directory_snapshot.ex), [Lark](../../systems/apps/salix_im/lib/salix_im/provider/lark/directory_snapshot.ex)): a disposable projection of the provider's directory, not a person entity. A background sync after the connect is made or its app changes, and after a lookup finds the copy missing, unfinished or a day old, replaces its people wholesale once it has read the whole range. `*.lookup_users` and the Data policy person search match a name there first and walk the live directory on a miss. Retiring the connect deletes the copy. It is not the device Connector process. |
| IM chat presence | [SalixIM.ChatPresence](../../systems/apps/salix_im/lib/salix_im/chat_presence.ex) owns a disposable CFT reporting projection. The IM Connect owns installation and routing. The provider owns group membership. Existing chat observations lack complete membership snapshots. `im_chat_presence` keys one observation by Tenant, Connect, installation generation, and chat. `im_chat_presence_connects` holds one reconciliation lease and snapshot status per Connect. The [worker](../../systems/apps/salix_im/lib/salix_im/chat_presence/worker.ex) discovers and retires installations in bounded batches. It reconciles Slack, Feishu, Lark, and Signal daily and advances the next pass after a bot join. Completed passes replace stale observations and record the Connect configuration version. A failure or a version mismatch withdraws the exact count. QQ, Telegram, and WeCom contribute observations only. WeCom coverage counts groups active within the last 30 days. Operators can seed QQ and Telegram from their existing S3 observations with `mix salix.chat_presence.seed_observations`. The seed preserves newer live data and the original S3 records. Authorization reads live sources and never uses these tables. |

The [CFT dashboard coverage API](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/group_coverage.ex)
uses the same projection. An organization owner or admin sees all active Swarms.
A member's summary counts only Swarms with a grant. The chat list for a Swarm admin
includes only Swarms where that member has an admin grant. List rows omit provider
chat IDs. A Swarm filter limits the summary to that Swarm. Swarm names and overlaps
come from the authorized list scope.
A name appears only when a current, successful Slack snapshot identifies the
channel as public. A verified private-conversion event removes the name and
invalidates the snapshot and its lease. An older pass cannot restore the name
or certify an exact count. Other providers, private channels, and older snapshots
have no display name.

Production starts with `SALIX_GROUP_COVERAGE_DASHBOARD_NAMES_SINCE` unset.
While the variable is unset, reconciliation stores no dashboard names and the chat list hides names.
After every Salix node runs the new version, set the variable to the current UTC time in ISO 8601.
Use the same timestamp on every node. A name requires a successful reconciliation pass
that started at or after both that timestamp and the start of the 48-hour freshness window.
Clear the variable on every node before a rollback.
After a new upgrade, set a new UTC timestamp once every node runs the new version.

Overview summaries cache active installation coordinates per Tenant and Swarm for 30 seconds.
A single PostgreSQL query checks all visible Swarms' committed installation versions
before using cached coordinates. Connect changes that affect coverage advance these
versions. Provider cursor updates leave the versions alone. If a Connect write succeeds
in S3 but its PostgreSQL version update fails, overview counts can lag by up to 30 seconds.
The chat list and single-Swarm connection diagnostics always read active installations from S3.
Live and cold reads limit concurrency to 16. The overview returns null when the coverage read times out or fails.
Connection diagnostics use the same active installation generation and observation
window. Owners and organization admins can request a refresh once per organization
per 60 seconds. The audit log records the request outcome. Failed requests do not
start the cooldown. The refresh advances reconciliation for eligible connections.
Observation-only connections continue to record provider activity.

| OAuth Binding / MCP Connection | Authorization and service access relationships. Plugin enablement does not own their lifecycles. A connection an agent requests is personal: its `owner` names the person who asked, and `credential_env` resolves it only for work done for them. A Feishu or Lark connect's own reads as a signed-in person (documents, wiki, Drive, meetings, Minutes) list and resolve a personal Feishu or Lark sign-in only for a call that acts for its owner, so one person never reads as another ([IMUserAccounts](../../systems/apps/salix_web/lib/salix/bindings/im_user_accounts.ex), owner decision: zanwei, 2026-12-04); naming its alias does not get past this. The team calendar (the meeting preparation's calendar picker and the sync of the calendars a team picked, [LarkCalendarEnrollment](../../systems/apps/salix_web/lib/salix/bindings/lark_calendar_enrollment.ex)) lists and reads only as the app or a sign-in with no `owner`, never with a person's own sign-in from a chat (owner decision: Jimmfly and zanwei, 2026-12-04: no read without explicit authorization). Only the members' calendars (calendar scope `members`, reads marked `member_calendar`) read a person's own sign-in from a chat, each only for that person's own primary calendar, held in that person's own meeting calendar ([LarkCalendarSource](../../systems/apps/salix_web/lib/salix/bindings/lark_calendar_source.ex)), with no shared notice: a meeting found there is prepared by direct message to its current attendees. They never use a member's own sign-in (below). Under strict Swarm governance the lead's sign-in serves every read of the Swarm instead (below). A connection with no `owner` is the Group's (`shared: true`, plugin setup, and every connection made before owners). A connection is one of three kinds behind the same `credential_env` reference: a provider sign-in (a built-in adapter, or `custom.<key>`, a Workspace's own standard OAuth provider, with browser or device flow), a `secret` a person typed into Salix's form, or a remote MCP connection. An MCP whose calls run as the person who asked (Feishu Project, Meegle) keeps each person's device-flow sign-in as such a personal remote MCP connection, with a Group OAuth Binding whose id comes from the MCP binding and the person; the sign-ins go with the MCP binding. Such an MCP lists its tools without a credential, and enabling its plugin makes the binding. A call runs as the turn's sealed requester (a Comma user, or one connect's provider user) with only that person's token, in its own session. Without a usable sign-in the call returns a device-flow link and waits as an `account_link` request until sign-in, denial or expiry; then the Agent calls again. A refused refresh or a 401 ends only that person's sign-in. A turn with no person (schedule, Loop) is refused. |
| Principal | The identity that requests a read or effect. Schedule and Group API-key principals, inbound or voice, act with their creator's authority. A schedule or Loop records the person behind the activation that made it as its creator ([SalixAgent.Principal](../../systems/apps/salix_agent/lib/salix_agent/principal.ex)). A key an Agent mints is created as `system`, which holds no membership. An Agent cannot mint a voice key. |
| API Key / Provider Credential | Credentials for inbound authority or provider access. An Agent Group API Key has a `kind`: `inbound` (`salix_gk_`) opens the Router post-message API and Loop events, and `voice` (`salix_vk_`) opens only voice readiness and sessions. [GroupApiKeys](../../systems/apps/salix_web/lib/salix/control/group_api_keys.ex) owns both kinds. They are not product users, templates, or billing identities. |
| Mini App | A Workspace's sandboxed web application that a Coding Task builds and Comma clients run. See [Mini App](#mini-app). |
| Mini App Version | One immutable deploy of a Mini App: a frontend bundle, a source archive, and an optional backend script. |
| Mini App Link / Install | A Mini App's sharing token, and another Workspace's relationship to a shared Mini App with its capability grants. |

Owners and entry points:
[CapabilityRequests](../../systems/apps/salix_agent/lib/salix_agent/capability_requests.ex),
[Provider manuals](../../systems/apps/salix_im/lib/salix_im/provider/manuals.ex),
[SkillCatalog](../../systems/apps/salix_agent/lib/salix_agent/skill_catalog.ex),
[BuiltinSkills](../../systems/apps/salix_agent/lib/salix_agent/builtin_skills.ex),
[SkillProjection](../../systems/apps/salix_agent/lib/salix_agent/skill_projection.ex),
[Plugin control](../../systems/apps/salix_web/lib/salix/control/plugins.ex),
[Comma.Plugins](../../systems/apps/comma_core/lib/comma/plugins.ex),
[Installation records](../../systems/apps/comma_core/lib/comma/plugin_installations.ex),
[Principal](../../systems/apps/salix_agent/lib/salix_agent/principal.ex).
See [integration contracts](../tools-integrations.md), [messaging and voice contracts](../messaging-voice.md) and [identity contracts](../identity-security.md) for connection and credential owners.

Built-in Skill definitions and resources come only from the running release's skills directory.
The node caches their metadata and reads their files locally. It does not persist or reconcile built-ins.
The runtime projection overlays stored global imports, Tenant, Group, and Agent skills in their existing precedence order.
It ignores previously stored global entries with `origin: builtin`, without deleting their records or blobs.
Copying a built-in creates durable blobs and a user-owned skill. Copies remain available after the source leaves a later release.
Plugin visibility, write authorization, and user-skill ownership remain unchanged. Built-ins follow each node's image during a rolling deployment.

### X plugin credentials

The X plugin reuses Plugin Definition, Plugin Installation, and the Group-owned MCP binding. It adds no credential entity or billing identity.
BFT and Salix requests first use the Group's managed X OAuth Binding. Alias `x` takes priority. Otherwise, the Group must have exactly one X account.
Multiple accounts without alias `x` require an explicit choice. The existing OAuth owner refreshes expiring tokens.
Only confirmed absence selects the optional App-only Bearer Token in the MCP binding's `config_values.X_BEARER_TOKEN`.
Disabled, revoked, incomplete, or unreadable OAuth connections fail closed. They never select the App-only Token.
Public responses omit the token. Models receive tool schemas and results, not the credential. The server injects the token into X requests.
App-only credentials permit only named public reads. OAuth exposes the official MCP tools, including writes, within the granted account scopes.
Dispatch applies the App-only restriction with the credential resolved for that request. Cached discovery grants no write authority.
X OAuth binding creation, replacement, alias or enabled changes, and deletion trigger background MCP discovery refresh.
The worker reads 64 Group objects per page and refreshes one enabled X binding at a time. It skips Comma App-only bindings.
OAuth completion does not wait for MCP discovery. Until refresh completes, Agents retain the previous tool catalog. Failed refresh requires MCP reconnect.
X enforces OAuth scopes. Remote annotations do not grant App-only write access.
X bills the developer app that issued the selected credential. Tenant app overrides and platform defaults retain their existing scope.
Setup performs MCP initialization and discovery, not a paid content query. Connection success does not prove endpoint permissions or available credit.
An existing OAuth account needs no new login. Setup needs no device, subscription change, or X write operation.
BFT and Salix App-only Token updates retain OAuth priority. Removing that token keeps the MCP binding and OAuth account.
Uninstall deletes the declared MCP binding and its App-only Token. It preserves the independently authorized OAuth account and X app.
Installation and connection readiness remain separate facts. A later credential failure does not erase installation evidence.
BFT Agent Swarm admins connect, replace, and disconnect the same Group-owned credential from the swarm plugin page.
BFT checks project permissions before credential writes. Enabling the plugin remains separate from connecting its credential.

The client core owns plugin credential submission. A window owns the password field.
Tokens pass only through the transient install call and API request. Topics, notices, and SQLite contain no submitted token.
The existing session lease fences the request. Sign-out clears the open credential form.
Comma App supports only App-only Bearer Tokens for X. Its setup always asks for a token, even with an existing OAuth account.
Comma stores `config_values.X_AUTH_MODE = app_only` with that token in the existing MCP binding.
This credential selection prevents OAuth lookup and refresh for that binding. It is not a new credential identity.
Reads use the saved token. Writes remain blocked. Token removal retains the selection and cannot activate an unrelated OAuth account.
The selection alone does not count as a configured credential. Uninstall preserves the independent OAuth account.

X OAuth app setup reuses the tenant-owned OAuth Provider App and Group-owned OAuth Connection and Binding.
Organization admins save the Client ID and Client Secret. Swarm admins then authorize an X account on Connections.
The adapter uses PKCE S256, confidential-client authentication, token refresh, and revocation through the existing managed OAuth flow.
Default scopes are `tweet.read`, `tweet.write`, `users.read`, `media.write`, `follows.read`, `follows.write`, `dm.read`, `dm.write`, `bookmark.read`, `bookmark.write`, and `offline.access`.
Existing grants keep the access they have. Reconnect OAuth to grant writes, media uploads, follows, or Direct Messages. Saving an app grants no account access.
The MCP request resolves current credentials through `MCPCredentials`. It never stores OAuth tokens in MCP configuration or exposes them to models.
X credential lookup reads at most one 64-record Group page, then only records needed to find the alias. An incomplete lookup fails closed.
This is a request budget, not an account limit. Large Groups need an indexed lookup before this path can resolve later records.
Create app opens the X Developer Console. X documents no creation-page prefill contract, so BFT supplies copyable configuration values.
X's official xurl bridge owns a local credential store. Salix must retain tenant apps and Group bindings, so its adapter reuses Req and the existing HTTP integration fixture.

Owners: [plugin setup](../../systems/apps/salix_web/lib/salix/control/plugin_setup.ex),
[Comma installation](../../systems/apps/comma_web/lib/comma_web/plugin_connections.ex),
[BFT setup](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/plugins.ex),
[X OAuth](../../systems/apps/salix_store/lib/salix_store/oauth/adapters/x.ex),
[MCP definition](../../systems/apps/salix_mcp/lib/salix_mcp/builtins.ex),
[MCP dispatch](../../systems/apps/salix_mcp/lib/salix_mcp/gateway.ex).

### Mac apps plugin

The Mac apps (Calendar, Reminders, Contacts, Messages, Mail, Notes, Music, Maps, System Control, Vision) reuse Plugin Definition, Plugin Installation, the Group-owned MCP binding, Device and Connector. They add no entity.
The per-app switches are a preference of one Mac, held by Comma's Main, not a domain fact. A Plugin per app would need ten installations sharing one binding.

- Plugin: the system plugin `mac-apps`, which only Comma on a Mac lists. Its one connection has kind `device_client`: the installing member's own Mac connects it, not an OAuth grant.
- Binding: `mac`, `placement: device`, pinned to the device's own Connector runtime (`RuntimeIds.device_runtime_id(device_id, "connector", "default")`), with the value `owner_user_id`.
  Installing from another Mac or as another member moves the binding to that device and owner. Uninstall deletes it.
- Transport: the MCP definition's target `client:mac-apps` has transport `comma-client`. SalixMCP.Connection sends each JSON-RPC message with the Connector method `client_mcp`.
  The station forwards it to Main's client-control endpoint, which answers for the apps turned on. No port, URL or token on the device reaches Salix.
- Owner: SalixMCP.Provider runs a `client:` binding only for a turn whose requester (CommaWeb.MacAppsRequester: the person's own turn, or a Worker's turn on the first command of an ordinary one-shot Task created from that person's own Router message, SalixIM.TaskExecution.task_requester/1) owns the device the binding reaches, read from the device registry; `owner_user_id` only records who installed it. Turns without a person, later commands into a Task, schedule fires, Loop wakes, scheduled and Loop Tasks fail. An Agent's `mcp_manager` cannot create or change such a binding, and only this system definition may use the `comma-client` transport.
- Server: MacAppsHost, a Swift MCP server Main starts as its child, so macOS attributes permissions to Comma. A tool call never prompts; only the user's switch requests a permission, including macOS's question about capturing the screen without its window picker (turning Vision on takes one capture). A tool of an app turned off is not listed, and the Agent is told to ask the user to turn it on.
- Lifecycle of the switches: Main's file `<userData>/mac-apps/switches.json`, read on every MCP message and shared by every workspace connected on that Mac. A change installs the plugin again, which rediscovers the tools. Uninstall deletes the workspace's binding and leaves the switches.

Owners: [plugin setup](../../systems/apps/salix_web/lib/salix/control/plugin_setup.ex),
[Comma installation](../../systems/apps/comma_web/lib/comma_web/plugin_connections.ex),
[MCP transport](../../systems/apps/salix_mcp/lib/salix_mcp/connection.ex),
[owner check](../../systems/apps/salix_mcp/lib/salix_mcp/provider.ex),
[station forwarding](../../systems/station/src/connector/connector.ts),
[Main](../../clients/apps/electron/src/main/modules/mac-apps/index.ts),
[server](../../clients/apps/electron/native/macos/MacAppsHost/Sources/MacApps/MacAppsService.swift).

### Blender plugin

Blender on a member's computer reuses Plugin Definition, Plugin Installation, the Group-owned MCP binding, Device and Connector, as the Mac apps do. It adds no entity.
A connected Blender window and a render job are local state of Comma's Main on that computer, not domain facts.

- Plugin: the system plugin `blender`, listed only to Comma on macOS or Windows that sends the client capability `blender-plugin`. Its one connection has kind `device_client`. Binding `blender`, target `client:blender`, transport `comma-client`; the owner rule of the Mac apps applies to it unchanged.
- Bridge: a switch of that computer, held by Main in `<userData>/blender/switch.json` and shared by every workspace connected there. The first `initialize` from Salix (a workspace installed the plugin) turns it on unless the user already chose; the user's choice survives restarts. Uninstall deletes the workspace's binding and leaves the switch. On, Main writes Comma's bridge script into each Blender version's user `scripts/startup` folder, which Blender loads at start and on Reload Scripts without an add-on preference; Comma never writes Blender's preferences. Off removes only Comma's script and its bridge file, and every call answers `plugin_off`. A background Blender never connects. The script reads Main's loopback port and a per-run token from `<userData>/blender/bridge.json` (this OS user only) and runs each request on Blender's main thread; a request of a connection that has closed is dropped before it runs, and Python already running is not stopped.
- Blender apps: the Blenders in the usual places, plus the ones the user chose in Plugins (`apps.json`). `session op=open` and Plugins start one, with a new scene or a `.blend` file.
- Tools: `session`, `scene`, `execute`, `capture`, `render`, `job`. `execute` runs Python with the user's own permissions; an undo step brackets it, and undo does not revert files it wrote or anything it sent. `capture` draws the viewport's or the camera's view offscreen, so a covered window still gives the current scene. Pictures are JPEG, 1280 px on the long edge by default, below 4 MB.
- Render jobs: `render` saves a copy of the scene and renders it in a background Blender; Main owns each job in `<userData>/blender/jobs/<id>`. One `job` wait request holds at most 20 s. SalixMCP.Provider asks again within the same tool call while the job runs and the call's deadline leaves time, so a render's end reaches the model without waking it in between. A wait that runs out keeps the job running. A job Main was running when it restarted reads as `interrupted`.

Owners: [plugin](../../systems/apps/salix_web/lib/salix/control/plugins.ex),
[render wait](../../systems/apps/salix_mcp/lib/salix_mcp/provider.ex),
[Main](../../clients/apps/electron/src/main/modules/blender/index.ts),
[bridge script](../../clients/apps/electron/src/main/modules/blender/comma_bridge.py).

### Miniskill activation

A miniskill is an existing Skill with `activation: per-message` in SKILL.md frontmatter.
An absent activation field means `regular`. SkillStore retains the same identity, scope, files, owner, and lifecycle.
The dashboard can create this mode, and file edits can change it. Miniskills require a name and description. Their instruction bodies have no miniskill-specific size limit.
Plugin visibility and scope still determine eligibility. Supporting files keep their existing runtime paths.
Only regular skills contribute entries to the preloaded prompt catalog.
Built-in third-party service miniskills reference the regular `service-access` skill for shared access and purchase-safety steps.
`make test-resources` rejects a built-in catalog whose worst-case selection request exceeds the runtime limits.

For internal Sessions, MiniskillSelector evaluates newly materialized human inputs before Agent dispatch.
It uses the configured decision provider, fee authorization, admission budgets, and attributed archive seam.
The request contains the current message, up to six preceding user/assistant messages, and every eligible miniskill's name and description.
History uses retained Session messages in chronological order. Each input sees only messages before it, including earlier coalesced inputs.
Tool outputs, tool-call arguments, and archived-history reads are excluded.
Selected metadata retains agent-private provenance for subsequent agent actions.
One independent relevance question per candidate returns a probability. Candidates at or above 0.65 sort by probability, then Skill ID.
At most five skill metadata entries attach per input. This threshold is a tuning value, not a correctness guarantee.
The internal request profile allows 64 KiB; the public `decide` tool retains its eight-question, 12 KiB contract.
The catalog has a 48 KiB limit. Every message has a 2 KiB text limit, including the current message.
Oversized messages retain their beginning and end with an omission marker. Six preceding messages remain eligible regardless of their original size.
An oversized complete catalog produces no selection. No candidate subset substitutes for it.

Preparation uses the cached skill projection while live credentials and round configuration refresh.
Cold Sessions first join existing catalog prewarming. Selection currently completes before compaction and attachment preparation.
A one-second absolute deadline bounds selection and its final join. No retry or larger-model fallback extends it.
Coalesced inputs share this deadline. Selection reads no skill body.
The main model receives only each selected skill's ID, name, and description.
It decides whether to read that skill through the existing runtime file tools.
Timeout, provider errors, and saturation produce empty selections without dropping user input.

Accepted selections, including empty outcomes, join the existing Session activation checkpoint.
Provider computation can overlap this checkpoint. Deltas and results wait for durable success.
This value adds no decision entity. Retries reuse it; a crash before commit can repeat inference.
The same commit appends one no-wake runtime message (`miniskill_selection`) per input with selected skills. It holds only the selected metadata and stays in the transcript like other context-provider messages.
Later requests and compaction read it from history.
The provider request archive captures the stored message. Telemetry records bounded outcomes, wait, selected count, and bytes.
The Runtime Activity tab shows miniskill selection duration and its wall-clock share, with overlapping configuration time counted once.
Provider accuracy and latency require workload evaluation; fixture tests establish runtime behavior only.

Implementation: [selection](../../systems/apps/salix_agent/lib/salix_agent/miniskill_selector.ex),
[Skill projection](../../systems/apps/salix_agent/lib/salix_agent/skill_projection.ex),
[Session input query](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Query/Round.lean),
[provider rendering](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Request.lean).

### Slack command source receipts

[SlackCommandThread](../../systems/apps/salix_im/lib/salix_im/slack_command_thread.ex) owns a provider-ingress receipt for the existing IM Connect and Slack trigger.
It is not a Task, Conversation, Message, Participant, or independent work queue.
The existing event receipt records arrival, but cannot store a pending public write and its returned thread timestamp.
This receipt stores those facts without creating another task identity.
Its dedicated `ctl/im_slack_command_threads/<connect_id>/<trigger_hash>.json` prefix keeps it separate from Triage event receipts.

The receipt moves from `posting` to `posted` after Slack returns a timestamp and storage confirms it.
A provider rejection moves it to `rejected`, which permits a retry for the same trigger.
An unknown result remains `posting`. Do not delete it or repeat a potentially successful post.
A `posted` receipt remains available when Router admission fails. A retry reuses its timestamp and the existing Router source-message identity.
A new user invocation has a new trigger and is a new request.

The receipt stores a payload fingerprint, random attempt owner, state, creation time, and confirmed timestamp.
It stores no prompt, token, or response URL.
The fingerprint compares a retry with the first authenticated request. It prevents a trigger from redirecting another prompt or channel.
It is a consistency check, not a separate cryptographic authority. A mismatch rejects the retry.
The random owner identifies the CAS writer. It is not a renewable lease or permission to take over uncertain work.

Receipts have no automatic TTL or physical deletion job. Their count grows with distinct triggers, including rejected attempts.
This retention preserves duplicate suppression and uncertain-write evidence. It does not claim exactly-once delivery or automatic recovery.
Disabling a connect prevents use. Deleting a connect logically retires its receipts because authenticated ingress rejects the tombstoned connect.
Physical deletion is not part of that soft-delete operation.
Any future purge must preserve the connect tombstone, stop its writers, and use the exact per-connect prefix.
Do not purge receipts from an active connect as a retry mechanism.

Both `/newgpttask` and `/newclaudetask` use the same ingress layer.
The connected bot publishes `<@sender_id> : <@bot_user_id> original prompt` in the source channel before Router admission.
The two IDs are real Slack mentions. The adapter escapes control syntax in the prompt to prevent extra notifications.
The Router receives the unchanged prompt with its command-specific worker instruction.
No LLM selects a language or builds the source message.
Prompts that exceed 39,000 characters after escaping are rejected before publication.

The saved timestamp becomes trusted `thread_ts` and `message_ts`.
Existing reply obligations and automatic Task-card publication target that thread. Router guidance prohibits another root message.
Success returns an empty HTTP 200. Validation, publication, and deadline errors return private guidance.
Other unclassified admission failures retain retryable HTTP 503. A visible root can exist without an admitted Task.

The [HTTP ingress](../../systems/apps/salix_im/lib/salix_im/provider_http.ex) runs in a request-linked task with one 2.5-second deadline.
That deadline covers identity reads, Router checks, receipt CAS, publication, settlement, and admission.
On expiry, the HTTP process kills the local attempt. Remote writes can still complete, so the receipt remains in place.
The existing Slack Web API adapter handles transport and errors. A second SDK would duplicate that boundary.
Reference contracts: [slash commands](https://docs.slack.dev/interactivity/implementing-slash-commands/) and [chat.postMessage](https://docs.slack.dev/reference/methods/chat.postMessage/).
[HTTP regressions](../../systems/apps/salix_web/test/router_test.exs) cover duplicate callbacks, literal prompt rendering, and slow claim/settlement with late completion.
They do not prove a live Slack task-card-to-result flow.
The retained TLA+ inbox, lease, and Task delivery abstractions remain unchanged. No feature-level model claims this receipt protocol.

For unlocked plugins, Comma's installed result requires explicit enabled state and an installation record.
A system default or an installation record alone does not establish that result.
Installation, enablement, and live connection readiness remain distinct facts.

Comma iMessage uses an authorized User/Workspace-to-private-chat binding.
This is a product authorization relationship, not another Conversation or IM Connect identity.
[Comma.IMessageLinks](../../systems/apps/comma_core/lib/comma/imessage_links.ex) owns the binding and its temporary, ten-minute claim command.
The Workspace ID identifies the binding. A sender can bind to one Workspace.
The authenticated Workspace owner can replace, cancel, or disconnect it.
The stored connect ID references the Salix-owned IM Connect.
The per-relay cursor is receiver progress, not another message or delivery identity.
The binding has two transports: the Willow relay and Photon shared lines. The `transport` value on the binding and the attempt, and `runtime_mode` on the IM Connect, select the adapter.
A Photon binding reuses this relationship. It has the same Workspace identity, owner, lifecycle, and Router delivery, and a new transport alone does not justify a new entity.
A Photon attempt also names the handle that must send its code, the assigned line, and the Photon line assignment ID. The assignment is a provider seat that the binding references, not a product identity.
The Photon cursor row is receiver progress for one Photon project. It keeps the handled Message IDs of its overlap window.

A Workspace owner also connects WeChat, Telegram, iMessage or Signal from their Router chat (`channel.link`, [SalixAgent.Tools.ChannelLink](../../systems/apps/salix_agent/lib/salix_agent/tools/channel_link.ex); the Comma side is [CommaWeb.ChannelLinkTools](../../systems/apps/comma_web/lib/comma_web/channel_link_tools.ex)). No entity is added: the tool starts the same attempt Settings › Channels starts (a WeChat QR login, a Telegram OIDC attempt, an iMessage claim, a Signal claim), for the owner of the Group's Workspace only, from the message's server-sealed principal (a Comma user, or a chat user linked to the owner's account). The Router posts what the attempt needs (the QR code, the login link, the command to send), and the call stays open as a `channel_link` capability request until the attempt completes where it always did (the QR poll, the OIDC callback, the claim message), which ends every call waiting for that provider (`complete_channel_link/4`); an attempt that runs out ends the call as the request expires (the expiry sweep settles `channel_link` requests as it does `location` ones). A WeChat QR code is the payload WeChat gave, rendered to a PNG on the Comma side (as Settings renders it) and written into the Router's workspace by the tool, so the Router sends it as an image content block, never as text or a link. A WeChat attempt a Router started is polled by [CommaWeb.WeChatLinkWatch](../../systems/apps/comma_web/lib/comma_web/wechat_link_watch.ex) every 3 s while the request is open, since nothing else polls it without the Settings page; one process per attempt, not restarted. When that attempt ends without connecting (expired, cancelled in Settings, replaced by a newer attempt), only its own call fails (`fail_channel_link_request/4`); another Router call waiting for a newer attempt goes on. When WeChat asks for a verification code after the scan, the waiting call returns `verification_code_required` with the attempt, the Router asks the user, and a second `channel.link` call with `attempt_id` and `verify_code` submits it for the same attempt and waits again. Salix IM tells the product of a Signal binding through [SalixIM.Ports.ChannelLinks](../../systems/apps/salix_im/lib/salix_im/ports/channel_links.ex). X stays in Settings: it takes keys.

A Workspace owner also installs a plugin from their Router chat (`plugin.request_install`, [SalixAgent.Tools.PluginInstall](../../systems/apps/salix_agent/lib/salix_agent/tools/plugin_install.ex); the Comma side is [CommaWeb.PluginInstallTools](../../systems/apps/comma_web/lib/comma_web/plugin_install_tools.ex)). No entity is added: an installed plugin answers at once; otherwise the call stays open as a `plugin_install` capability request whose card in the Conversation installs the plugin as the Plugins page does (`plugin.install`: its authorization, key or scan). Any install of the plugin, by the card or the Plugins page, ends every call waiting for it ([Comma.Plugins](../../systems/apps/comma_core/lib/comma/plugins.ex) `install/4` calls `complete_plugin_install/3`), after the install's `PluginInstallAttempts` transaction commits; its result names the tool refs and MCP bindings the plugin unlocked. A decline on the card or the request's expiry (10 minutes, settled by the expiry sweep) ends it too. A Conversation shows one active card per plugin: another call while it is active answers `already_requested`. The Router knows what it can install from a runtime plugin catalog message ([SalixAgent.PluginCatalogContext](../../systems/apps/salix_agent/lib/salix_agent/plugin_catalog_context.ex)), where installed means installed in the Workspace (`Comma.PluginInstallations`), not only enabled in Salix; `mcp_manager.definition_create` refuses the official MCP URL of an uninstalled built-in plugin and names the plugin to install instead. Only the owner of the Group's Workspace, from the message's server-sealed principal, gets a card. A plugin with a `device_client` connection (the Mac apps, Blender) gets none: it is installed from Comma on that computer.

Comma WeChat reuses IM Connect for QR attempts and active connections.
[Comma.WeChatLinks](../../systems/apps/comma_core/lib/comma/wechat_links.ex) owns current and pending Workspace references.
[WeChatConnects](../../systems/apps/salix_im/lib/salix_im/wechat_connects.ex) owns the provider credential and attempt lifecycle.
The Workspace owner starts, cancels, replaces or disconnects this relationship.
A confirmed bot identity belongs to one active connect. A new attempt does not create a new product User.
[WeChatMessages](../../systems/apps/salix_im/lib/salix_im/wechat_messages.ex) projects observed provider messages for ID-only incoming quotes.
The existing IM Connect and peer scope the provider message ID. Completed ingress receipts avoid repeat staging; Router source-ID deduplication owns durable admission.
The IM Connect also owns its bounded pending polling batch and CAS revision through [ProviderConnects](../../systems/apps/salix_im/lib/salix_im/provider_connects.ex).
Pending inputs survive process exits. Each head completes after Router admission or a direct product-command reply; the last head advances the provider cursor. No separate inbox identity is added.
The polling lease reduces duplicate requests but does not authorize cursor advancement. Quote projections grant no send or read authority.
Successful authorized ingress and egress create immutable records of direct items, without nested quotes or context tokens.
Records are at most 64 KiB, read by exact key, and unavailable for quote resolution after seven days. This is logical expiry, not a storage deletion policy.
A new connect cannot read its predecessor's records. Missing records and expired provider media fail explicitly, without reconstructing absent content.
No canonical Message, Conversation or participant lifecycle is added.

### Voice Call

A Voice Call is one live call between a caller and a Group's Router. GPT-Live speaks with the caller through one carrier: Twilio or the `comma.voice.v1` API over WebSocket or HTTPS.
Reuse is insufficient: a call is not a Session, Conversation, Message or Participant. It is a live media transport with its own admission, deadline, drain and charge. The IM Connect only binds callers and receives Router replies.
Identity is the call ID (`vc_` and 26 base32 characters) that Salix mints at admission, together with the carrier and carrier call ID. Twilio supplies its `CallSid`. A WebSocket call uses its call ID. The carrier call ID keys the charge.
Scope is one Group. A phone call binds through a verified caller number of the Group's voice IM Connect. A WebSocket call binds through a voice agent API key of that Group.
[CallActor](../../systems/apps/salix_voice/lib/salix_voice/call_actor.ex) owns the call on the node that holds its media. `:pg` groups find it. At most one call per Group is live in the cluster.
The lifecycle is admitted, attached, live, ending and ended. A call ends on completion, a hang-up, a busy Group, its deadline, an attach timeout, a model or carrier error, key revocation or drain.
A call keeps no durable state. After it ends, only its charge, the canonical Messages from its delegations and start and end inputs, and its metrics remain. A call does not resume after node loss. The caller calls again.
Each delegation, one call-start input when the call is ready and one call-end input after it, enters the Router Conversation as provider input through `ConversationServer -> ConversationActor`. The Router answers through the `voice.*` Provider Operations.
The Group's voice IM Connect is the delivery connect and holds the `ProviderIdentity` number reservations. Revoking the voice agent API key ends its calls. The Group billing owner receives the charge.
The caller profile is a per-call projection, not an entity: [Profile](../../systems/apps/salix_voice/lib/salix_voice/profile.ex) decides it with Jev from recent Router session text before the model starts, and nothing stores it. See [voice profile](../messaging-voice.md#voice-profile).
Implementation: [SalixVoice](../../systems/apps/salix_voice/lib/salix_voice.ex),
[VoiceConnects](../../systems/apps/salix_im/lib/salix_im/voice_connects.ex),
[Provider.Voice](../../systems/apps/salix_im/lib/salix_im/provider/voice.ex),
[VoiceMetering](../../systems/apps/billing_core/lib/billing_core/voice_metering.ex).
The [HTTPS carrier](../../systems/apps/salix_web/lib/salix_web/voice_http.ex) reuses this CallActor and API-key carrier identity. Its random handle and owner-node hint locate a transient stream, authorize nothing, and disappear with it. They add no domain entity or billing identity.
A Team Workspace has no Voice Call: its voice routes answer 403 ([Team Workspaces run only in the cloud](#team-workspaces-run-only-in-the-cloud)).
See [voice contracts](../messaging-voice.md#voice-calls).

### Signal Account

A Signal Account is one Signal account that Comma registered as a primary device. It sends and receives Signal messages and calls for the Groups whose Signal IM Connects bind senders to it.
Reuse is insufficient: an IM Connect belongs to one Group, but one Signal Account serves many Groups. Its key and session state changes on almost every message and needs exactly one writer.
Identity is a Comma-chosen account ID (UUID). It maps to one Signal ACI and device ID, which are unique among stored accounts. Scope is the platform (the shared number) or one Organization (a tenant-configured number).
[Account.Server](../../systems/apps/salix_signal/lib/salix_signal/account/server.ex) owns the account. It runs on the `SalixCluster` ring owner of the account ID. It claims the account with a new owner epoch, and every write checks that epoch in the same transaction.
The lifecycle is registering, active, re-registering and retired. Only active accounts run. A revoked device credential moves the account to re-registering.
[Storage](../../systems/apps/salix_signal/lib/salix_signal/storage.ex) keeps the account record, pre-keys, sessions, remote identities, groups, sender keys, admitted envelopes and sent content in the `signal_*` tables, encrypted at rest. These rows are owned durable data. Their loss forces re-registration and a safety-number change for every contact.
An envelope is acknowledged only after its session advance and admission commit together. The Signal provider receives admitted messages at least once, behind a durable cursor. They enter the Router Conversation as provider input through `ConversationServer -> ConversationActor`.
Groups relate to an account only through their `signal` IM Connect. A binding names one peer (an ACI, or a Signal group) and the account it was claimed on. The `ProviderIdentity` reservation `signal:peer:<account>:<peer>` routes that peer to exactly one connect. A peer binds by sending a one-time claim code to the account. Unbound senders get no reply and reach no Router.
Which account a tenant's new claims use is a setting, not a relationship: the platform account, or the tenant's own account that overrides it. Existing bindings keep their account. A bound peer's call becomes a [Voice Call](#voice-call) through the Group's `voice` connect.
Implementation: [Accounts](../../systems/apps/salix_signal/lib/salix_signal/accounts.ex),
[Account](../../systems/apps/salix_signal/lib/salix_signal/account.ex),
[Messaging.Pipeline](../../systems/apps/salix_signal/lib/salix_signal/messaging/pipeline.ex),
[SignalConnects](../../systems/apps/salix_im/lib/salix_im/signal_connects.ex),
[Provider.Signal](../../systems/apps/salix_im/lib/salix_im/provider/signal.ex),
[IMHandler](../../systems/apps/salix_signal/lib/salix_signal/im_handler.ex),
[Settings](../../systems/apps/salix_signal/lib/salix_signal/settings.ex).
See [Signal contracts](../messaging-voice.md#signal).

### Feishu cloud documents

Feishu document access reuses IM Connect and Tool / Provider Operation.
It adds no document entity, credential, or stored projection. Each read is live; document content is not cached or indexed.
The `im_api.feishu.*doc*` operations use the connect's app and its `tenant_access_token`. A connect made by a scan owns its app's App Secret, as a Lark connect does; any other Feishu connect uses the tenant's Feishu app.
The bot can open a document only when the document is shared with a chat that includes the bot, shared with the app, or open by link inside the tenant.
`mcp.feishu.*` remains the per-user path. Routers and Workers hold every document operation. Workers also hold every Feishu read operation and no other messaging operation.
Task execution grants do not change.

Supported documents are Docx and Docx pages in a wiki. Spreadsheets, Base, legacy `/doc/` documents, and Lark international hosts fail before any provider request.
Content reads and edits use the `docs_ai/v1` API of the official Lark CLI. Content larger than 60 KB is staged in the Agent VFS.
Writes are never retried. An ambiguous provider result is an unknown outcome.
A new document without a parent stays in the app's space. The bot closes its link before it shares the document with `share_chat_id` or `share_user_id`.
If the link cannot be closed, the bot deletes the new document and reports the failure.
A media insert first creates an empty block. If the upload or the bind fails, the bot removes that block.
Inbound Feishu message text keeps rich-text link targets, so a shared document link reaches the Agent as a URL.

Lark meetings reuse IM Connect, Tool / Provider Operation, and the tenant-owned OAuth Provider App with Group-owned OAuth Connection and Binding.
They add no meeting entity, credential, or stored projection.
Each Lark person who signs in is one Binding of provider `lark` with its own alias, so a Group holds several accounts.
The Provider App is the bot's Lark app. Lark grants a refresh token with `offline_access`; the existing OAuth owner refreshes it and marks a refused grant for reauthorization.
`lark.search_docs`, `lark.list_drive_files` and `lark.search_meetings` run as the app and then as every active account, and `lark.get_meeting` and `lark.get_note` try them in that order, unless `account` names one (`app` for the app alone). Lark document, spreadsheet, Base, wiki and Minutes reads, and Lark document content writes, with `account` run as that person.
A Lark or Feishu video meeting the bot is invited to is one Meeting of provider `lark` or `feishu` and runtime source `lark_bot` (`SalixMeet.LarkBot`). It adds no entity: the platform holds the bot in the meeting, and the Meeting's leader reads its transcript and chat from the platform. A calendar meeting with a Feishu/Lark link that the Group's settings join is also one such Meeting: its provider is the settings' destination (Slack, Feishu or Lark), and `lark_bot` names the bot's own connect. A meeting the bot is in through an invitation and through the calendar stays one Meeting (an index by connect and meeting number).
Feishu meetings follow the same rules with provider `feishu` (`SalixIM.Provider.Feishu.Meetings`, `feishu.*` operations). Their Provider App is the organization's Feishu app.

BFT includes the document and Minutes scopes in the bot scope import. An existing app must import them again and publish a new version.

Feishu Minutes (妙记) use the same connect and roles; the permission type is `minutes`.
Feishu offers Minutes edits only to a user identity, so the bot reads details, AI artifacts, transcripts, and media, and searches recordings.
A transcript above 60 KB and the media file are staged in the Agent VFS. Media comes from a pre-signed HTTPS URL that receives no app token.
`feishu.request_minute_access` asks the owner for access and carries no content.
`feishu.request_doc_access` asks the owner of a document, spreadsheet, or Base for access as a signed-in person, never as the app, and the approval adds that person.
Its optional remark reaches the owner.

Document, spreadsheet, and Base reads, and document content writes (`update_doc`, `insert_doc_media`, and the comment writes), take `account` and then run as that signed-in person.
The order is: the app, then the account of the person who asked, then a new sign-in, then an access request as that person. A write as a person needs that person's agreement first.
A denied call returns the next step of that order. Creation, sharing, link settings, and deletion run as the app only. They and every other operation refuse `account`.
The default sign-in reads documents only. Table reads and document edits need user scopes that a sign-in asks for only on demand. The batch import offers them, and a default sign-in does not ask for them, so an app without them still lets people sign in.
A sign-in that names only these scopes asks for them on top of the default sign-in. Any other list replaces the defaults. A denied call names the scopes to ask for.

A Lark connect has the same document and Minutes operations as `im_api.lark.*`, with the same roles.
They use the Lark connect's own app credentials and Lark's own modules. A Lark connect accepts `larksuite.com` links; a Feishu link fails before any provider request.
See [Lark documents](../../systems/apps/salix_im/lib/salix_im/provider/lark/docs.ex) and [Lark Minutes](../../systems/apps/salix_im/lib/salix_im/provider/lark/minutes.ex).

[Document operations](../../systems/apps/salix_im/lib/salix_im/provider/feishu/docs.ex),
[Minutes operations](../../systems/apps/salix_im/lib/salix_im/provider/feishu/minutes.ex),
[worker operations](../../systems/apps/salix_im/lib/salix_im/provider.ex),
[tests](../../systems/apps/salix_im/test/feishu_docs_test.exs).

### Mini App

A user asks Comma to build an app. A Coding Task on an L4ES coding sandbox writes it in a GitHub repository and deploys it with the station tool `app_deploy`.
Comma clients (Mac and web) run the app in a sandboxed frame. The app has no origin, page or URL of its own.

Reuse is insufficient:
- A Salix Site is a public VFS directory of one Agent. It has no product owner, Workspace authorization, publication state or Version identity.
- A `dynamic_ui` widget is an immutable value of one Message. It has no backend, shared storage or lifecycle outside its Conversation.
- A Coding Task is the build work, not the app: one app has many Coding Tasks. Task Share discloses a transcript, not a running app.
- A GitHub repository holds source. It does not record what is live, sharing, grants or storage.
- A Plugin packages refs to tools, skills and MCP. It has no hosted artifact or Versions.

**Mini App**
- Identity: a row ID (UUID) and a random slug `[a-z0-9]{8}`. The slug is an internal name for scripts, not a hostname.
- Scope: one Comma Workspace and its current Group.
- Owner: [Comma.MiniApps](../../systems/apps/comma_core/lib/comma/mini_apps.ex), table `comma_mini_apps` in Comma PostgreSQL.
- Lifecycle: `active`, then `disabled` (by the owner, or by a platform takedown that the owner cannot undo), then `deleted`. Delete revokes the Link and removes Installs at once. The cleanup job then deletes the Cloudflare scripts, all objects under `miniapps/apps/<id>/` and the rows. It never deletes the GitHub repository.
- Fields: name, description, icon and ordered screenshots (from the selected Version bundle), repository, live Version, visibility (`private`, only its creating User; `workspace`, where an app the Router made starts; or `link`), creating User (for an app the Router made, the Comma User who sent the message the turn answered, from its server-sealed principal or a chat user's Provider User Link; none when it names none), owner Workspace grants and sealed owner secrets.
- A Workspace row cannot be deleted while it has apps. A Workspace deletion path must call `Comma.MiniApps.delete_workspace_apps/1` first.

**Mini App Version**
- Identity: `(app_id, number)`, with a monotonic number. A deploy key is unique per app, so a repeated station request makes one Version.
- Lifecycle: `uploading`, then `ready` or `failed`. A `ready` Version is immutable. A failed Version's objects are deleted after 7 days.
- Retention: the live Version, the last 20 Versions, and every Version an Install pins.
- Fields: manifest, commit SHA, bundle and source archive objects, icon, cover and screenshot objects (from the bundle), backend script name, bundle digest, build Task Conversation and deploy notes.
- The cover is a screenshot of the app's first screen that the Apps gallery shows. A deploy accepts at most 160 KiB and 1200 × 1200 pixels.
- Screenshots (at most six, each at most 2 MiB) show on the app's details page. Artwork is a Version value, not a separate entity: publication, pins and rollback select matching media.
- The digest is a client cache key and provenance, not a security check.

An iOS or Android execution is an in-memory client projection of a Mini App and its selected Version, not a new domain entity.
The native host retains its WebView and Core session per account, Workspace and app. Back hides the execution; Continue reuses it without reopening or approving cloud access again.
An explicit different Version or access path replaces that app's retained execution. Complete close, account or Workspace changes, and local uninstall or disable release it.
Memory pressure can release suspended executions. Process termination loses unsaved page state. WebKit, Android WebView and the OS control offscreen scheduling. This does not grant continuous OS background execution.
On iOS and Android, `files.pick` uses a host-owned photo or camera picker. The manifest must declare it. Each request requires explicit photo confirmation for the named Mini App.
The picker returns only confirmed JPEG or PNG bytes. It does not expose library identifiers, image metadata, or continuous camera access.
Suspension and close cancel pending photo requests. A foreground change also invalidates a confirmed photo result that still awaits Core authorization.
The request holds at most six images, 4 MiB per image and 8 MiB total. The iOS host limits imported files to 32 MiB. Both hosts limit image dimensions to 2048 pixels.
The iOS host also supports declared draft, clipboard, HTTPS link, Task proposal, app-folder Drive, identity, and notification capabilities.
The Core owns grants. Identity and app-folder access use existing once-per-app grants. Links and Task proposals require native confirmation each time.
The host fills the current draft without sending it. Suspension cancels pending host confirmations. Device storage and Mac Calendar stay unavailable.
Implementation: `clients/apps/apple/iOS/MiniApps/MiniAppSession.swift` and `clients/packages/core/src/miniapps.ts`.
App Store distribution of this bridge requires prior Apple permission under Review Guideline 4.7.2. A system permission prompt does not establish that permission.

**Mini App Link** has the Task Share token contract: one active link per app, a 32-byte random token, `active`, then `revoked`. Reset issues a new token.
The token lets a signed-in or guest Comma user run the app inside Comma. It is not public read authority.
Reset, revoke, or a change of visibility away from `link` also removes the Installs of other Workspaces.

Web and Mac executions keep an opaque iframe origin. Declared USB and Bluetooth capabilities delegate browser APIs through Permissions Policy.
The browser owns device grants at the top-level Comma origin. These grants can be reused by other apps with the same capability.
The SDK broker still owns per-app grants for microphone and other SDK effects. No frame hostname or separate app domain is required.

**Mini App Install** is a relationship of a viewer Workspace and a Mini App. It holds that Workspace's capability grants and follows `live` or pins one Version.

**Pairwise viewer ID**: an app sees an HMAC of (Comma User ID, app ID) under a server key. It is not a Comma User ID, and nothing stores it per viewer.

Builds are ordinary Coding Tasks with the Task value `mini_app {app_id}`. Placement accepts it only on a sandbox with the app's repository.
The deploy request is valid only from the Task's sandbox on its current Workload generation.
The Workspace Router manages shared and installed apps through the same product operations as the user API.
Its current Workspace binding and the owner's active membership supply authority. Member-private apps remain outside the shared Router's scope.
Publishing derives the build Task from the stored Version, accepts review, merges that commit and sets it live.
The [Router adapter](../../systems/apps/comma_web/lib/comma_web/mini_app_management.ex) adds no entity or lifecycle owner.

App storage `user` and `app` documents use the Site documents layout: one object per key with CAS, under the app's prefix.
Device storage is a client-core document per account, Workspace and app, like `dynamicUiState`.

Implementation: [owner](../../systems/apps/comma_core/lib/comma/mini_apps.ex),
[HTTP endpoints](../../systems/apps/comma_web/lib/comma_web/mini_app_endpoints.ex),
[Salix ports](../../systems/apps/comma_web/lib/comma_web/mini_app_port.ex),
[placement](../../systems/apps/salix_im/lib/salix_im/task_placement.ex),
[station deploy request](../../systems/apps/salix_web/lib/salix_web/station_tasks.ex),
[station tools](../../systems/station/src/tools/apps.ts),
[dispatch Worker](../../systems/cloudflare/miniapp-dispatch/src/app.ts),
[client core](../../clients/packages/core/src/miniapps.ts),
[runtime](../../clients/packages/chat-contract/src/mini-app/runtime.ts),
[tests](../../systems/apps/comma_web/test/mini_apps_test.exs).

## 6. Files and proactive work

| Concept | Meaning and boundary |
| --- | --- |
| Artifact / Attachment | A work result and its message delivery reference. File existence alone does not establish attachment delivery. |
| Agent Workspace / VFS | The Agent's file workspace. It is not Comma's authorization Workspace. |
| Comma Drive / Drive Binding | User file access and synchronization, plus the Group's authority to access a Drive. |
| Schedule / Schedule Run | A time-based definition and one occurrence of its execution. They have separate identities and lifecycle facts. A Background Loop's trigger is a value on the Loop, not a Schedule. A Router sees its own Schedules as a runtime list after they change ([SalixAgent.ScheduleContext](../../systems/apps/salix_agent/lib/salix_agent/schedule_context.ex)): a projection of the definitions, not another entity. A Schedule an agent makes in a chat records, once, its creator (`ifc_creator`) and the chat it was asked for in (`origin_chat`: provider, connect, chat and whether that chat is private; [SalixAgent.OriginChat](../../systems/apps/salix_agent/lib/salix_agent/origin_chat.ex)). These are values on the Schedule, not a new entity. The CFT Scheduled view reads them through [BridgeForTeams.WorkVisibility](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/work_visibility.ex): a Swarm admin reads every schedule; a member reads the organization's and their own, and of another person's private one (or one with no recorded chat) only whose it is. |
| Heartbeat | A periodic Agent-work schedule. It is not the Connector's connection heartbeat. |
| Background Loop | An Agent-owned eBPF program that spinfoam runs on the Agent's lease-holder node: the VFS path and hash of its compiled object, config, target Session, status, and checkpoint. It has no per-Loop capability grants: every Loop may call the closed host allowlist with its creator's authority. It has no occurrences (not a Schedule), no history (not a Runtime Session), and no visible collaboration facts (not a Task). Its declared trigger, limits, run count and end are values on the row. It can belong to one Task: `task_conversation_id`, set at creation and never changed, is a relationship value on the row, and a Task has at most one Loop. A Task's requested Loop is `pending` until the Task's Worker gives it its program, and `ended` keeps the row. See [Loop Tasks](#loop-tasks). Its incarnation is a fence value on the row, not another entity. A `script.run` program also runs in spinfoam but is a transient part of one tool call (no row, no incarnation, no checkpoint), not an entity. The CFT Scheduled view lists a Swarm's Loops with its schedules, as rows of the same shape under [BridgeForTeams.WorkVisibility](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/work_visibility.ex); a Loop records the chat it was asked in (`ifc.origin_chat`) beside its creator, and Swarm admins pause, resume or end it through the existing lifecycle. |
| Calendar Item / Occurrence | A calendar object and one concrete occurrence. A Calendar Task does not contain the full Agent Task. |
| Meeting / Meeting Task | Meeting work and its Task representation, including recording and results. Meeting and Runtime Session identities remain distinct. A Router `meeting.join` from a Comma user's message makes a Meeting with provider `comma` and a `comma_ref` (Conversation, message, sender, the Router that posts status); this is a source value, not another entity. |
| Personal Meeting Settings | Per-personal-Workspace configuration row (`comma_personal_meeting_settings`) controlling cloud Google Meet bot opt-in (`enabled`, default `false`), guest `bot_name`, `caption_language`, `calendar_autojoin_mode`, `prefer_local_when_desktop_active`, and `retain_audio`. |
| Recommendation Profile / Run / Snapshot | Member-scoped settings, one generation attempt, and the current Comma Center result within a Workspace. Runs write in the User's app language; a language change starts one run per Profile with enabled sources. A Snapshot's `origins` map carries server-collected source coordinates (`channel`, `author`, `authorAvatarRef`, `subject`, `relationship`, `occurredAt`) keyed by prompt ID, and its `briefs` map carries second-stage decision briefs (`understanding`, server-verified `deliveryMode`, and 1–3 `options` with `label`, `effect`, optional `draft`) keyed by prompt ID, suppressing native GitHub items proven terminal and passing live GitHub/Slack link state (restricted to managed sources recorded in the run's verified `member_subjects` and re-verified against those subjects before any mirror or provider read, via `ProactiveEvidence.linked/5` with `web: false` and `expected_subjects`) to second-stage authoring; both are Snapshot values with no independent identity or lifecycle. |
| Member Source Item | One normalized item that reaches a member through a connected source, with its current version. Collection writes it. Proactive attention reads arrivals and changes. Member Routine runs read current items. |

A person who asks a Router for a Schedule in Feishu, Lark or Slack gets a confirmation the platform writes from the stored Schedule: its title (`name`) and its next fire times with weekdays ([SalixAgent.Tools.ScheduleReceipt](../../systems/apps/salix_agent/lib/salix_agent/tools/schedule_receipt.ex)). It is a message, not another entity, and not the Router's answer to that person. A Schedule the Router makes for its own follow-up (`own_work`) gets none; a failed send keeps the Schedule.

A MeetingPlan gets its Task when it first has a trigger to run and keeps it after. A member's copy that does not prepare its meeting, or a meeting that is only joined, has none until it gains a trigger; ending such a plan closes no Task.
MeetingPlan Tasks end through the Conversation owner after terminal publication, before the existing activation handoff settles.
Meeting `done` maps to Task `completed`. Meeting `failed` and `cancelled` keep those Task statuses.
The activation retry also retries the Task status write. Exhausted terminal publication closes the Task before delivery failure settles.
Calendar cancellation closes the plan Task through the same owner command.
The command checks the plan reference and excludes preparation research Tasks. An ended or archived Task keeps its status and version.
The preparation deadline alone does not end the meeting Task. Research Tasks and desktop recording Tasks keep their separate lifecycles.

Implementation: [MeetingTaskCompletion](../../systems/apps/salix_meet/lib/salix_meet/meeting_task_completion.ex) and `ConversationServer.finish_meeting_plan/4`.

`Comma.PersonalMeetings.Settings` (`comma_personal_meeting_settings`) is a dedicated per-Workspace entity rather than fields on `Comma.Workspaces` or client-only settings: reusing `Comma.Workspaces` would couple workspace lifecycle rows to optimistic-locked bot preferences read on every Router/Telegram/Signal join, and client-only settings cannot gate backend joins or sync across Web, Desktop, Android, iOS, and external chat channels. Its identity is `(workspace_id)` (1:1 with a non-guest, non-team personal Workspace, scoped to the owning `user_id`), owned by `Comma.PersonalMeetings`. Lifecycle: defaults (`enabled: false`, `bot_name: nil`, `caption_language: "auto"`, `calendar_autojoin_mode: "off"`, `prefer_local_when_desktop_active: true`, `retain_audio: true`, `revision: 0`) are returned on read, the row is materialized on first update under optimistic locking (`revision`), and cascade-deleted with its Workspace. Relationships: read by `CommaWeb.PersonalMeetingPort.personal_settings/2` (which enforces Workspace kind and opt-in for `SalixMeet.CommaProvider` and Router prompt disclosure) and exposed via `/v1/comma/groups/:group_id/personal-meetings/settings`.

Implementation: [Settings](../../systems/apps/comma_core/lib/comma/personal_meetings/settings.ex), [PersonalMeetings](../../systems/apps/comma_core/lib/comma/personal_meetings.ex), and [PersonalMeetingPort](../../systems/apps/comma_web/lib/comma_web/personal_meeting_port.ex).

Owners and entry points:
[Attachments](../../systems/apps/comma_core/lib/comma/conversation_attachments.ex),
[AgentWorkspace](../../systems/apps/salix_agent/lib/salix_agent/agent_workspace.ex),
[Drive mapping](../../systems/apps/comma_core/lib/comma/synchronicity.ex),
[Schedules](../../systems/apps/salix_agent/lib/salix_agent/schedules.ex),
[Background Loops](../../systems/apps/salix_agent/lib/salix_agent/loops.ex),
[CalendarItem](../../systems/apps/salix_calendar/lib/salix_calendar/item.ex),
[MeetingState](../../systems/apps/salix_meet/lib/salix_meet/meeting_state.ex),
[MeetingTasks](../../systems/apps/comma_core/lib/comma/meeting_tasks.ex),
[PersonalMeetings](../../systems/apps/comma_core/lib/comma/personal_meetings.ex),
[Recommendations](../../systems/apps/comma_core/lib/comma/recommendations.ex).

An Attachment downloads at any size, streamed whole or in one byte range.
Its media URL ([`ConversationAttachments.presign/2`](../../systems/apps/comma_core/lib/comma/conversation_attachments.ex)) is the blob store's signed, expiring URL for the attachment's blob.
It has no row and no lifecycle of its own, so it is not an entity: the Session that mints it is authorized once, when it mints it.
Add to Context stores an Attachment as a composer upload (`/uploads/…` in the Router VFS) that points at the same blob.
That file is an ordinary upload with the upload's authorization, not a second identity for the Attachment.

For a user Message in a Task, the Conversation owner binds composer upload paths to blobs in the Group Router's VFS before acceptance.
The Message's `owner_uploads` value holds these references and their source Agent. Caller-supplied blob references cannot set this value.
Each Message binds at most 64 distinct uploads. An unavailable upload rejects the send. Accepted retries keep the original references.
Stations receive these files through `task.put` and `task.file`, then store them in the Session's uploads before delivery to the runtime.
This reuses Message and Attachment values and adds no identity or lifecycle.

A Task file is an Attachment of a visible Agent Message in a Task. The Task file index (`salix_task_files`) is a projection of these Attachments, not an entity.
Its key is the Group, the Task, the Message sequence and the block index. It holds no bytes and no blob ref, and a download reads the Message again.
The Conversation source transaction writes, retitles and deletes its rows. Reuse of the Conversation search projection was insufficient: that projection indexes visible text for relevance, not attachment blocks, and it is eventually consistent.
The Task panel, Drive's Task Files space, the command palette and the Router's `internal.list_task_files` read it.
See [Task files](../salix/conversation-owner-actor.md#task-files).
[Index](../../systems/apps/salix_im/lib/salix_im/task_files.ex),
[store](../../systems/apps/salix_store/lib/salix_store/task_files.ex),
[client](../../clients/packages/core/src/task-files.ts).

A Background Loop can own one secret webhook URL. The secret is a recoverable credential on the Loop row, not another identity.
The owning Agent enables, rotates, lists, or revokes it. Loop deletion removes it. Pause retains it but refuses delivery.
The [ingress](../../systems/apps/salix_web/lib/salix_web/loop_webhook.ex) accepts event data only and grants no additional tool authority.

A Background Loop can also own one Composio trigger binding. This is a relationship on the Loop, not another lifecycle entity.
The binding selects an existing provider trigger and connected account within the effective Composio settings scope.
The owning Agent changes or removes it. Pause retains it and skips events. Loop deletion removes it.
A provider trigger can serve several Loops and a pooled member source. It remains provider-owned until explicit group-authorized deletion.
The ingress signals a pooled source only with the trigger and account IDs, never the event data.
The existing Composio settings record owns the secret ingress URL. Its owner registers or rotates that URL through the settings API.
Changing provider credentials clears the URL credential.
The Loop owns a bounded map of pending event envelopes until guest ACK. This is accepted work within its existing lifecycle.
A receipt uses the existing event ID within that Loop. It has no independent owner or product lifecycle.
The Reconciler replays it across incarnations. Timeout retains it in a failed Loop. Explicit resume retries it, and Loop deletion discards it.
Implementation: [binding](../../systems/apps/salix_store/lib/salix_store/loops.ex),
[trigger tools](../../systems/apps/salix_agent/lib/salix_agent/tools/composio_triggers.ex),
[settings](../../systems/apps/salix_web/lib/salix/control/composio_settings.ex).

A Background Loop can also subscribe to one product event (`product_event` on the Loop row, set and removed with `loop.subscribe`). It is a relationship on the Loop, not another entity, and may coexist with a URL or a Composio trigger.
The known events are listed in `SalixAgent.Loops.product_events/0`; `meeting.completed` is the first.
A meeting that ends `done` with complete notes publishes it from its activation step (`SalixMeet.Ports.Events`), whether or not the Router handoff runs. Each active subscriber in the meeting's Group gets one event `meeting.completed:<meeting_id>`.
The payload holds product facts only: `meeting_id`, `provider`, `started_at`, `ended_at`, `duration_seconds`, `participant_count`, and scheduled times for calendar meetings. Meeting text never rides in the event: the Worker reads it with `meeting.get` as untrusted data.
A failed delivery fails the activation claim, and the claim's retry delivers again as a duplicate.
Implementation: [delivery](../../systems/apps/salix_agent/lib/salix_agent/loops.ex),
[publish point](../../systems/apps/salix_meet/lib/salix_meet/ports/events.ex).

A Background Loop can declare one trigger: `every_minutes`, or `cron` with an IANA `timezone`. It is a value on the Loop, not a Schedule.
`loop.create` takes it. Without a timezone it uses the timezone of the request that the round serves, else UTC. A Task's requested Loop takes the Task's cadence instead.
The program asks `loop.next_run` for the time of its next run, after the last run that it keeps in its checkpoint. The host computes it from the trigger and records it as `next_run_at`.
After missed windows, the answer is the latest missed one, so the Loop runs once. A next run at or after `ends_at` ends the Loop.
Nothing fires a Loop on time from outside: the program waits with `sf_event_next` until the time, so events still reach it. One wait returns after at most 24 hours.

A Loop that a Worker creates while it works a Task belongs to that Task. The Worker's Session serves one Task.
The round names the Task through a trusted source Message of that Task, through the Task's Loop that woke it, or through a Task Loop that its Session already runs.
A second Loop for the same Task is refused, whatever the status of the first. Router rounds and other rounds create Loops that belong to no Task.
The Loop tools of a Task round manage only that Task's Loop, and also Loops that the same Session created before Loops recorded their Task.
Every other round manages only the Agent's Loops that belong to no Task. A Loop outside this scope reads as not found.
The Task owner pauses the Loop with reason `task` while its Loop Task waits for a person. Only the Task owner resumes it: `loop.resume` refuses it.
Implementation: [Loop scope and Task operations](../../systems/apps/salix_agent/lib/salix_agent/loops.ex),
[cron receiver](../../systems/apps/salix_cluster/lib/salix_cluster/loop_triggers.ex),
[migration](../../systems/apps/salix_store/priv/repo/migrations/20261013120001_add_agent_loop_task.exs).

The Recommendation Profile retains GitHub, Linear, and Notion enabled choices while their sources are absent.
These three app-keyed booleans are member settings, not connections or credential authority.
The additive column starts empty and captures existing source choices on the first settings or discovery update.
The Profile owns their lifetime. Absent sources cannot authorize collection.
A settled Run keeps its generation counts, and the Profile keeps the published generation's copy.
These counts are measurement facts of the existing entities. They hold no source content and never cross the API.
The Profile's `relevance_mode` selects generic or member collection. New profiles start in member mode. Unset profiles also use member mode. Explicit generic choices remain unchanged. Each Run freezes that mode at allocation.
The internal mode setter supersedes active runs and clears the snapshot without changing refresh settings.
Discovery that only adds selected sources keeps the Snapshot valid for the new source revision while its replacement Run generates.
A removed, disabled, or rebound selected source clears the Snapshot.
[Member selection](../../systems/apps/comma_core/lib/comma/recommendation_member_selection.ex) derives bounded candidate IDs from admitted source facts.
These are transient projection references, not entities.
The member's Router judges these candidates in one [bounded model request](../../systems/apps/comma_web/lib/comma_web/recommendation_renderer.ex) with its own model.
The request runs without tools, a conversation turn, or a Router session.
It selects, ranks, and names each suggestion. A generic briefing uses one Worker request.
Member selection ranks suggestions across sources and keeps at most 18. A source has no quota. One connected mailbox is one source.
In rank order, a suggestion joins its source's card of up to four, else starts another card of that source with a numbered card ID.
A suggestion that would need a seventh card, or follows 18 kept suggestions, drops. The kept suggestions are the highest ranked that the cards hold.
Eligible matters compete for these slots, regardless of source, work or personal category.
An omitted matter is not evidence that it is resolved or irrelevant.
The server validates each returned row alone. A row that breaks its schema, names an unknown or repeated ID, or has undisplayable text drops.
A response that is not a selection, or whose rows all drop, rejects the generation. The valid previous snapshot remains.
This validation checks shape and source binding, not semantic faithfulness.
A failed generation logs its bounded failure reason. No source content is added to these diagnostics.
Record excerpts remain in the hover. The composer receives a first-person request for the objective, then the source URL.
Slack keeps its primary message, not a replacement neighbor.
Source-owned facts, references, and composer actions remain server projections. No decision entity or separate lifecycle is stored.
The Snapshot stores one structured prompt per selected reference: source ID, objective, source context, and localized context label.
Current clients do not show the label. Older clients print it above the quoted context in the composer.
Cards, summary links, and composer actions share that content through `promptId`. The client derives display strings during API decoding.
The client words the first-person request in the app language when it fills the composer.
The prompt map belongs to the existing Snapshot. It has no independent identity, lifecycle, or authorization authority.
Generation prepares the candidate projection once. Duplicate excerpts and empty fact maps are omitted from model input.
[Source context](../../systems/apps/comma_web/lib/comma_web/recommendation_source_context.ex) attaches bounded platform excerpts to retained candidate URLs.
This is a transient projection of the same authorized read, not a memory or preference entity.
It keeps record status, descriptions, and search neighbors without per-candidate network calls. Search neighbors are not a complete thread.
Each source has a separate 16 KiB context budget. It cannot reduce the 12 KB candidate budget.
Record links and provider IDs are outside the 12 KB candidate budget. Each source's record limit bounds them.
A cut that drops records reports the source as partially read. Mail candidates reach the Router without their links.
The Router judges actionable matters and material risks from that evidence, including both work and personal life.
Member mode limits relevance to the member, not to their job. Personal and social categories do not disqualify an actionable matter.
Consequences of inaction, deadlines, reversibility, and the member's relationship set priority.
Promotions, resolved matters, and chatter without an action remain excluded. Missing context does not prove completion.
Source reads use existing tool DependencyJobs. Crashes return source failures, and owner cancellation stops the read and releases admission.
The model request uses the existing LLM DependencyJob admission and the original run deadline.
It retains the judging Agent and Run identity through existing billing and encrypted archive seams.
Source evidence and Snapshot validation share [HTTP destination extraction](../../systems/apps/comma_core/lib/comma/recommendation_contract.ex).
A source field that starts with a URL can still contain prose. Whitespace separates its URLs from that prose.
Formatting quoted context must not create a different destination or break its source binding.
Each product adapter builds a source quote from the provider record at collection: title, author, status facts, and the words a person wrote with their format (plain, Markdown, HTML, Slack or mail text).
[One module](../../systems/apps/comma_web/lib/comma_web/recommendation_source_quote.ex) turns each format into quote markup: one line per source line, "• " list items, `<https://…|label>` links, Slack mentions, and `&lt;`, `&gt;` and `&amp;` for literal characters. Mail ends before the messages it quotes.
The Snapshot renders the quote in the member's language within 601 UTF-16 units. The client shows quote markup and does not guess source formats. A new product adds an adapter, not a client parser.

Comma-origin managed OAuth consent retains the authenticated owner's user and workspace IDs on the existing connection.
This provenance is private. HTTP parameters cannot supply it, and a group-visible binding does not imply it.
[RecommendationMemberIdentity](../../systems/apps/comma_web/lib/comma_web/recommendation_member_identity.ex) reads the live binding and connection for Linear, GitHub, Notion, and Slack.
It uses the Linear viewer, GitHub user, explicit Notion user owner, or Slack authorized user and team. Organization and bot IDs cannot identify the member.
This is a projection of the existing OAuth relationship, not a new identity entity or permission grant.
A legacy connection without this provenance is a system fault, not a member task: the run skips the source and logs `routine_source_identity_missing`. The one-time [member identity backfill](../../systems/apps/comma_web/lib/comma_web/member_identity_backfill.ex) stamps it when the Workspace has only ever had its owner as a member and the binding is in that Workspace's default group. Any other legacy connection still needs a reconnect.
[Member Source Consent](../../systems/apps/comma_core/lib/comma/member_source_consents.ex) is Comma's private relationship between a member and the Composio account they authorized.
Its key is Workspace, User, toolkit and connected account. A member can consent to several accounts of one toolkit, such as a work and a personal Gmail; each consented account is its own member source with its own items, identity check and collection state. A receipt keeps the provider identity it was checked against when Comma read it (`provider_subject`). A Routine profile reads at most 12 sources, native bindings and Composio accounts together, in name order; an account past the twelfth is not read. Verified installation completion or an owner's confirmed account choice adds that account's receipt, so every account the owner connects through Comma gets a receipt without a further choice; collection reads it within the source cap above. In a Workspace whose owner is its only member, every active account of a member toolkit (Gmail, Google Calendar, Google Drive, Outlook) in its default group is the owner's, also one the Router connected: during source discovery, [source adoption](../../systems/apps/comma_web/lib/comma_web/member_source_adoption.ex) gives each provider identity one receipt, on its newest active connection, and removes the receipt of an older active connection of that identity. It skips a bot or an account Comma cannot identify, and reads the provider only for an account without a stored identity. A shared Workspace adopts nothing. Installation completion retires the older connections of the same provider identity only, with their receipts; another account of the toolkit stays. In a shared Workspace, choosing an account in Plugins switches the toolkit to that account: its other receipts go, and Plugins offers only the accounts not consented yet. A sole owner has nothing to choose for the adopted toolkits: Plugins offers no account, and a confirmation only adds one.
It survives multi-step Google setup and the completion of an installation attempt. User or Workspace deletion removes it.
Its update timestamp fences renewed consent, even when the connected-account ID stays the same. Comma disconnect removes that account's receipt and its items; other accounts of the toolkit keep theirs.
A receipt does not prove external user identity, current connection status, or read permission. Readers must check these separately.
Neither Settings nor a source list can create a receipt. For an old Composio connection, the owner can confirm its exact account in Plugins after Comma reads the provider's own identity. The one-time member identity backfill also writes it when the Workspace has only ever had its owner as a member, the toolkit has exactly one active account, and the provider identity read accepts it as a personal account. With more than one account, the owner chooses one in Plugins; in a Workspace whose owner is its only member, source adoption reads each of them.
The confirmation attempt stores a generation, owner, account, provider identity, old receipt revision, and expiry in the existing Plugin Install Attempt. Comma checks these values again before it writes the receipt and queues source discovery. Cancellation, expiry, uninstall, or a later operation rejects the old attempt. An OAuth reconnection keeps the old account until the new connection completes. Completion then moves that receipt to the new account and retires only the account that the old receipt named. Other accounts of the toolkit, consented or not, remain.
An installation attempt cannot own this relationship because completion clears its provider state. A Plugin Installation does not exist during partial setup.
A Recommendation Profile cannot store it without creating default-UTC scheduling state before the first client read. The separate relationship avoids that side effect.
The collector has an internal member option for Linear and GitHub. For Linear, it pins the consented connection and reads the viewer's assigned, unfinished issues updated in 30 days.
It checks the returned viewer and organization, rejects changed connections, and retains the subject beside model data.
The candidate window is at most 40 issues updated in 30 days. It sorts admitted records by due date, priority, and stable ID before the byte bound.
The same request reads the member's Linear inbox. At most 10 unarchived issue and comment mentions from seven days lead the source, with the comment text as context.
GitHub verifies the live numeric user ID, then reads up to 40 assigned open issues/PRs and 20 requested reviews.
Review search uses the verified account's current login. It drops closed records and deduplicates the two sets.
It also searches open work updated in seven days that mentions that login, at most 10. The five newest read their comments and keep the latest one that names the member.
One GraphQL search reads up to 20 open pull requests that the login authored and updated in 30 days. Each keeps its draft flag, latest-commit check rollup, and review decision as context. A changed check or review result changes the pooled item.
It also reads the member's GitHub notifications from seven days, at most 20. Mention notifications stay with the mention search. Pull request, issue, and commit subjects link to their pages. Other subjects, such as a failed workflow run, link to the repository page that lists them.
One more GraphQL request reads the state and latest comment of the issue and pull request subjects of those notifications. The context then shows, for example, that the member's own pull request is merged and who commented last. An unreadable subject keeps the notification without them.
A record found by more than one request keeps its first relationship: requested review, mention, authored pull request, assignment, then notification.
All requests share the collector's existing per-source deadline. Subscription notifications (reason `subscribed`) do not establish work relevance.
Feishu and Lark read with the Workspace owner's own sign-in, made with the bot app that their scan created. The app's scan asks for the user scopes as well as the bot scopes.
The sign-in and the scan ask for the user scopes the Routine reads and those the connect's own reads and edits as a person need: the provider OAuth adapter's default and on-demand scopes ([LarkDevice](../../systems/apps/salix_store/lib/salix_store/oauth/lark_device.ex) `member_scopes/1`). The CFT permission import presets for an organization's app (`BridgeForTeams.FeishuScopes` combined, `BridgeForTeams.LarkScopes`) offer every one of them as a user scope. The bot scopes include read-only document scopes for documents people share with the bot. The scan's link stays short enough for a QR code.
Right after the scan, the same dialog shows a device code (RFC 8628) for the sign-in, as the official larksuite/cli does. No redirect URI is necessary.
Only the person whose scan made the app can confirm it: a sign-in whose `open_id` differs from the connect's owner is refused.
A Team Workspace's member signs in with the organization's own Feishu or Lark app when the organization has one. Reuse is sufficient: the app is the Organization's OAuth Provider App of that provider ([OrgOAuthApps](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/org_oauth_apps.ex)), kept as the org tenant's own provider app, which the Team Workspace shares. The bot-only [FeishuAppBindings](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/feishu_app_bindings.ex) are not used, and Lark has no such binding. The app counts only when the Workspace's tenant is its organization's tenant; otherwise the Workspace has none. With the app, the plugin installs without a scan and the dialog shows the device code at once. The sign-in source is `tenant_oauth_app` ([OAuthFlow](../../systems/apps/salix_web/lib/salix_web/oauth_flow.ex)): the tenant's own app (`OAuthApps.get_own/2`), never the deployment default. The grant refreshes with it. When the app's own directory (`contact/v3/users/batch_get_id` with the app's tenant token, scope `contact:user.id:readonly`, falling back to a Contacts directory walk matching `email` or `enterprise_email` when `batch_get_id` does not match) names a unique `open_id` for the member's verified Comma email, the device code begins and only that `open_id` may confirm it (a sign-in by another `open_id` is refused, and the registration seals the Workspace so only that Workspace can complete it). When the directory cannot confirm who the member is (no email on the Comma account, no matching directory account such as a phone-only directory with empty emails, or an unreadable directory), the sign-in falls back to an interactive Feishu or Lark browser OAuth authorization (Authorization Code + PKCE) against that same organization app (`tenant_oauth_app`), requiring the member to authenticate directly in Feishu or Lark. Without the organization's app, a Team Workspace that has its own bot signs in with the bot's app, as above. With neither, the sign-in fails closed with `<provider> organization app is not configured`; it never uses a default app or another organization's app. The grant is the same member-owned binding in the member's own Team Workspace Group as below. Personal Workspaces are unchanged. The organization's app must have the user scopes and `contact:user.id:readonly`, and a Feishu or Lark administrator must approve them.
The grant is the Group's `feishu` or `lark` OAuth Binding under its own alias (`feishu-member`, `lark-member`), so an Agent's own credential of the provider never replaces it. It carries the Comma member receipt and the member as owner: a `credential_env` resolves it only for work done for them. The connect's own reads as a signed-in person (documents, wiki, Drive, meetings, Minutes) list and resolve it only for a tool call that acts for its owner (owner decision: Jimmfly, 2026-11-13): the call's person is the binding's owner, or is the provider user who writes to that connect with the grant's `open_id`. For any other call, and for a call that acts for nobody, it does not exist ([IMUserAccounts](../../systems/apps/salix_web/lib/salix/bindings/im_user_accounts.ex)). Such reads keep their current labels. On that connect, the next step for a missing scope or sign-in is to reconnect the plugin in Comma, not a tenant admin or `oauth.request_authorization`. An MCP binding's `oauth_binding_refs` does not check owners yet, for any owned credential. It refreshes with that app (`app_source`), not a tenant provider app. Uninstalling the plugin deletes it with the bot and forgets its pooled items.
A Team Workspace Group with no stored Feishu or Lark connect of the provider, whose `<provider>-member` grant was made with the organization's app (`app_source` kind `tenant_oauth_app`), has a member connect: `feishu-member` or `lark-member`, with `member_only: true`. A grant made with a member's own scanned bot does not make one. It is a projection of that grant, not an entity and not stored: [Provider](../../systems/apps/salix_im/lib/salix_im/provider.ex) derives it for each discovery and each dispatch, for the Group's Router and Workers only. It is not in [ProviderConnects](../../systems/apps/salix_im/lib/salix_im/provider_connects.ex), so inbound, mirror backfill, calendar sync, meeting settings and Comma's bot checks do not see it. Its identity is the Group and the provider; its lifecycle is the grant's. It acts only as the member: the adapter refuses it an app token, app id or app-secret key ([API](../../systems/apps/salix_im/lib/salix_im/provider/lark_suite/api.ex)), every call runs with `account` set to the member, and the token resolves only for a call that acts for the grant's owner. It lists and runs only the document, wiki, table, Minutes, document search, cloud space, meeting and own-account operations, and the access request as the member (`OperationRegistry.member_api_names/1`). Chat, message, directory and document sharing or deletion operations stay out. A meeting activation, which grants only replies through a bot connect, does not admit it.
A sign-in that is not confirmed leaves the plugin installed. Plugins then shows the sign-in as not connected, and Connect asks again. An app made before the user scopes first gets a scan that updates it. A grant without a scope the sign-in asks for now shows as needing reauthorization, and still reads what its scopes allow until the owner reconnects.
The read checks the token's `open_id` against the grant. It reads messages from seven days that mention the member, the member's direct messages, and calendar invitations of the next three days that wait for an answer.
Group and direct messages are fetched in separate batches, so a scope the app lacks for one leaves the other readable. The newest message in each chat stands for that chat. The member's own messages are never candidates. Feishu and Lark are member-only sources: generic collection does not discover them.
Unsupported member sources fail instead of using generic data. The runtime selects this path for profiles in member mode.
Member Runs read this collection through [Member Source Items](#member-source-items), the only member read path. A Run collects first when the pool is too old for it.
Runs retain private source subjects with evidence. Publication checks current bindings and copies subjects to the Profile.
Every public envelope rechecks those bindings before exposing a member snapshot. Mode changes cannot expose a snapshot from the other mode.
These checks observe Comma's current consent and connection state, not instantaneous provider-side revocation. Provider errors still fail collection.
Successful empty member reads skip model generation and publish no recommendation cards. Failed reads retain the existing failure or partial-source warning contract.
Composio member discovery selects the receipt's exact account. A newer account cannot replace it without confirmation or a completed OAuth reconnection. Composio member reads check the exact account's group, toolkit, and active status, then resolve its provider self identity.
Identity and member reads call each provider's official versioned API through a proxy session pinned to that account. Composio keeps the credential.
No Composio tool slug, argument name, or reshaped response is part of these reads. No other path replaces a failed request.
Member reads request independent relationships concurrently. Every member request, including GitHub, Linear, and Notion requests, ends by the source deadline.
A relationship that fails or runs out of time drops only its own items and adds a partial-source warning.
Only a failed identity read, or a source with nothing readable, fails the source. Comment reads that return 403 or 404 contribute nothing without a warning.
Slack rejects bot identities. In a seven-day window it keeps up to 20 mentions from other senders.
It also keeps the latest one-to-one direct message in up to 10 conversations, and up to 10 threads with the member whose latest message is from someone else.
Slack managed reads use the consented user token and verify the live user and team against the OAuth subject.
The [shared Slack reader](../../systems/apps/comma_web/lib/comma_web/recommendation_slack_member_source.ex) retains the same relationships and request bounds.
Discovery lists only the managed Slack binding. A Composio Slack account is never a Routine source. The Profile retains the member's enabled choice. Slack link previews and watch reads use the same binding.
Old Composio accounts remain stored. Without an active managed binding, existing Composio sources still need their exact consent receipt.
Gmail uses the authenticated mailbox and reads inbox threads from seven days addressed to it, whether read or unread.
It reads the 15 most recent important threads and the 15 most recent threads, each thread once.
Important threads come first. Ordinary mail cannot displace them from the important read window or precede them within the byte budget.
Important threads alone can still exceed that budget. All retained threads share the separate context budget.
Provider importance and social labels do not exclude a thread. The Router judges whether its evidence needs action.
A message the member sent later in the same thread closes it. One item per thread remains. Promotional, spam, and trash labels are excluded.
Calendar uses the primary calendar and keeps the coming week's self-organized or self-attended events, excluding declined and cancelled events.
Drive requires verified ownership for recently changed files. It does not treat all visible or shared files as personal work.
It also reads open comments by others that name the member's address on the five most recently changed files. A file without comment access contributes none.
Composio publication/display fences use the local consent receipt, not a remote provider probe. External account changes are observed at collection or source reconciliation.
Notion member reads need no configuration. The retired `member_source_rules` column remains stored but unused.
Notion verifies the token's user owner. It queries at most five task databases, which have a people property and a Notion status property.
An open item names the member in a people property, has a status outside the Complete group, and was edited within 30 days. The property name reaches the Router as the member's role.
It also reads at most five pages that the member last edited or created within seven days, with their outline and text tail.
On the five most recently edited pages, open comments by others from seven days that mention the member lead the source.
Each candidate relationship is necessary, not sufficient, evidence for a useful task. The Router must omit items without concrete member relevance or a reason to act.
The authenticated Settings form owns mode, never provider identity or consent. Routine does not read Comma long-term memory or work preferences. The retired `work_context` column remains stored but unused. Existing migration sources remain unchanged. Changes reuse source-revision invalidation and preserve the refresh schedule. The member draft compiler drops tasks without same-source evidence references and removes summary paragraphs not grounded in retained tasks. This guards grounding, not semantic relevance. Live-provider relevance, provider shape verification, and performance validation remain incomplete.

A member can dismiss one Routine row's source item: a row's "Don't remind me" in the apps, or the owner's Router through `recommendation.dismiss`.
The dismissal is a value on the Recommendation Profile, not another entity: a digest of the item's source ID and URL with its time.
The Profile keeps the 200 most recent. It reuses the source item's existing identity, the key that rows and attention items already carry.
Every envelope read leaves the item's rows, prompts and attention items out of the snapshot, as for handled mail. A member summary, which the server writes as one linked clause per item, loses only that item's clause. Any other summary keeps only its title and the paragraph break after it, because its prose can name the item without a link. Clients show no prose for that summary.
Later runs leave its URL out of the evidence the model may cite, and the proactive check settles its pool versions as `dismissed`.
A dismissal is a member preference. It does not resolve or hide the item at its source.

A member can also add a matter to Routine through the owner's Router (`recommendation.add`), such as a to-do from a checklist card's "加到例程" action.
An added matter is a value on the Recommendation Profile, not another entity: `{id, title, detail, url, addedAt}`, at most four, newest first.
Every envelope read with a briefing shows them as its first card (`routine-added`), then bounds the briefing to the card and row limits clients read; the briefing's last rows give way.
"Don't remind me" on a row with a URL removes the matter; the Router removes any by its id (`recommendation.remove_added`). No run reads or selects them.
The client that dismisses shows the answered envelope at once; other open clients, and any client after a Router dismissal, show it at their next envelope read.
A briefing in state `stale`, or made more than a day ago, shows when it was made.
Implementation: [Recommendations](../../systems/apps/comma_core/lib/comma/recommendations.ex).

A Recommendation is a product projection, not a Conversation Message.
Its prompt action fills a composer draft. The user must send it to enter the Chat path.
Every Routine row is a prompt action in both relevance modes. A row title is the member's own task.
Its composer text asks Comma for help with that task in the first person, such as "Help me decide...", so Comma does not take over the member's part.
The member selection prompt therefore asks for titles that start with their verb.
The draft compiler turns a text row that the model left as a plain source link into that request, followed by the link. Model-written prompts stay as written.
A row that stands for an existing Task, which is mail with a confirmed Task, opens that Task instead. It leaves the rail when the Task ends. A prompt row that only mentions a Task keeps its prompt.
Comma Workspace references a Synchronicity organization and default network. Salix owns the Group's Drive binding.
Workspace readiness requires Billing and Salix provisioning. Synchronicity availability affects only Drive operations, including Drive enrollment, browsing, and file access.
It cannot block Workspace bootstrap, tasks, chat, or other Workspace operations.
For configured standard Workspaces, [WorkspaceConvergence](../../systems/apps/comma_core/lib/comma/workers/workspace_convergence.ex) commits readiness and a separate [SynchronicityProvision](../../systems/apps/comma_core/lib/comma/workers/synchronicity_provision.ex) job together.
The existing Workspace owns its Synchronicity mapping. The job adds no entity or readiness authority.

The `comma_drive` queue runs at most two jobs per node and deduplicates unfinished jobs by Workspace. Each job has twelve attempts.
An exhausted or rejected Drive job leaves the Workspace active. `Comma.Synchronicity.enqueue/1` retries Drive setup after operator repair.
After rollout, release recovery pages retry failed Workspace provisioning under a new existing operation generation, with at most 100 Workspaces per page.
Recovery preserves Workspace, Billing, and Salix identities. It rechecks core provisioning before readiness and leaves the prior terminal operation intact.
A client with no Synchronicity node (the web client) reads the Drive through [Drive browse](../../systems/apps/comma_web/lib/comma_web/drive_browse.ex): the owner's hosted-replica view through the same binding, read-only. It is a read path, not another Drive identity.

### Organization Drive

An active CFT Organization owns one Organization Drive under its canonical Salix Tenant ID.
An Agent Workspace belongs to one Agent. A Comma Drive Binding refers to a Synchronicity space.
The [Organization Drive manifest](../../systems/apps/salix_store/lib/salix_store/organization_drive.ex) holds one row per Tenant and file path.
Salix stores each file body in its existing Blob store. An ETag identifies each replacement and guards concurrent changes to that path.
The Organization owns the files across member Workspace suspension, unbinding, and Swarm archival.

The [VFS mount](../../systems/apps/salix_agent/lib/salix_agent/organization_drive_mount.ex) exposes the same files under `/org` to an active Team Workspace owner and to active CFT Swarms.
It also exposes them, read-only, to the Worker of a Collaborative Task that a Team Workspace started (`team_collaboration_worker`, see [Collaborative Task](#collaborative-task-and-task-collaborator)).
Each call checks current authority. For a Team Workspace, CFT checks its active binding, member, and Organization before returning the Organization's Tenant ID.
For a Team Collaborative Task, [TeamOrganizationDriveAccess](../../systems/apps/comma_web/lib/comma_web/team_organization_drive_access.ex) requires that the Group names an active Team Workspace of that Organization (`billing_owner.host_workspace_id`) and that the person the round acts for (the host or another person of the Task) has an active binding and membership in it. A guest or a person of another Organization reads nothing.
No privacy Agent and no Collaborative Task Worker writes, edits, moves or deletes in `/org`: the tool policy refuses the call and the mount refuses the write.
Personal and guest Workspaces have no access. Paths address Blob entries within the mount and cannot follow symbolic links or cross its root.
L4ES Tasks access the mount through their Worker's `fs.*` calls with `salix_call` or `comma call`.

### Agent migration import

Importing an export of another agent platform (OpenClaw, Hermes, Claude Code, Codex, Pi) adds no entity. It is a set of Router tools over the Agent Workspace, the Skill catalog and the Router's instructions.

- `migration.import` streams a `.zip`, `.tar.gz` or `.tar` archive the user uploaded to the Router VFS, at most 50 MB. It enforces the limits while it expands the archive: 10 MB per file, 100 MB in total and 2,000 files. It skips tar links and special files. It leaves out known credential files (by name and private-key content), transcripts, logs and databases, stores every other file unchanged under `/imports/<platform>/<stamp>/files/` and writes `manifest.json` with one entry per file. Its writes carry the archive's own audience. It copies dated logs to `/memory/episodes/` and, where the Group does not label files, creates one Group skill (origin `imported`) per skill folder whose id and name are free.
- The `agent-migration` built-in skill places the rest with `memory.write`, `skill.create` and `migration.append_instructions`, and records each outcome with `migration.resolve`. Appended persona text goes into one delimited section per import in `router_system_prompt`, after the instructions the Router ran with; a repeat call replaces that section only. Only a person writing in the Comma app can cause it.
- `migration.finish` fails while any manifest entry has no outcome or `/memory/index.md` is older than the import. It then writes `REPORT.md`.

Owners: [Migration](../../systems/apps/salix_agent/lib/salix_agent/migration.ex), [platform layouts](../../systems/apps/salix_agent/lib/salix_agent/migration/platforms.ex), [tools](../../systems/apps/salix_agent/lib/salix_agent/tools/migration.ex), [skill](../../resources/salix-system-files/skills/agent-migration/SKILL.md).

## 7. Devices and compute

| Concept | Meaning and boundary |
| --- | --- |
| Device | A stable managed device identity. Device connectivity does not establish runtime authentication or readiness. A user's Device that never connected and has every credential revoked is deleted at that user's next credential mint on the same surface. At that mint, a user's Device of the Group that is offline with no activity for more than 30 days is removed with its credentials revoked ([Registry.sweep_devices](../../systems/apps/salix_env/lib/salix_env/registry.ex), [ConnectorTokens.remove_device](../../systems/apps/salix_env/lib/salix_env/connector_tokens.ex)). A Device without an owner, such as a Group's Cloud VM, does not expire. |
| Connector | The part of the station that connects device capabilities and runtimes to Salix. People and Agents only ever see it called the station; `connector` remains in code names, wire fields, metrics and logs. A live Connector run is not a new device identity. A run holds one Connector credential of its Device at a time, recorded on the Device; it can switch to the Device's newest credential on its own socket, and it ends when the credential it holds expires or is revoked ([Registry.renew_run_credential](../../systems/apps/salix_env/lib/salix_env/registry.ex), [systems/station/README.md](../../systems/station/README.md)). |
| Command Environment | An execution environment selected within one Device. |
| Compute Pool / Node | Resource supply and a node that provides compute. Neither is the business Workload identity. |
| Compute Environment | A stable Project, Swarm, or Group ownership boundary. It is not an Allocation or a device query alias. |
| Workload | Stable work within Compute. New Workloads are shell, meeting_runtime or service; `external_worker` Workloads remain readable; default lists show only those that need recovery or cleanup. |
| Allocation / Runtime Instance | Resource allocation and a particular execution instance. Allocation.generation fences allocation authority. RuntimeInstance.connection_epoch fences container execution. Agent VMM Registration owns the current control connection. Host Session.connection_epoch must match it. Host reconnect preserves the allocation generation and execution identity. Only a meeting_runtime is fenced to one container instance; after a Guest restart, another Workload adopts the new instance of its verified container generation. Explicit release or revoke retires allocation authority. These facts do not replace Environment or Workload identity. |
| Agent VMM Registration | The tenant/group/Host authorization relationship, owned by [AgentVMM](../../systems/apps/salix_store/lib/salix_store/agent_vmm.ex) and [Registration requests](../../systems/apps/salix_store/lib/salix_store/agent_vmm_registrations.ex). It owns the request idempotency key, short-lived claim ticket, original product owner and delivery target, Host commitment, credential hash, initial Shell key, current gateway, connection epoch and connected state. Its Environment supplies the existing Project/Workspace owner. Installation Operation is retired into this relation, without a second ID or material handoff lifecycle. One Host identity can have independently authorized Registrations. ProviderBindings select execution configuration, not independent connection authority. |
| Compute Grant / Service Route | Compute access authority and service access routing. A Compute Grant is not a Billing Credit Grant. |
| Station | A Comma station in one Salix Group (a Comma Workspace's or a BridgeForTeams Project's), reached directly by members with an offline-verified credential. It is not a Device or Connector. See [Station](#station). |
| still.fail station | A still.fail station connected to a Group through its Comma connect: a Device of the Group that takes Tasks and sends its still.fail workspace's statistics. It is not a Station: that workspace stays in still.fail cloud and Salix is not its control plane. See [still.fail station](#stillfail-station). |
| Device Setup Offer | An offer in Home to set up one unprovisioned Comma device that a member's phone found nearby. It is not a Device: the device has no identity in Salix until it connects. See [Device Setup Offer](#device-setup-offer). |
| Device Secret | A Group's named, write-only key for one device on the user's local network, such as a miIO token. It is not a Device, a Connector credential or a Provider Credential. See [Device Secret](#device-secret). |

A Host identity has one public deviceId and its root proof key. They are not separate installation entities.
The public name remains stable for existing protocol references. A root value alone does not grant any Registration's authority.
A single claim binds a preauthorized Registration to that Host and a credential the Host already saved.
Registration recovery verifies current product authorization and the original root, then replaces the credential and fences the previous connection.
Comma retains its original subject constraint. BFT uses current Project management and exact Runner/organization ownership.
Seven days without authenticated contact rejects the old credential, not the Registration's durable identity or Workloads.
Explicit revocation and local disposal remain terminal. Ticket cleanup preserves the original request's idempotency fact.

Protocol compatibility is a value of the existing connection, not a new identity or lifecycle owner.
The Controller accepts its implemented protocol range and reports unsupported operations at that boundary.
Main interprets helper results where it consumes them. It does not probe versions as a global installation gate.
Diagnostic reads, exact drain/removal, and target-bundle recovery remain available where supported.
Version mismatch does not authorize workload termination, replacement of identity or data deletion.
Native receipts own local side effects. Main's intent and UI are projections, not separate lifecycle authorities.

Internal Workspace member Agents select shared Shell Workloads per call through `workload_id`.
[Comma.ComputeAgentAccess](../../systems/apps/comma_core/lib/comma/compute_agent_access.ex) owns membership and Project Environment scope checks.
The [ComputeAccess seam](../../systems/apps/salix_agent/lib/salix_agent/compute_access.ex) supplies bounded discovery and authorization to Compute tools.
Workspace authority replaces per-Agent Grants for shared runtime and workspace operations only. It does not authorize private runtime carriers or service routing.
The Virtual Compute plugin provides discovery and process tools by default. An explicit Workspace plugin disable blocks both tool families.
Selection is a tool argument, not a new binding or entity. Disabled targets and stale allocation generations fail closed.
`compute.workloads.list` returns at most 20 entries with name, kind, template, capabilities, observed state, network policy, resource limits, and a cursor.
Discovery performs no Host probes. Observed readiness is not a guarantee of current execution availability.
Authorization precedes credential resolution. No default target or automatic Grant is created.
Shell commands use the current fenced Agent VMM Host session.
[AgentVMMHostClient](../../systems/apps/salix_store/lib/salix_store/agent_vmm_host_client.ex) retains execution ownership operations.
Host session expiry, registration revocation, allocation generation, connection epoch, and runtime update pauses still apply.
Future shared types must declare supported capabilities. Missing targets and denied workspace access return public actionable errors.
A supplied target cannot redirect an explicit Grant. Invalid Grants cannot fall through to Workspace authority.
[Compute tools](../../systems/apps/salix_agent/lib/salix_agent/tools/compute.ex) retain explicit Compute Grant checks for service routing and grant-based callers.
Expired or revoked grants fail closed.

Cloudflare Group execution reuses the original Agent tool DependencyJob while the VM becomes ready.
The existing Workload `runtime_selection_until` value bounds pre-dispatch demand.
Concurrent callers extend that hold with a maximum. Cancellation does not clear another caller's hold.
The default exec readiness budget is five minutes. Each admitted waiter reads only its target, at most once per second.
Existing DependencyAdmission limits concurrency. Direct operational dispatch remains immediate unless it opts into waiting.
After readiness, the existing Workload operation admission precedes one exec dispatch. Unknown sent results cannot replay.
No new command queue, Workload identity, or execution owner is introduced.

An Agent VMM Controller installation is a provider execution fact. It is not a
Compute Node, Environment, or Workload. The existing project and provider
relationship selects the installation. Agent VMM owns the installation, volume
identity, encryption key, and location conversion. VMMD owns the Guest image,
loop device, LUKS mount, and exact deletion. The Controller container receives
only its mounted data directory.

Owners and entry points:
[Comma.Devices](../../systems/apps/comma_core/lib/comma/devices.ex),
[SalixEnv.Control](../../systems/apps/salix_env/lib/salix_env/control.ex),
[Compute authority](../../systems/apps/salix_store/lib/salix_store/compute.ex),
[ComputeContract](../../systems/apps/salix_store/lib/salix_store/compute_contract.ex),
[ServiceRoutes](../../systems/apps/salix_store/lib/salix_store/service_routes.ex).

[ChatDevices](../../systems/apps/comma_core/lib/comma/chat_devices.ex) is a read-only Device projection for authorized private chats.
It adds no Device, Conversation, Task, or authorization owner.
One replaceable navigation record per IM Connect stores up to six device IDs and two opaque cursors, at most 16 KiB.
The record has a fifteen-minute logical expiry. It contains no device facts, credentials, or authority.
A random list marker identifies a displayed list only. It rejects stale numbered choices, including concurrent page changes.
Comma rechecks the current User/Workspace binding and exact Device scope on each action.
Reads do not probe devices. Loss of this disposable projection requires a new list command, without loss of product facts.
No physical deletion deadline or exactly-once provider reply is claimed.

### Station

A Station runs on a user's machine, a Group's managed Workload, or a Task's isolated sandbox in one Salix Group. Tasks run on two kinds of environment: a Station on the user's or Group's own hardware, or a sandbox the platform manages ([execution environments](../compute-devices.md#execution-environments)).
The Group is the station's workspace: the Group id is the `workspace` a station holds and the `ws` of a member credential.
Salix is the stations' control plane: it replaces still.fail cloud's control plane and also provides Cloud VM stations.
It is an experimental integration. Membership is the owning product's: Comma's User, Auth Session, Workspace and Membership, or BridgeForTeams' Organization and Project roles.
A Station owns its sessions, chats, and agent processes. Device, Connector, and Inbox identities do not represent these ownership duties.
Members reach the Station over iroh with a member credential. Salix delegates Tasks through the authenticated Station protocol.
On a machine with a Station, no device-side Connector is installed by this integration.

- Identity: the hex Ed25519 public key of the station (its iroh node id). Every signed request proves it.
- Scope and owner: [SalixStore.Stations](../../systems/apps/salix_store/lib/salix_store/stations.ex) owns `salix_stations` (keyed by tenant and Group, `kind` `device` or `cloud_vm`, `enrolled_by` an opaque product user id),
  `salix_station_signing_keys` and `salix_station_revocations` (per Group). It holds no membership logic. Every Group has a roster, whichever product owns it.
- Members: the product that owns a Group answers a user's role in it, and the Group's name, through [SalixStore.StationMembers](../../systems/apps/salix_store/lib/salix_store/station_members.ex)
  ([Comma.Stations.Members](../../systems/apps/comma_core/lib/comma/stations/members.ex): Membership role and Workspace name; [BridgeForTeams.StationMembers](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/station_members.ex): Organization owner/admin, else Project role, and Project name).
  Any role but a read-only one (Comma's `viewer`) enrolls a station, which is then theirs (`enrolled_by`); a manager role (owner, admin) renames and removes; any role lists and gets credentials.
  The same port answers whether the Group's workspace is in use: an active Comma Workspace; an active Project that is not archived, in an active Organization.
  While it is not, the Group's stations get 404 as removed ones do, the control plane places no Cloud VM station there, and no notice is pushed. The rows stay. A Group no product owns is refused by no one.
- Workspace profiles on connected devices (Monoid-aligned, not a new entity): Workspace Cloud profiles lent via `station_profiles` are immediately eligible on connected desktop stations without a per-device account source picker ([sources.ts](../../systems/station/src/accounts/sources.ts)). Desktop stations never scan local CLI logins at startup, and managed Workloads run exclusively on their lent Cloud accounts.
  Settings › Model & API is the single UI surface for Workspace profiles (compact list with quota and warnings, opening a detail page); Settings › Devices lists devices and unified workloads compactly and puts access, installed coding agents (installation & version only, no login warnings), screens, and local sandbox controls inside each device's detail page.
- Change notices: whoever changes the roster, keys or revocations tells the presence sockets through [SalixStore.Stations.Events](../../systems/apps/salix_store/lib/salix_store/stations/events.ex), over the PubSub that `salix_store` itself runs.
  Every node that can write the roster runs it, whichever subsystems the node serves, so a revocation written on a node that serves no stations reaches the node that holds the socket.
- Wire: [Comma.Stations](../../systems/apps/comma_core/lib/comma/stations.ex) serves the `/v1/comma/stations/*` contract (provider `comma`) from Salix's rows. A Comma client names its Comma Workspace; the Workspace gives the Group.
- Move from Comma's tables, in one rolling release: [Comma.Stations.SalixCopy](../../systems/apps/comma_core/lib/comma/stations/salix_copy.ex) copies Comma's rows, keys (same kid and key material) and revocations to each Workspace's Group. The marker `station_roster_v1` in `salix_cutover_markers` says the phase.
  The owner chose a rolling release with transition code over the `exclusive` release mode for this move. This is an exception to the rule against rolling-window readers in [release operations](../release-operations.md#data-safety-and-recovery), for this release only.
  1. Before the rollout, online migration `20261011100001_open_station_roster_window` makes Salix's rows Comma's and writes phase `window`.
  2. During the rollout, servers of the release before still write `comma_stations`, `comma_station_signing_keys` and `comma_station_revocations`. Servers of this release write Salix's tables and never Comma's.
     [Comma.Stations.Window](../../systems/apps/comma_core/lib/comma/stations/window.ex) merges Comma's rows into Salix before each read: a station's lookup, a Group's roster, the `state` frame, a credential, an enrollment.
     A merge adds what Salix lacks, takes a later enrollment, applies a removal made after Salix's enrollment, keeps the later time of a revocation, and adds a signing key (to verify only when Salix already has a key of that status). It never undoes what a server of this release wrote.
     Sockets of this release also hear Comma's PubSub (Workspace-id topics), and removals, revocations and replaced sockets are told there too. Presence counts sockets on either kind of server, and a device tool call goes to the PubSub the station's socket listens on.
  3. After the rollout, the release's post-rollout job (`comma-release finish-agent-configuration`, the page of `Comma.Release.transfer_agent_configuration_page/1` after Group Compute and Cloudflare locations) runs `SalixCopy.finish/1`: one last merge, then phase `complete`.
     From then on `Window` answers from one cached read of the marker and reads neither Comma's tables nor Comma's PubSub. Compose (`Comma.Release.migrate/0`, stack stopped) goes to `complete` at once.
  An enrollment token is redeemed only by a server of the release that issued it (the old one names a Comma Workspace, the new one a Group): during the rollout a refused token is issued again.
  Not carried over the window: a station renamed through a server of the release before; a signing key activated, replaced or removed there (operator commands only; run none during the rollout).
  Rollback: servers of the release before do not read Salix. A station enrolled, removed or renamed and a revocation written through this release's servers are unknown to them. Before they start again after `complete`, run `SalixCopy.reopen/0`, so that what they write is merged when this release returns.
  The release after this one deletes `SalixCopy`, `Window`, the three Comma schemas and the post-rollout page. A later release drops the tables.
- Workspace id: the `workspace` of the enroll answer and the `state` frame, and the `ws` of a member credential, are the id Salix keeps for the Group in `salix_station_workspaces`
  ([SalixStore.Stations.Workspaces](../../systems/apps/salix_store/lib/salix_store/stations/workspaces.ex)). No product code computes it. A Group with no row is told its Group id.
  The move writes a row for each Comma Workspace that has a station which is not removed, with the Workspace id: those stations and their clients' credentials see no change.
  Every other Group (each BridgeForTeams Project, a Workspace with no station, a new one) is told its Group id.
  `Workspaces.rename/3` changes the id a Group is told and adds the id before to the row's `previous_ids`, which is only added to. The frame and the enroll answer carry them as `workspace_was`, oldest first.
  A station takes a new `workspace` whose `workspace_was` leads back to the first id it has as the same workspace: it keys remote jobs, their directories and its peer requests by that first id, and admits credentials, peer requests and tool calls under any of the ids
  ([station docs](../../systems/station/docs/cloud.md#control-planes-stillfail-cloud-comma)). A desktop client that kept a credential a station refuses asks for a new one, once.
  A later release renames the Comma rows to their Group ids. It is that data change only, for a Group whose every station that is not removed reports (`salix_stations.version`, sent at each connect) a version that knows `workspace_was`.
- Lifecycle: a single-use, one-hour enrollment token ([OneTimeCredentials](../../systems/apps/comma_core/lib/comma/auth/one_time_credentials.ex)) admits it.
  Re-enrollment into the same Group is idempotent; into another Group moves it. Removal sets `removed_at`; the station then gets 404 or close code 4004.
  A new token takes a removed station back.
- Managed execution locations: a Group can have one VMM Station per authorized Host registration and a Cloudflare Station.
  [ComputeGroupStation](../../systems/apps/salix_store/lib/salix_store/compute_group_station.ex) prepares `station.default` in the authorized Host's existing Compute Environment.
  The Workload is a `service`, owned by its Group. Its owner relation adds no entity.
  Registration and Environment generation scope its identity. Repeated Host observations reuse it; replacement registrations cannot inherit its commands.
  A stopped or deleting Station Workload is not recreated by an observation.
  New Group Cloud VMs use Cloudflare. Existing Group Workloads keep their provider, archive, device identity, and accepted Tasks.
  Preparation resolves the exact registration and its Environment, independently of other Hosts. A valid legacy Group VMM Station on that registration is reused.
  Multiple eligible Host registrations still return an automatic-placement conflict. Explicit Station targets retain their selection.
  The VMM image exclusively creates a missing configuration with `tools.access: full` before startup. Existing configurations, including off/read and malformed files, remain untouched. Physical Stations default to off.
  Configuration follows the existing `COMMA_STATION_CONFIG`, `EMBER_CONFIG`, then data/config.json precedence. The existing owner/admin API controls later changes.
  Comma and BFT share placement; each product owns its installation and member authorization.
- Managed Station admission: the control plane places the Station identified by an authenticated Workload connection.
  `SalixStore.ComputeStation` derives the connection target from the current Workload and its Group or Task owner.
  Connection registration, credentials, platform model access, and new commands use that target and current owner authorization.
  A stable Device does not authorize an older Workload generation. Terminal or replaced connections cannot obtain new credentials.
  Owner-specific readiness and recovery remain in `ComputeGroupStation` and `CodingSandboxes`. This projection adds no stored entity.
  For Group-owned Workloads, [StationPlace](../../systems/apps/salix_web/lib/salix_web/station_place.ex) asks for the key and admits it into the Group roster.
  Coding Task Stations remain addressed by their Task Device under the Sandbox lifecycle.
  Roster admission and the exact Workload's `station_id` update commit together. The key records admission, not a peer acknowledgment or online status.
  A lost placement acknowledgment retains this association for retry. A replacement removes only that Workload's previous Station key.
  Other managed Stations in the same Group remain. A key in another Group is refused.
  `enrolled_by` nil identifies control-plane placement.
- Station Device lookup: `station_device_lookup` projects the existing `(tenant_id, group_id, device_id)` relationship to a proved Station key and device owner.
  Verified relay registration writes it. Indexed Group and owner lookup reads one bounded candidate page.
  Each candidate is checked against its exact Registry record and product membership before admission.
  The projection adds no entity or authorization authority. One desktop Station can have Device relationships in several Groups.
  Device deletion removes its projection; a later verified registration rebuilds a missing row.
- Online is a projection: an open presence socket on any node, tracked by [StationPresence](../../systems/apps/comma_web/lib/comma_web/station_presence.ex). It is not stored.
  Where an online station's mesh endpoint may be reached (its home relay and direct addresses, which it sends in a `reach` frame when they change) is kept in that presence entry only.
  Its peers get it in `peers` and clients in the stations list and `station` events. These are dialing hints: iroh authenticates the station by its key. They go when the socket goes.
- Station Task index: a projection of the Tasks a station hosts (its own page chats, [station docs](../../systems/station/docs/tasks.md)), not an entity. The station owns the Tasks and their status.
  Salix keeps the latest copy so members and the Router can list them while the station is offline: [SalixStore.StationTaskIndex](../../systems/apps/salix_store/lib/salix_store/station_task_index.ex), table `salix_station_task_index`, keyed by station id and thread.
  A row holds the Task's title, status (`in_progress`, `needs_review`, `done`, `cancelled`, `archived`), creator, times, runtime, model and labels, and no message text. Its labels are the Group's label ids a person set on the station (`PUT /threads/:id/labels`, at most 20); the station owns them as it owns the status. A still.fail station's row also says what the chat asks of whom (Chats as station-hosted Tasks, below): `attention`, `waits_for`, `note` and `url`, and whether Comma's Router wrote a message in it (`router`, false unless the station says `true`); none of them from a station from before. A participant thread (`TASK/…`) is never indexed.
  The station sends pages on its Connector run (`task.index`, [SalixWeb.StationTaskIndex](../../systems/apps/salix_web/lib/salix_web/station_task_index.ex)) after it proves its key with `relay_register`, and only while it is an active station of the run's Group; else the answer is `not_this_group`.
  The station's connector ([task-index.ts](../../systems/station/src/connector/task-index.ts)) first asks what Salix holds with a page of no rows, sends what Salix lacks (all of it with `reset` for another epoch), and again after the station's writes move the index. A tombstone goes once the Salix of every connection holds it. A refusal other than `rate_limited` ends the sending until the next connection.
  Rows are numbered by revision within an epoch (`salix_stations.index_epoch`, `index_through`). A reset replaces the rows and a tombstone deletes one; a page Salix cannot continue from is not applied, and Salix answers what it holds.
  A page carries at most 200 rows and 64 KiB, a connection sends at most 4 pages a second, and a station holds at most 10,000 rows. Salix stamps the run's Device on each row.
  Removing the station, or moving it to another Group, deletes its rows. A Device that expires does not. The Device records the station its Connector proved (`station_id` in [Comma.Devices](../../systems/apps/comma_core/lib/comma/devices.ex) rows).
  Comma lists a Group's rows at `GET /v1/comma/groups/:group_id/station-tasks` (members, not a session restricted to one conversation; latest activity first, at most 500): every row of a Comma station (no `url`), excluding `still.fail` station rows (`SalixStore.StationTaskIndex.list_for_members/1`; owner decision, 2026-11-28: personal Comma → Monoid is one-way — only Tasks launched from Comma appear as native Salix Tasks in personal Comma clients, while CFT and Router backend tools continue to read `still.fail` index rows through `list_group/2` and `page_group/2`), and a task list stream opened with `?with=station_tasks` says `station_tasks_invalidated` only when a Comma station's page changed what Salix holds ([Comma.Conversations](../../systems/apps/comma_core/lib/comma/conversations.ex) `station_tasks/3`).
  The client core keeps the last list read per workspace on the device (Account table `station_task`) and shows it as the `stationTasks` topic, read again while shown when that stream says so ([station-tasks.ts](../../clients/packages/core/src/station-tasks.ts)).
  Personal Comma does not push proactive reminders or Routine cards from `still.fail` `task.index` rows: CFT scheduled daily briefs (`BridgeForTeams.DailyBrief.Delivery`), the Swarm Monoid page ([DashboardSwarmStillfail](../../systems/apps/bridge_for_teams_web/lib/bridge_for_teams_web/controllers/dashboard_swarm_stillfail.ex)), and Slack Triage (`SalixIM.Triage.StillfailCoordination`) remain the consumers of `still.fail` index rows; CFT does not send real-time per-stop DMs.
  The Tasks page lists Comma station-hosted Tasks beside the Tasks Salix keeps, with the machine and model each runs on. The desktop app, which reaches the machines, makes a Task on one (`stations.newTask`, [tasks.ts](../../clients/packages/core/src/stations/tasks.ts)) and opens it on its station; other apps list them only.
  A Router sees the rows in `im_api.internal.task.list` (`station_tasks`, first page only), and reads and writes in such a Task through the station's Connector (`station:<station_id>:<thread>` as `conversation_id`; `task.read`, `task.say`, [SalixWeb.StationHostedTasks](../../systems/apps/salix_web/lib/salix_web/station_hosted_tasks.ex)); the Messages stay on the station, and a station that is offline answers neither. In CFT Triage investigations, Workers may inspect `im_api.internal.station_task.list` to defer duplicate replies when a `still.fail` session is actively working the same Slack thread or to track public-source-backed `agent_owned` follow-ups when a related session is blocked ([SalixIM.Triage.StillfailCoordination](../../systems/apps/salix_im/lib/salix_im/triage/stillfail_coordination.ex), verified in `VerifiedKernel.Proactive`).
- Station Stats index: a projection of a station's statistics in one structure, not an entity: what its agents spent (by day, chat, person, account, runtime and model: calls, tokens, cost at list prices) and the chats they worked in.
  Each row names its `source`: `self`, the station's own records, or `stillfail`, what a [still.fail station](#stillfail-station) sends of its workspace. Salix keeps the `source` dimension.
  The station builds the rows of the last 31 days as it starts, a minute after usage is recorded and every hour, and sends them as it sends its Task index (`stats.index`, the same epoch/rev pages and rate; [SalixWeb.StationStatsIndex](../../systems/apps/salix_web/lib/salix_web/station_stats_index.ex)).
  Salix keeps the latest copy in `salix_station_stats_index` ([SalixStore.StationStatsIndex](../../systems/apps/salix_store/lib/salix_store/station_stats_index.ex)), its epoch and revision on `salix_stations` (`stats_epoch`, `stats_through`), a still.fail station's in `salix_stillfail_stations`; removing or moving the station, or removing the still.fail Device, deletes its rows.
  [SalixStore.StationStats](../../systems/apps/salix_store/lib/salix_store/station_stats.ex) adds a Group's rows up by person, model, day, source or station and lists its chats; BridgeForTeams reads it through `BridgeForTeams.Salix.Client.station_usage/6` and `station_tasks/2`; the Agent Swarm still.fail page ([DashboardSwarmStillfail](../../systems/apps/bridge_for_teams_web/lib/bridge_for_teams_web/controllers/dashboard_swarm_stillfail.ex), `clients/apps/bft/src/SwarmStillfailPage.tsx`) lists the swarm's still.fail stations and the last 30 days' usage by person, of all of them or of one station (`device_id`), gives the line a new one connects with, and disconnects one station (`DELETE /stillfail/stations/:device_id`) or removes them all.
- Member credential: an EdDSA JWT (`iss=comma`, `typ=comma-member+jwt`, 30 days, never past its session's expiry) bound to the user, the Group (`ws`), the product's role, the client iroh key and the session
  ([Credential](../../systems/apps/salix_store/lib/salix_store/stations/credential.ex), `SalixStore.Stations.issue_credential/5`).
  [SigningKeys](../../systems/apps/salix_store/lib/salix_store/stations/signing_keys.ex) owns the Ed25519 keys (KEK custody and pending/signing/verify_only rotation as for the OAuth IdP).
  [Revocations](../../systems/apps/salix_store/lib/salix_store/stations/revocations.ex) keeps `sid` and `sub` rows per Group. The product names the Groups:
  Comma writes `sid` rows when an Auth Session is revoked or signed out and `sub` rows when an account is disabled ([Comma.Stations.Revocations](../../systems/apps/comma_core/lib/comma/stations/revocations.ex));
  BridgeForTeams writes `sub` rows when a member is removed from a Project or an Organization ([Memberships](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/memberships.ex)).
  The product's database and Salix's are separate: the rows are written before the product's change commits, and stations are told after ([Events](../../systems/apps/salix_store/lib/salix_store/stations/events.ex)).
  Stations are told revocations of the last 31 days. They are values on the existing session and membership lifecycles, not new identities.
- Push: station notices reuse the Auth Session-owned APNs `device` addresses through [Notifications](../../systems/apps/comma_core/lib/comma/notifications.ex). Recipients are active members of the Comma Workspace that is the station's Group, matched by email.
- HTTP and presence: [StationEndpoints](../../systems/apps/comma_web/lib/comma_web/station_endpoints.ex) and [StationSocket](../../systems/apps/comma_web/lib/comma_web/station_socket.ex).
- Defaults ([Config](../../systems/apps/comma_core/lib/comma/stations/config.ex)): the control plane is on wherever a KEK exists.
  The KEK is `COMMA_STATION_SIGNING_KEK`, else HKDF-SHA256 of the subscription storage key under a station label.
  The origin is `COMMA_STATION_ORIGIN`, else the request's own ([StationOrigin](../../systems/apps/comma_web/lib/comma_web/station_origin.ex)).
  Relays default to n0's public iroh relays and the release manifest to still.fail's stable `station.json`.

The wire contract is shared with the still.fail repository, whose stations can enroll here:
signed requests carry `x-comma-station-station`, `x-comma-station-ts` (300-second window) and `x-comma-station-signature` (Comma also takes the same names under `x-stillfail-`, what still.fail stations and stations from before the rename send) over `<tag>:<origin>:<station>:<ts>:<sha256hex(body)>`;
enrollment is `POST /v1/comma/stations/enroll` signed over `comma-station-enroll-v1:<origin>:<token>:<station>`;
presence is `GET /v1/comma/stations/connect` signed over `comma-station-connect-v1:<origin>:<station>:<ts>`, with `state` and `revoke` frames, the station's `reach` frames, and text `ping`/`pong`;
clients use `/v1/comma/stations/me`, `/v1/comma/workspaces/:id/stations` (list, rename, delete, SSE `events`) and `/v1/comma/workspaces/:id/station-credential`;
stations post notices to `/v1/comma/stations/notify` and read `/stations/install.sh` and `/stations/releases/station.json`.
Station bundles are the Comma station's standalone release (`systems/station/README.md`). A Comma release pins the manifest of its revision; the installer downloads the manifest's artifact
(checked against its sha256 when given) or the release-base bundle built from the pinned commit, and refuses anything else.

User devices are stations. This adds no entity: a new device joins as a station.

- Install: [SalixEnv.DeviceInstall](../../systems/apps/salix_env/lib/salix_env/device_install.ex) asks [Stations.DeviceInstall](../../systems/apps/comma_web/lib/comma_web/stations/device_install.ex).
  Settings > Devices and the Router install tool (`device.create_station_install_command`) return the one-hour station enrollment command (`kind: "station"`) and create no Connector credential.
  The enrollment is issued as the member who asked (the signed-in user, or the requester of the Router tool turn: for a chat app's user, such as a Slack user, the Comma account of their [Provider User Link](#task-request)), who must not be a read-only member (`requester_required`).
  A Group that is not a Comma Workspace, a request that names no member, no known public origin, or a control plane without its signing keys answers `station_install_unavailable`: the computer joins through the Comma desktop app.
- Workers: a device Worker is bound to its device's station ([Station Binding](#station-binding)); the External Runtime path is retired for new Workers. A Task runs on a station through `runs_on` or its Worker's binding ([SalixWeb.StationTasks](../../systems/apps/salix_web/lib/salix_web/station_tasks.ex)), over the device's live Connector run; what the station's Session writes is the Worker's (`metadata.kind = "station_task"`), and Salix answers only the device whose Session takes part.
- Tool transport: device tool calls ride the station's presence socket by default ([StationTools](../../systems/apps/comma_web/lib/comma_web/station_tools.ex), `tool` and `tool_result` frames).
  `COMMA_STATION_TOOLS_TRANSPORT=gateway` switches them to the separate iroh gateway ([Gateway](../../systems/apps/comma_web/lib/comma_web/stations/gateway.ex)); both carry the same §8 request and response.
- Station tools read stations through [GroupDirectory](../../systems/apps/comma_web/lib/comma_web/stations/group_directory.ex), the control plane's rows and presence.
  Internal Router and Worker calls use the same current member authority through `station.*` and `env.*` Station targets.
  Direct commands and relative files use `home/.comma-work/<scope>` for the stable Workspace key, Agent, and conversation.
  The existing `workspaceKey` normalizes renamed Workspaces. The directory name only encodes this scope and adds no identity or security boundary.
  Explicit relative working directories resolve under that scope. Absolute paths still address shared files. `HOME` and existing files do not move.
  Incomplete contexts retain home-relative behavior. Process results show cwd and the original caller context for coordination.
  These directories prevent accidental conflicts. They do not restrict authorized commands or process ids. Agents stop only their own processes.
  Delegated Station chats retain their existing separate Session workspaces. Sandbox callbacks retain their closed tool allowlist.
  Agents see the `station.*` tools only when the gateway is configured and their Group has a station. The requester must have a role in the Group.
  In a Comma for Teams Project, a Slack, Feishu or Lark sender without a member's account can also have the Project role `user`. The connect's **member scope** decides (owner decisions, 2026-11-12 and Jinfei Yang, 2026-11-14; [SalixStore.StationMembers](../../systems/apps/salix_store/lib/salix_store/station_members.ex) `app_member_role/2`, [CommaWeb.Stations](../../systems/apps/comma_web/lib/comma_web/stations.ex)).
  A connect says only that the bot may talk in that Slack workspace or Feishu or Lark tenant. Its member scope is an admin's separate statement about the people there, two values on the connect record and no entity of its own ([ProviderConnects.Members](../../systems/apps/salix_im/lib/salix_im/provider_connects/members.ex)):
  - `organization`: the workspace's or tenant's own members are the Project's people. A Feishu or Lark person qualifies when the Project's app is available to them (the app's availability range, which the tenant's administrators set). A Slack person qualifies when they are a full member of the connect's workspace: `team_id` is the connect's workspace, or on Enterprise Grid the user's enterprise is the connect's, and they are no bot or app user, not deactivated, not a guest (`is_restricted`, `is_ultra_restricted`) and not a Slack Connect stranger (`is_stranger`) ([WorkspaceMember](../../systems/apps/salix_im/lib/salix_im/provider/slack/workspace_member.ex)). They also need an organization email.
  - `external`: people there may chat with the bot but are not the Project's people. Only a person an admin granted by name on that connect qualifies (a **member grant**: subject, the name and email the provider gave when granted, an expiry of 1, 7 or 30 days or none, at most 100 per connect). An expired grant does not count.
  A connect record without the field is `organization` for all three providers. Every new connect writes the field; the admin chooses it on the Connections page (default `organization`). Changing the scope or a grant is an admin's write on the Connections page, audited as an IM connect update.
  They sign in nowhere; the station gets the email as the caller (`user_email`, `requester_email`), and `user_id` `<provider>:<connect>:<subject>`.
  The threat is anyone in a chat with the bot running commands on the Project's computers, including guests and other organizations' people in a shared Slack channel. The authority for `organization` is the provider, asked on every station call: Feishu's or Lark's visibility check of the app (application permission `application:application:self_manage`; only name and email are kept, for at most an hour, [AppAvailability](../../systems/apps/salix_im/lib/salix_im/provider/feishu/app_availability.ex)), or Slack's `users.info` (nothing kept). The authority for `external` is the admin's grant on the connect record. `CommaWeb.Stations` verifies both.
  It fails closed: not one of the connect's people, no email, a missing permission, no live grant (`not_granted`) or a failed check refuse the call (`requester_refused`), and the model is told who can fix it. Comma Workspaces keep needing an account.

<a id="stillfail-station"></a>

### still.fail station

A still.fail station is a still.fail station connected to a Group through its Comma connect (AFK-surf/still.fail `station/src/comma/`).
It is a Device with a connector credential (device `meta.device_kind` `stillfail`, named still.fail), not a Station of the roster: its workspace stays in still.fail cloud and Salix is not its control plane.

- Identity and scope: the Device, in one Group; it stands for one still.fail workspace (`meta.stillfail_workspace`, which its station sends as it connects), and a Group may hold several (up to 16 registered connections, a per-Group capacity bound enforced at mint), one per workspace enforced atomically by a partial unique index `(tenant_id, group_id, workspace_id)` on `salix_stillfail_stations`. [SalixStore.StillfailStations](../../systems/apps/salix_store/lib/salix_store/stillfail_stations.ex) is the Group's bounded Postgres candidate directory (written at connect-line mint and ensured on connect; never projecting mutable online state or capabilities). [SalixEnv.StillfailDevices](../../systems/apps/salix_env/lib/salix_env/stillfail_devices.ex) makes one with `comma <server> <token>` (shown once), lists the Group's by reading the PG candidate ids followed by exact-key Device reads (never list-and-filtering the shared Group S3 device prefix), and removes one or all. Comma's still.fail plugin ([CommaWeb.PluginConnections](../../systems/apps/comma_web/lib/comma_web/plugin_connections.ex)) makes one for the installing member, and the CFT Agent Swarm still.fail page for the swarm's Group. A member pastes the line into the station's connects.
- No command environment: the station takes Tasks and answers for its chats, and refuses every other request (still.fail `station/src/comma/surface.ts`). Its Device projection has no environment (`SalixEnv.Control` `command_environments`) and says `device_kind` `stillfail` in `device.get` and `device.list`, so `env.*` refuses it locally and says what reaches it ([SalixAgent.Tools.Peers](../../systems/apps/salix_agent/lib/salix_agent/tools/peers.ex)), as do `station.fs`, `station.process` and `station.session`.
- Tasks: the station dials `/v1/connect` and speaks the Tasks protocol as a Comma station does (`task.invite`, `task.put`, `task.post`, `task.status`, `task.leave`, `task.hello`). A Task with no `model` runs the workspace's own default (the connect's model in still.fail); a Task that names a runtime takes one its `task_models` list, by runtime, with the model ids its profiles name, and a runtime listed with no ids runs that runtime's default (`SalixWeb.TaskStations.runs_runtime?/3`). A Task may name one station of the workspace (`runs_on {kind: station, device_id, station}`, the station id from the workspace's `stations` list that `SalixEnv.StillfailDevices` lists, at most 64): `task.invite`'s `start.station` carries it to the relay station, which decides whether that station takes the Task. Only a still.fail Device takes `station`; without it the relay station chooses. A Comma station's runtime listed with no ids runs nothing. Each Task is a still.fail chat whose people are the Task's. When inviting a team (CFT) `still.fail` station (no `meta.owner_user_id`), Salix attaches `start.memory = {"mode": "comma", "content": ...}` on the wire when non-empty ([SalixWeb.StationTaskMemory](../../systems/apps/salix_web/lib/salix_web/station_task_memory.ex)): a bounded (16 KiB UTF-8) snapshot of the Group Router's durable, non-scoped `/memory/` files (`index.md`, `semantic/{user,agent,people,glossary}.md`, and `semantic/environments/*.md`, excluding `/memory/scoped/*` and `/memory/episodes/*`) so the `still.fail` session receives Group context in addition to its own local team memory and skills. Personal Comma `still.fail` devices (which carry `meta.owner_user_id`) omit `start.memory` so personal `/memory/` is not sent wholesale to a shared station; the Router puts only the minimal task-specific background in the Task brief. `task.put` names a person author by `name` and `email` where the Group's product knows them (`SalixStore.StationMembers.member/3`), and a `task.post` may carry a `question`, which becomes the Message's question card.
- Statistics: on the same run the station sends the Stats index of its still.fail workspace, source `stillfail`: the usage and chats of the last 31 days of each station of that workspace, a person by their email where still.fail knows it. Salix holds the epoch and revision in `salix_stillfail_stations` ([SalixStore.StillfailStations](../../systems/apps/salix_store/lib/salix_store/stillfail_stations.ex)), and the rows under `station_id` `stillfail-<device>`. A Station keeps those on its own row; such a Device has none, and a Station row would put it on the roster. A run proves no station key, so Salix takes its pages as the Device's only when the Device says `device_kind` `stillfail` ([SalixEnv.StillfailDevices](../../systems/apps/salix_env/lib/salix_env/stillfail_devices.ex) `station/1`).
- Chats as station-hosted Tasks: the station also sends those chats as a Task index (`task.index`, held in the same record), thread `<thread>` on its own station and `<thread>@<station>` on another of its workspace, a chat waiting for its person as `needs_review`. A row also says what the chat asks of whom: `attention` (`need`: the agent stopped and waits for a person; `done`: it finished and the person has not read the result; `failed`: its last turn failed; absent when it asks nothing), `waits_for` (the emails of the people it concerns now, at most 8), `note` (the agent's own line, at most 300 characters) and `url` (`https://`, opens the chat in still.fail). A row says `router: true` when Comma's Router wrote a message in the chat. The Router's and its Workers' `im_api.internal.station_task.list` returns them (all rows, `router` too, with the still.fail workspace's name as `workspace_name`) and filters by `attention`, `waits_for`, the Device (`device_id`: one workspace) and words of a title, note, or chat link (`query`). Personal Comma member clients do not list `still.fail` index rows (Station Task index, above); CFT and Router backend tools continue to read and interact with them (`task.read`, `task.say`). They are the Group's station-hosted Tasks like a Station's (Station Task index, above): the Router and its Workers read one (`task.read`) and only the Router writes in it as itself (`task.say`); the still.fail station answers for a chat of its home workspace on its pages, on another of its stations over its mesh, and refuses a Slack or Feishu chat.
- Router: `station.list` returns the Group's still.fail stations apart from the roster (`stillfail_stations`: device id, name, workspace id, whether connected, `task_models`), with a note that leads to `im_api.internal.station_task.list` and `im_api.internal.usage.query` (source `stillfail`, `device_id` for one workspace), the chat tools on a task id, and `im_api.internal.task.create` with `runs_on` `{kind: station, device_id}` ([SalixAgent.Tools.Stations](../../systems/apps/salix_agent/lib/salix_agent/tools/stations.ex)). They take no `env.*` or `station.*` call. A Group with still.fail stations and no roster offers `station.list` too (`CommaWeb.Stations.offered?/1`). Workers read the chats and usage as the Router does (one of its Tasks is often where the reading is done); they do not write in the chats. Anyone who can talk to the Group's agents, member or not, may have the Router list them, read their chats and usage, write in their chats and give them Tasks (Jinfei Yang, 2026-11-16): `station.list` returns them to a requester who is no member, with `stations` empty and `stations_unavailable` saying why, and the chat, usage and Task tools do not check the requester. The Group's own Stations stay a member's.
- Comma's Settings › Devices: the Device's projection says `device_kind` `stillfail` ([Comma.Devices](../../systems/apps/comma_core/lib/comma/devices.ex)), and the installing member's list shows it as a still.fail station: still.fail's mark, connected or offline, the models it reports (`task_models`), and Disconnect, which is the device removal. It has no access value and answers no coding-agent probe: both are refused with `unsupported_for_kind`.
- Lifecycle: removing the Device (uninstalling the plugin, removing it on the CFT page, its expiry) revokes its credential and deletes its record and rows ([SalixEnv.ConnectorTokens](../../systems/apps/salix_env/lib/salix_env/connector_tokens.ex) `remove_device/1`).

The Comma station ([systems/station](../../systems/station/README.md)) began as a fork of still.fail's station, with the Connector built in: the same program is a Station to members and a Connector to Salix.
It adds no entity. It connects to Salix with WebSocket or HTTPS, and to other stations and to client apps with iroh: `comma/mesh/1` ([@comma/mesh](../../clients/packages/mesh/README.md)) for client cores, with the member credential above.
Salix is a relay for those iroh connections ([StationRelay](../../systems/apps/salix_web/lib/salix_web/station_relay.ex)): a station that proves its iroh endpoint id on its Connector run sends packets in binary frames, which Salix forwards to the runs carrying the named endpoint in the sender's Group. Which goes first is the control plane's (`COMMA_STATION_ROUTE_POLICY`, sent with the relay URLs, for a desktop's station and clients): `salix-first`, the default, ranks Salix with direct paths and races them by round trip, with an iroh relay as the backup; `relay-first` goes direct, then an iroh relay, then Salix. A running endpoint keeps the policy it bound with: the station and clients read `route_policy` only at bind, so a configuration change moves nothing already open and needs a rebuilt endpoint. A station with several Workspaces has one endpoint, which goes `relay-first` only when every run present at bind says so. Under `relay-first`, a local test found Salix took over about 30 seconds after the iroh relay went down, as the path has to go idle first, and an open connection did not move back within 60 seconds of the relay's return; a new connection takes the relay. Packets are bounded before each socket: a station or client holds about 128 KiB it has not written (a client's check can pass that by one packet), and Salix puts a packet in a socket's mailbox only with fewer than 128 messages waiting there, on the socket's own node, and drops it otherwise. That bounds the backlog; it does not put control first. Packets, heartbeats and answers share one WebSocket and TCP connection, and a control message waits behind what is already queued, including what TCP holds. The phones' carrier (`carry.rs`) has no such bound yet. A Salix node also has a budget over all its relay connections, in bytes and packets (`COMMA_STATION_RELAY_NODE_BYTES_PER_SECOND`, `COMMA_STATION_RELAY_NODE_PACKETS_PER_SECOND`), charged before the lookup and per carrier, and it sends to other nodes without waiting on the distribution channel, dropping when that is busy. The default, 2 MiB/s and 2,000 packets a second, is an experiment's value, not a measured capacity, and applies to all relay traffic, not only a desktop's. The budget is counted over aligned 250 ms windows, so traffic either side of a boundary can pass two windows' budget. `bin/comma rpc 'SalixWeb.StationRelay.halt()'` stops all relay packets on every node, on open connections too, and leaves the Connector and requests running; `resume()` undoes it, and `COMMA_STATION_RELAY_STOPPED=true` holds it across a restart. A Gate that is not reading has no cap of its own: it grows at the rate the budget lets through. A station in several Groups (a desktop signed in to several Workspaces) registers on a run in each, and sends a peer's packets on the run it last heard that peer on. The packets stay end-to-end encrypted; a registration lives only as long as that run's socket.
A member's client app reaches its Group's stations the same way through the client relay socket ([ClientRelaySocket](../../systems/apps/comma_web/lib/comma_web/client_relay_socket.ex)): it asks with its session for a one-minute, single-use ticket (`POST /v1/comma/workspaces/:id/station-relay`, a one-time credential), connects with it to `GET /v1/comma/station-relay`, and proves its endpoint id over the same challenge. The socket ends when the member leaves the Group, after three silent minutes, or after an hour.
How each of the client's connections runs now (direct, an iroh relay or Salix) is shown on the computer's card in Settings → Devices and in a screen's panel; it is not stored.

A desktop's own station has no roster row and no cloud.json: a key has one row, in one Group, and a roster row shows a station to every member. With Settings → Debug → Computers over the mesh on (on by default since defaults revision 2, which also turned on a saved off; read when the app starts), the instance file says `mesh`, and the Connector run asks with its proof of the key (`relay_register` with `mesh`). Salix answers that Group's workspace ids, credential keys, revocations, relay URLs and route policy, and the Device's owner ([SalixWeb.StationPlace](../../systems/apps/salix_web/lib/salix_web/station_place.ex) `device_mesh/1`, `Comma.Stations.device_mesh/3`), and nothing while the owner has no role in the Group or a read-only one. It listens before it reads, and sends the same again as `station_mesh`, numbered in the order the changes were heard, after a revocation or a key change; a run that cannot be told ends. The station hears none of this unless its own instance file asked, and an older number never stands over a newer one.
The station then binds its endpoint with `comma/mesh/1` alone, announced on neither the LAN nor the DHT: a connection opens through Salix, or a relay the client tries, and finds a direct path by itself. It keeps one set of these facts per run, so one key serves each Workspace the desktop is signed in to: a credential's `ws` picks the facts that judge it ([device-mesh.ts](../../systems/station/src/mesh/device-mesh.ts)). It admits only the Device's owner in that Group. A member credential of another member or a read-only member is refused. When its credential ends or its facts no longer admit it, the connection closes. A run that drops leaves what is open for 60 seconds, admitting no one new; past that it closes, and a client's view comes back by itself once the run returns, saying so meanwhile. It serves the computer's screens (`/screens`, `/screens/<id>/view`, [screens.ts](../../systems/station/src/mesh/screens.ts)) while its access is Full, `GET /overview`, and the owner's host-scoped Task routes (`/chats`, `/sessions`, `/threads`, `/jobs`, `/uploads`, `/events`, [comma.ts](../../systems/station/src/mesh/comma.ts) `servedToOwner`). Each device-mesh request carries the admitted Workspace's Connector host (`salix:<workspace>`), and the station isolates sessions, threads, jobs, SSE events, lent credentials, and `task_index` pages strictly to that host (fail-closed for other hosts and unscoped local rows). Machine-wide admin routes (Slack connects, updates, account management, host stats, previews) stay refused on device-mesh. Salix indexes an unenrolled desktop computer's Tasks per `(station_id, group_id)` under its owner's Device (`SalixStore.StationTaskIndex.apply_device_page/3`, rejecting enrolled/removed stations and inactive Workspaces) and returns them only to that owner across their devices (`list_for_members/2`), notifying only the owner's task-list streams on changes. Through Salix, a view asks at most 8 Mbit/s of its source, about half of a Salix node's default 2 MiB/s for all its relayed connections (QUIC's own bytes and bursts aside); it lowers the encoder's rate as acknowledgements fall behind. No screen of the Computer Use helper offers a preview (`peek`): a look must not wake the display. While it serves these views, the station tells its agents the same screens through its device connection (`screen_links`, Salix's `device.screens`, [links.ts](../../systems/station/src/screens/links.ts)): each with its `comma:screen/<device id>/<screen id>` link, which a Message line holding only that link shows as the screen's card. These are values of the Device, not entities. A Windows station serves its main display as the same `display` screen through `comma-desktop-screen` ([win-desktop.ts](../../systems/station/src/screens/win-desktop.ts), [desktop-screen.md](../../systems/station/docs/desktop-screen.md)). A station says in its connector's capabilities whether it serves a display on the mesh (`screen_view`); the Device's projection gives it, a value of the Device, not an entity. Every client offers a view by `screen_view`. An old or self-hosted server that does not send the field is a long-term case: the client core then infers it from the platform, an owner-approved compatibility policy (true for `darwin` or no known OS, false for any other OS; a true only lets the client try). A current server sends false for an old station that does not say the capability ([desktop-screen.md](../../systems/station/docs/desktop-screen.md)).
The station of a coding Task's sandbox can show its display on the mesh too (`SALIX_CONNECTOR_TASK_SCREEN`, set by the coding sandbox image), and asks Salix nothing for it. When the owner of the Task asks to see the screen ([SalixWeb.CodingSandboxes](../../systems/apps/salix_web/lib/salix_web/coding_sandboxes.ex) `show_screen/4`), Salix tells that station the same facts with the Task's owner in the Device owner's place (`SalixWeb.StationPlace.show_screen/2`), and again each time their client asks while it views. The owner here is the person whose Task it is (`SalixWeb.CodingSandboxes.screen_owner/2`): the person the sandbox was made for, else the Task's Comma owner, else the Comma user whose message the Router made the Task from (`source_refs.ifc_requester`, which only the server writes). A Task asked for by a provider user in a Slack or Feishu chat has no such person, and no one is shown its screen. Salix refuses anyone but the owner, and an owner with no role in the Group or a read-only one, and keeps no state, timer or subscription for it. What the station was told stands for three minutes from when it last heard; then it admits no one. That station serves that person its display to look at and nothing else: no view drives the display, the access setting does not apply, and no other route is served. A client asks with `POST /v1/comma/workspaces/:id/coding/sessions/:task/screen` (`coding.screen`), which answers the Device the sandbox runs as, and views its display as it views a computer's. Each view asks as it opens and again each minute while it is open, and keeps that station linked until it closes, as no Devices list names it. A client offers the screen to the Task's owner alone: the Task's run names them while the sandbox's station is connected and says it serves its display (`place.screen_owner`, with the sandbox's Device as `place.screen_device`), which grants nothing. That station also says while something is on the display (`screen_active`, among its connection's capabilities): a Session's runtime called a browser tool in the turn under way, and has neither closed the browser nor been steered by new person input since. Salix keeps what the station says with the sandbox's Device, and tells the Task's open streams once for each change (`SalixWeb.CodingSandboxes.station_said/2`); each stream then reads the Task's run again and sends it (`place.screen_active`). The owner's client floats the screen in a draggable picture-in-picture card at the top-right corner of the conversation pane (clear of the right-hand Task panel, hidden until its first frame arrives) while `screen_active` stands. It does not also wait for an active participant: a sandbox's Worker may report none while it uses the browser. The Worker's message that ends its turn (the station's post with `declared` `all_done` or `need_help`) takes the screen out of the conversation as it appears, before the station says `screen_active` ended. This adds no entity: the Task's owner and the sandbox's Device are the ones that exist.
The client core finds these stations in the person's own Devices (`station_id`), keeps a connection to each, and shows them apart from the roster (`ownComputers` of the `stations` topic). Every client with the mesh (the desktop app unless its Debug setting turns it off, the web page, and the iOS and Android apps) shows such a screen over the mesh, and says the computer is out of reach when the mesh does not reach it within 8 seconds; there is no other way to a screen. The Debug setting's Salix-only value binds the client's endpoint with no IP path and no iroh relay. The relays are `COMMA_STATION_RELAY_URLS` (`Comma.Stations.Config`), for clients and these stations alike; by default n0's public relays, as an empty list also says. Salix alone is the client's choice, in that Debug setting.
With the same setting the screen's panel also lists the computer's Android emulators and the phones its owner chose on the station's own adb (`android:<serial>`) and a Mac's iOS Simulators (`simulator:<udid>`), screen sources of the station, not Devices, starts its virtual devices and boots and shuts down its simulators, and a screen link in a message (`comma:screen/<device>/<screen>`) shows as a card with a look-only preview. The owner's phone choices (USB on or off, each phone shown, each phone offered to agents) are station config, not an entity ([devices.ts](../../systems/station/src/screens/devices.ts)). A Worker leases such a device through `env.android` in its `device` mode ([android-agent.ts](../../systems/station/src/screens/android-agent.ts)); the lease is the station's in-memory state, not an entity. The first lease of a phone in a Conversation needs a `computer_use_start` Capability Request (capability `android_phone`) that the computer's owner approves on its card there. A Worker leases a booted simulator through `env.screen` the same way ([simulator-agent.ts](../../systems/station/src/screens/simulator-agent.ts)); its first lease in a Conversation needs the same Capability Request with capability `ios_simulator`, and a person driving the simulator in Control holds the agent's input off.

### Local VMM disposal

A local disposal records the OS operator's accepted deletion of an exact local Environment or remote registration.
The Host store owns its immutable scope, replay fence, namespace checkpoints, and existing operation receipt.
The registration and Environment remain the resource identities. Disposal does not transfer cloud authority or replace their owners.
A generic operation has no durable target mapping. Resource rows can disappear during deletion, so they cannot preserve the replay fence.
The fence survives cleanup and restart. A new authorized installation uses new identities and does not inherit disposed data.
Implementation: [Host disposal store](https://github.com/AFK-surf/agent-vmm/blob/main/internal/host/store/local_disposal.go).

### Comma node settings and Shell creation

Settings > Devices presents the local node in the local device card and Workspace Workloads in a separate list.
Its device list holds only the signed-in user's own Devices that connected at least once; the Group's Cloud VM is a separate section ([Comma.Devices.computers](../../systems/apps/comma_core/lib/comma/devices.ex)).
This shared page adds no entity or lifecycle authority. Workloads without a proven device association keep their own owner status.
Computer access is a value of the device, not an entity: one `off`, `read` or `full` per computer, kept once by its station (`tools.access`, [device/access.ts](../../systems/station/src/device/access.ts)) and followed by both its device connection and its device tools.
Only the device's owner (`owner_user_id`) sets it, with `PUT /v1/comma/workspaces/:id/devices/:device_id/access` ([Comma.Devices.set_access](../../systems/apps/comma_core/lib/comma/devices.ex)); the 2-level `allow_operations` of clients from before maps onto it.
A station from before or the Go connector has two levels. It gets Read and Full as `allow_operations`; Off is refused with its upgrade reason (`station_outdated`, `device_needs_station`).
[useDeviceSettingsCategory](../../clients/packages/app/src/components/devices/useDeviceSettingsCategory.tsx) composes these views.
An owner has one Compute Environment, enforced by its tenant/owner unique index.
[ComputeNodeService](../../clients/apps/electron/src/main/modules/compute-node/index.ts) owns persisted node intent, binding scope, and read observations.
Native owns accepted local actions and their durable request receipts. Main projects those receipts without another result authority.

[AccountComputeNodeService](../../clients/apps/electron/src/main/modules/compute-node/account-service.ts) partitions intent by canonical backend audience and stable User subject.
Its Session generation fences each command, including queued work and A-to-B-to-A login changes.
Accepted late results remain in their original account partition. Historical records grant no authority without proof of their original subject, scope, and Host root.

[AgentVMMRegistrations](../../systems/apps/salix_store/lib/salix_store/agent_vmm_registrations.ex) owns the cloud request, claim ticket, Host binding, credential hash, and initial Shell relation.
Registration is the sole cloud identity for this relationship. The client request ID supplies idempotency within the existing product owner.
A request creates no ProviderBinding or Workload. The first claim binds the exact Host and its previously saved credential to that Registration.

The server returns public Gateway configuration. It stores only ticket and credential hashes, with no material exchange or delivery acknowledgment.
The claim preserves current enablement, including a stop accepted before the first claim.
BFT permits one live Registration per Project across Group changes. Comma permits multiple authorized Hosts within its Workspace Environment.

[Comma routes](../../systems/apps/comma_web/lib/comma_web/router.ex) use `/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations`.
POST creates or resolves the request through `Idempotency-Key`. GET `/requests/:request_id` resolves a lost response without creating another request.
GET `/:registration_id` returns the Registration projection, `work_activity`, and `shell_phase`.

The product status is `processing`, `ready`, `stopped`, `action_required`, or `removed`. These values do not replace connection or Workload facts.
Reads return no ticket or credential. Repeating authorization returns the same Registration without another descriptor.
POST `/:registration_id/retry` explicitly renews a pending ticket on that Registration. There is no lifetime retry counter.

POST `/:registration_id/enable`, `/disable`, and `/revoke` mutate the exact Registration under current product authority.
Comma checks the original subject, backend audience, and current Workspace permission. A historical delivery Session does not gate current management.

POST `/requests/:request_id/cancel` and request creation use the same product-owner lock.
Cancellation revokes the exact existing Registration. If the request is absent, cancellation creates its revoked Registration without a ticket, Host, or credential.
A late authorization resolves that same revoked ID and cannot issue a descriptor, binding, or Workload.

The response includes `host_bound`, so Main can distinguish an unclaimed request from an accepted Host binding.
A missing or unresolved HTTP response does not prove cancellation. Main retains unresolved local or cloud outcomes.

Headless installation (Linux arm64, or macOS on Apple silicon) uses the same Registration. Its delivery target records the authorized User or Session and product scope.
Comma and BFT expose command projections through `compute-nodes/agent-vmm/install-commands`.
[Headless](../../systems/apps/salix_store/lib/salix_store/agent_vmm_registrations/headless.ex) returns the public GET `/v1/compute/agent-vmm/install.sh` bootstrap.

The copy command supplies `<registration_id>.<ticket>`. The bootstrap posts it and the machine's platform (`linux-arm64` or `darwin-arm64`) to `/v1/compute/agent-vmm/registrations/install.sh`, never in a URL.
The Linux stage 2 runs as root (the bootstrap asks for `sudo`). The macOS stage 2 runs as the Mac user: it publishes the release's `Agent VMM Host.app` (or updates an installed Host of another release in place) and claims the Registration with the Host as that user's login agent.
Script reads do not claim the Registration or change its lifecycle.

Native saves the fixed Host identity and candidate credential before POST `/v1/compute/agent-vmm/registrations/claim`.
A pending first claim requires its fifteen-minute ticket. The same accepted candidate can retrieve public configuration after ticket expiry.
That replay still checks the exact Host, explicit revocation, and the seven-day credential deadline.
Ticket cleanup clears expired pending secrets and occupancy while preserving the request's idempotency fact.

The Server release descriptor selects the published `agent-vmm-host` package: Mac zip or Linux arm64 tar.
Each platform retains its release ID and transport digest. Missing Linux delivery does not disable existing Mac installation.
The Linux package uses the same native lifecycle owner for systemd and recovery. It adds no installer entity or login protocol.

Main resumes the saved native request within one continuation window of 45 minutes. One backoff timer per intent has a 30-second cap.
There is no attempt-count limit. An explicit Continue starts another window for the same saved action and request.
A failed removal cannot become an enable. A successful native receipt stops automatic command continuation.
When the exact first-claim receipt reports `invalid_ticket` or `ticket_expired`, explicit Continue can renew the ticket on the same Registration. It retains the native request, candidate credential, and Host identity. Background continuation does not renew tickets.
If the server refuses renewal, Main can only observe the original candidate through its saved claim; refusal does not authorize another Registration.
If connection observations are still pending, Main uses the same window and timer for read-only observation until ready or an actionable result.
Window expiry pauses those reads without changing the successful receipt or issuing another command. There is no per-Workload polling or second timer.
A failed first preparation pauses its window and offers Continue when this process proves that native was never called. Restart discards that in-memory proof.
Explicit setup after owner uninstall uses the existing shared-Host confirmation and preserve-data reinstall, then continues the original configure request. Background work cannot create a reinstall request.

Missing or unreadable receipts leave the result unknown. A readable saved configure request can be explicitly continued with the same ID; this does not declare its prior effects absent or complete.
Native converts a legacy receipt's missing target only from its exact protected plan or completion, preserving the original result and owner fences.
The native owner's exact-request `request_blocked` error stops local continuation without proving a Registration target, reset completion, or cloud revocation.
Main retains the request and binding. The user can explicitly disconnect that cloud connection before a new setup.
A missing local Registration, expired credential, or Host reset does not authorize automatic replacement.
Main offers credential recovery for the known Registration. It does not automatically reset data or create another Registration.

The UI preserves the current reason and applicable action after refresh or restart. Initial Shell state does not gate connection enablement.
Fixture tests prove these projections. Acceptance of the Host connection requires the real Native and Gateway boundary.

Recovery uses the original Host root, including when its local Registration row is missing.
Main supplies current Session authorization to native through protected stdin. The credential and proof remain outside renderer state and command arguments.
POST `/:registration_id/recovery/challenge` binds the replacement credential hash, audience, subject, current Session, Workspace, Registration, revision, nonce, and expiry.

POST `/:registration_id/recovery` verifies that proof and replaces the credential on the same Registration.
Recovery renews its seven-day deadline and fences the old control connection. It preserves enablement, policy, Workload identities, and data.
A replay with the same accepted candidate returns public configuration without another replacement or deadline renewal.

Comma retains the original subject constraint. BFT checks current Project management and exact Runner or organization ownership.
Local explicit revocation or disposal, and cloud revocation, reject recovery. Recovery does not restore disposed data or revive revoked Registrations.

`Registration.authorization_expires_at` is the sole durable seven-day credential deadline. AgentVMM and the server clock own it.
A valid authenticated Host hello or observation renews it before expiry. A new credential accepted through root proof starts another seven-day period.
User login and settings reads do not renew it. Session expiry ends only that Session's capability.

Observation drops unknown or contradictory fields. An unusable observation stores no health data, but its valid authenticated contact still renews authorization.
The deadline prevents a stale Host credential from continuing cloud commands indefinitely.
After expiry, authentication, placement, command claim, and runtime Session admission reject the old credential with `authorization_expired`.

Expiry does not revoke the Registration, retire Workloads, remove local data, or prevent authorized credential recovery.
Accepted result settlement retains its original owner without new command authority. Existing revoked records remain revoked.

Only explicit revocation seals the exact Registration for cloud retirement.
[The settlement worker](../../systems/apps/salix_store/lib/salix_store/agent_vmm_settlement_sweeper.ex) cleans at most 32 expired pending tickets per pass.
It settles at most 32 due Commands per pass and resumes explicit-revocation retirement.

Retirement uses at most 32 indexed queries and 32 Workload transactions per pass. Its Registration, Binding, Allocation, and Workload pages include empty branches.
A full tour scales with retained history.
Each visited Workload cancels at most 32 never-delivered Commands and closes only its current-generation runtime.
Retirement uses Workload then Allocation locks and a resumable cursor. Busy owners remain for a later pass without immediate retries.

Allocation `released` ends cloud allocation authority. Its operation outcome and physical observation remain independent.
Shell deletion `cloud_retired` ends cloud execution management with `local_data_deleted=false`. It never projects as `deleted`.

Workspace owners can rename metadata during cleanup or retirement. Rename keeps owner admission and changes no deletion or Host authority.
Business Workloads retain identity, owner relations, and service references. Their provider becomes unavailable.

Sent Commands, accepted inputs, and unknown outcomes retain their settlement facts and cannot replay.
Cloud closure does not prove that local children stopped. The OS operator can dispose the exact Environment or Registration under local authority.
New Registrations cannot inherit old Commands. Other Registrations, user data, and PersonalMesh remain outside retirement scope.

[LocalComputeOperator](../../clients/apps/electron/src/main/modules/compute-node/local-operator.ts) projects bounded local metadata and submits trusted operator confirmations.
Cloud mapping requires current Workspace read permission and the exact Registration, Allocation, and generation. Read rights do not imply write rights.
The visible resource page reads at most 32 environments, one disk summary, one optional receipt, and one cloud mapping batch every five seconds.
The Guest supplies physical image/runtime, build-cache and pool-private categories from local quotas. Missing categories remain unknown.
Its Runtime owns bounded cleanup of canonical image roots after grants and accepted-operation pins end. Shared content follows containerd references.

Cached environment bytes have a fifteen-second freshness limit and exact boot, namespace, and generation checks. Missing values cause no Guest probe.
Manual Workload reads contain at most 32 items and current owner phases. They add no per-environment polling or automatic pagination.
A `meeting_runtime` Workload becomes `ready` from runtime readiness. Other Agent VMM Workloads require a ready Allocation and running container at the current Host connection epoch.

`problem` is null or `{code, retryable}`. It reports the current generation's last reconciler error without changing the phase.
Its fixed codes are `capacity_unavailable`, `image_unavailable`, `runtime_instance_changed`, `host_unreachable`, and `other`. It contains no raw message.
An Agent VMM Workload location contains `registration_id` and its Comma `device_id`, or null when unavailable.
Each page reads those Devices in one batch.

Confirmation fixes the current Workspace and Registration. Main rejects a changed binding before drain or removal.
`refresh` coalesces reads without installation, repair, or desired-state changes. `state.get` returns a snapshot.
Connection, admission, readiness, and work activity remain independent. An unknown result cannot prove success or stopped children.

Main reads activity through the Comma Registration GET under current Workspace permission, original subject, and backend audience checks.
It does not send a Comma Session credential to the tenant API. Failed activity reads remain unknown. A genuine product 401 still invalidates the Session.

Disabling drains this Registration's allocations. Removal revokes the exact cloud Registration and uses native to stop its environments into Retained.
Main reports removal complete only after cloud revocation and successful native completion, or proof that the canceled request never reached native acceptance.
A failed or unreadable boundary retains the unfinished action. An explicit new setup follows completed removal and uses a new request.

Retained preserves private volumes and writable layers. Confirmed local disposal or authorized Shell deletion removes only its accepted data scope.
These paths preserve the shared Host and other Registrations. Re-enabling does not promise restoration of previous work.

[ComputeWorkloadDeletion](../../systems/apps/salix_store/lib/salix_store/compute_workload_deletion.ex) owns the Shell deletion value on Workload.
It retains the request, exact Allocation generation, Registration, and Host revision. It adds no resource or task identity.
Deletion closes ordinary input admission before cleanup. Accepted work and unknown outcomes remain with their existing owners.

An unknown outcome does not hold deletion. Its owner keeps it and never replays it.
A shared Allocation or business reference rejects Shell deletion. The existing Registration Command transports only the accepted Allocation scope.
Host disposal saves its namespace mapping and replay fence before physical cleanup, including across reconnect and restart.

A discarded container or missing resource row cannot prove completion. Physical completion requires the exact Host disposal receipt or proof that creation never dispatched.
Explicit Registration revocation permits cloud retirement with local data unconfirmed. Credential expiry does not start retirement.

`Workload.owner_ref` relates the Workload to its existing meeting owner. SalixMeet writes it at placement without another identity or mutation authority.
Legacy meeting relations derive once from the exact tenant/meeting Workload ID and current Group projection. Unmapped legacy owners remain unknown.
Hot reads do not scan meeting state. Agent and service references use existing indexed bindings, at most 32 each per explicit detail read.

The Workload and creation association remain after cleanup. `Registration.initial_workload_id` records the existing initial Shell relation.
Salix creates that Shell idempotently after the first authenticated ready connection. Initialization returns the same Shell after deletion without a replacement.
Legacy retained data without a proven mapping remains pending. Explicit revocation permits cloud retirement without proof of local data deletion.

`Allocation.dispatch_protocol` identifies the Registration Command creation path. `Command.delivery_started_at` preserves the immutable dispatch fact against older writers.
Only that path without dispatch evidence can complete deletion without Host cleanup. Historical allocations require exact Host proof.
A pre-acceptance revision rejection refreshes only the matching Allocation generation. An accepted receipt keeps its original request and revision.
A Host without `allocation-disposal-v1` reports `host_update_required` without stopping independent work.

These transitions preserve retained TLA+ Session acceptance and native-evidence abstractions. Runtime regressions cover deletion and credential admission.
An unavailable Host prevents any physical deletion liveness claim.

[Comma.Compute](../../systems/apps/comma_core/lib/comma/compute.ex) authorizes every creation and indexed request lookup.
`Workload.creation_request_scope/id/input` associates a client creation request with its canonical input. These values grant no authority and create no entity.
[Compute](../../systems/apps/salix_store/lib/salix_store/compute.ex) commits that association with Allocation and Workload in one transaction.
The unique scope/request index prevents duplicate placements. Same input returns the same objects, including after a lost response. Changed input returns a conflict.
A deliberate additional Shell uses a new request ID. Existing records and volumes are not merged or deleted. Associations remain with their Workload records.
Published clients without a key keep their original creation contract. New clients always send one, with no keyless fallback.
The client persists only one unconfirmed request per backend/account/Workspace before dispatch. Reload checks it without automatically replaying creation.
[Settings](../../clients/packages/app/src/components/devices/useDeviceSettingsCategory.tsx) show This Mac and named Workloads through the shared settings components. Creation, details, rename, and exact deletion use the existing owners.
Workload pages contain at most 100 items. A visible page observes one Workspace page at five-second intervals for at most 60 rounds.
Each round uses at most one page read and one exact request lookup. Hidden pages stop. Reaching the observation budget does not cancel work or declare failure.

`Workload.runtime_update` was the image update operation of External Runtime Workloads. Updates are retired; a stored active phase still pauses that Workload's input ([ComputeWorkloadUpdate](../../systems/apps/salix_store/lib/salix_store/compute_workload_update.ex)).
The `external` runtime image class and its `external.codex`, `external.claude` and `external.pi` templates are removed. A stored `external_worker` Workload remains readable and appears in default lists while it needs recovery or cleanup. When the reconciler meets a Workload whose template is no longer in the catalog, the Agent VMM provider makes no allocation, image or container request, and the claim is parked once as action-required `runtime_template_retired` with no timer retry; a running container and its volume are left as they are. Starting a deletion clears the parked claim, so deletion still runs.
An authorized Workspace member deletes a stored `external_worker` Workload like a Shell: the Host disposes its allocation (container and volume). Its leftover `external_worker_bindings` and `external_worker_operations` rows are not owners and are removed when the deletion starts; a Shell's binding still blocks its deletion.
`comma-release` no longer publishes an external catalog. The `compute_runtime_release` table keeps its stored row; no code reads or writes it.

Compute Runtime authentication, control, and migration reuse the authorized exact
Runtime Instance target. They do not add a remote Host proxy or a second Workload
owner. Authentication keeps its credential target lock. Quiet and migration retain
their own operation owners and recheck the exact target after each live RPC.

Current naming has an important exception:
SalixEnv.Control.get_environment and list_group_environments return Devices.
get_command_environment selects an environment inside a Device.
The transient [ExecutionTarget](../../systems/apps/salix_store/lib/salix_store/execution_target.ex) value distinguishes DeviceEnvironment, DeviceRuntime, and ComputeWorkload.
It carries existing IDs only. Each existing owner retains authorization and current-route resolution.
Do not infer a new entity or a Compute relationship from these historical method names.

The existing Connector credential owns initial-registration expiry and its committed registration timestamp.
These fields add no identity or supervisor. [DeviceInstall](../../systems/apps/salix_env/lib/salix_env/device_install.ex) asks for local consent before first contact.
[ConnectorTokens](../../systems/apps/salix_env/lib/salix_env/connector_tokens.ex) retains revocation and registration admission.
The BFT Runner installer selects its platform artifacts through [ConnectorInstall](../../systems/apps/salix_store/lib/salix_store/connector_install.ex).
The BFT Runner starts no Connector; it maintains the Agent VMM Host.
Cloud installation links issue the same Connector credential from the current Group Compute device and connector IDs.
They do not grant tenant API keys or create another device identity. Non-runtime Go bootstrap preserves the original HOME.

### Group Compute lifecycle

A Group owns its default Cloud VM Workload and can use a separate Station Workload in an authorized Host Environment.
Each location retains its own Workload and Allocation. These relations reuse existing identities and tables.
Workload owns device associations, active operations, archives, runtime installation intents, billing timestamps, and bounded transition state.
Allocation and ProviderBinding own Cloudflare resource and Worker release observations. Account bindings retain their existing owner and credential references.
Device inventory remains a capability projection. Deleting or disabling an Agent does not release the Group environment.
Group deletion or explicit Group release owns that decision, including when no Agent remains enabled.

[Compute](../../systems/apps/salix_store/lib/salix_store/compute.ex) commits Group operations under row locks.
The SQL commit acknowledges activity admission. Caller loss does not remove accepted operations or release intent.
Gateway WebSocket attempts retain their exact Sandbox and Container profile in the existing Workload activity.
Definitive connection failures settle their own attempts. Uncertain handshakes coalesce into one pending start per location.
A successful connection or ready response settles those pending starts, without clearing active requests or another location's claims.
Claims do not expire by age. Historical targetless attempts require exact operator repair.
Confirmed disposal removes qualified claims for that exact location and generation, up to the sealed control revision.
Lifecycle clients retain the operation's Workload ID and generation. Control preparation and claim admission compare that owner under the Workload lock before granting a permit.
The existing discard receipt records the stopped carrier. It does not prove request effects succeeded or inputs were never sent.
Other locations, legacy claims, and non-Gateway operations remain outside that disposal.
The Workload projects a fixed Cloudflare control permit from its existing operation and generation.
The Sandbox DO enforces that permit and stores one pending carrier command. It does not own lifecycle or data disposal.
Connector admission history and execution seals survive restarts. A sealed carrier can settle only its qualified, exact-location claims.
[ComputeReconciler](../../systems/apps/salix_env/lib/salix_env/compute_reconciler.ex) selects Cloudflare and VMM through fixed provider branches.
One indexed cursor and bounded claim page serve both providers. CloudVM retains settings only.

Each node can start a background Compute scan round on its existing five-second cadence. Task completion can continue only an active persisted round.
Completion keeps the periodic deadline. A peer that clears the round prevents stale completions from starting another round.
One tagged timer per node serves both paths, with at most four provider tasks per node.
The explicit `sweep/1` operations API can start one round per call and continue it within the requested attempt limit.

A round uses a fixed high watermark and stable `(tenant_id, workload_id)` order. Workload timestamp changes cannot move earlier rows ahead again.
The watermark reads only Workload and Environment keys. Each candidate query checks full provider eligibility and returns at most 128 eligible candidates.
Claims retain lease, retry, and action-required behavior.

The existing per-page tenant cap is not strict fairness. A finite, unchanged key universe reaches later tenants despite timestamp changes in earlier tenants.
Progress requires successful database access and available task slots. Later eligibility changes remain covered by subsequent rounds.
Background selection skips a locked shared cursor and waits for normal cadence. An exact Host wake keeps the blocking cursor lock and serial claim path.

An empty Host wake hint cannot start a global round. Ready Group Workloads remain eligible for archive, metering, and recovery checks.
Missing, stale, or expired shell sessions recover even when the Host connection epoch has not changed.
After all nodes update, the residual round finishes before a fresh stable-key round. Existing timestamp columns need no schema cutover or shutdown.

[Cloudflare](../../systems/apps/salix_web/lib/salix_web/compute_providers/cloudflare.ex) implements provider operations and projects Group Workload facts.
There is no CloudVM RecordActor, source-read fallback, or second scheduled sweeper.

[ComputeMigration](../../systems/apps/salix_store/lib/salix_store/compute_migration.ex) transfers at most 20 legacy source objects per page.
The existing release handoff runs after old writers exit. Each transaction commits mapped facts and its cursor together.
Unknown durable fields or unresolved transitions stop admission. Source objects remain available for forward repair.
The existing cutover marker admits Group reads and writes after the final page. It does not admit provider destruction.
After admission, a repeated handoff cannot overwrite the new writer. Local empty-store bootstrap must first prove an empty source.

Completed provider cutovers remain readable as historical Workload facts. New Group VM
Workloads use Cloudflare. The Workload remains the archive and runtime authority.
Cloudflare Group disks are temporary, disposable Agent environments under the [Cloud VM data policy](../compute-devices.md#cloud-vm-data-policy).
Archive and restore are best effort. After the restore budget expires, the reconciler checks for completed restoration, then requests exact owner-led disposal.
Confirmed disposal advances the generation. Later demand starts an empty VM. A pending destroy retains its operation for bounded reconciliation.
Central Salix data and unknown execution outcomes retain their existing owners.

Cloudflare archive admission checks accepted Session demand, active operations, installation, and selection holds.
The shared Connector owner confirms quiet and fences new work. A transactional native-state snapshot retains dormant Session identities.
Each native quiet attempt has a 90-second budget, including ownership waits and native writes.
Salix and Gateway allow 100 seconds for the control transport. The archive token lease is separate from this execution budget.
Quiet inspects one 32-Session page at a time, with at most four concurrent native checks or drains.
Workers join before the page releases admission fences. A failed quiet check stops that archive attempt.
It does not revoke approved local disk disposal.
These bounds do not promise successful quiet for an arbitrary number of slow Sessions.
The archive retains files, credentials, permissions, and internal executable links. External links and unsupported entries fail closed.
Older Connectors retain the 64 MiB compressed and 32 MiB per-file archive limits.
New Connectors export up to 4 GiB in 4 MiB parts directly to R2 with Salix-signed URLs.
Older archive generations remain in Salix S3 until a later archive replaces them.
Restore can use a complete Salix S3 copy of the same generation when R2 is unavailable.
The Workload records the archive generation and queues old or failed generations for bounded cleanup.
The current Connector retains the 16 GiB expanded bound without a total entry limit.
Older Connectors can still reject 100,000 entries until the migration upgrades them.
Full-disk Group archives retain installed dependency trees, including local edits and mixed user files.
Fault recovery uses the same archive operation, manifest, pointer, and previous generation with `scope=recovery`.
That exporter omits Agent workspaces, managed dependency packages, and workspace sweep archives.
The Connector retains exact native continuation and credential paths, including paths inside an omitted tree.
Other files use the full archive selection rules. Export requires quiet and acknowledged runtime events.
Those archive requirements do not establish a local-disk retention guarantee.
The recovered Agent receives a notice about omitted data. Normal idle archives retain their full scope.
Installation declarations and directory markers cannot authorize omission. Existing approved cache omissions remain.
Workspace sweep archives retain their separate scope. Historical omitted archives still consume their saved restore intent.
Best-effort installation cannot prove recovery of bytes omitted from an old archive.
[Connector archive selection](../../systems/station/src/connector/archive.ts) implements this distinction.

A Group VM retains bounded dependency installation declarations without new omission or restore intent.
A missing source directory removes its declaration before export. The Salix managed runtime and credentials remain archived.
Historical omitted declarations can rebuild after wake without delaying Device readiness. The Agent can stop that installer and use the normal shell.
A limit error stops the archive attempt. The Cloud VM data policy permits a subsequent exact owner reset.
Restore imports an archive only into a Connector with no active connection. Archives never carry or restore the legacy External Session state directory.

After archive persistence, the exact quiet token permanently fences the old process before provider destruction.
An uncertain release or destruction retains the archive and interrupted transition. It cannot reopen input against a stale checkpoint.
Idle and image-release archives support explicit pre-commit cancellation. Age alone does not transfer archive ownership.
Container image releases use the same archive path before stopping active Group Containers.
The image release ignores Containers without a business Workload association. Their disks are disposable during image replacement.
Group release retains the stopped Workload and its archive.
An interrupted wake keeps its Workload operation until the reconciler resumes it or reports a bounded recovery error.
An explicit [restore retry](../../systems/apps/salix_env/lib/salix_env/compute_reconciler.ex) compares the exact wake, archive, target, control permit, phase deadline, and parked claim under the Workload lock.
It starts one new bounded episode without changing those identities or clearing Gateway claims. Automatic retries do not renew it.
A restore runs only in a Container's start, before its station. A Container whose restore did not finish is replaced.
Creating an Agent or turning on the Group's Cloud VM switch does not create a Group VM. An authorized `cloud_vm.start`, or a command for the exact default Cloud VM environment, creates the Group Workload on first use. A Task for the Cloud VM's station creates or wakes the Group Workload too, through the station's giving ([SalixWeb.StationTasks](../../systems/apps/salix_web/lib/salix_web/station_tasks.ex)). Read-only Device discovery projects that default identity before creation, then projects it from the Workload while its Connector is offline. Discovery does not create the VM.
The image release fence permits a restricted archive repair connection to the exact archiving Container.
It also permits exact non-starting confirmation and sealing of a waking target.
The current recovery path uses admission proof or a quiet full checkpoint before destruction.
These implementation checks do not revoke the product-approved disposable-disk scope.
A destructive reset must fence the old carrier and keep unknown effects unresolved.
It must not restore old pending execution as current work. Central Sessions and accepted queues remain under their owners.
The release fence still blocks new starts until publication completes.
Local tests do not prove cloud-provider progress.

### Cloud VM stations

Retiring. Platform-managed execution uses an L4ES [sandbox](#coding-sandboxes). The Cloudflare Cloud VM, one long-lived VM per Group with an archived disk, is retired in a later release, and nothing new is built on it. A Group created where sandboxes are set up never has one (`cloud_vm_retired` on the Group record), and where the deployment says so (`SALIX_CLOUD_VM_RETIRED` on, the cutover release) every Group's is retired (`SalixAgent.Sandboxes.cloud_vm_retired?/1`). Retirement remains in force when L4ES configuration or its signer is missing. There it is retired already: a Task, a Worker binding or a Group default that names `{kind: cloud_vm}` is refused (`cloud_vm_retired`), a retired Cloudflare VM is not woken or made again, and a sandbox stands in its stead ([where a Task runs](../agent-runtime.md#where-a-task-runs)). `cloud_vm.start` is not offered, `env.exec` to a retired Cloudflare VM answers `cloud_vm_retired`, the Task watch sends the Router to a sandbox Task (not for a VM on an Agent VMM Host, `SalixAgent.Sandboxes.group_vm_retired?/1`), and notices 66 and 67 tell Routers. No product place picker offers it; Devices pages and the admin show it while its Workload is not archived (`SalixAgent.Sandboxes.cloud_vm_shown?/1`). The release that turns the switch on converts what names the Cloud VM, closes its open Tasks with a notice, and stops each Cloudflare Workload not archived ([SalixWeb.Migrations.CloudVMCutover](../../systems/apps/salix_web/lib/salix_web/migrations/cloud_vm_cutover.ex), [Cloud VM cutover](../agent-runtime.md#cloud-vm-cutover)); Cloudflare's teardown releases a VM with no container without an archive. `SalixAgent.Migrations.DefaultTaskPlaces`, which wrote Cloud VM defaults, derives none for a retired Group. The Group VM on an Agent VMM Host (the Group Workload's provider is `agent_vmm`, `SalixStore.ComputeGroupStation.group_vm_on_vmm_host/1`) stays as a VMM Station: the cutover names it in the Group's default place and Worker bindings as `{kind: station, device_id}` with its device id, and leaves its Tasks. Placed so, a Task is kept while the VM is not connected and the VM woken, as for `{kind: cloud_vm}`. Comma's place pickers offer it in that form, under the Cloud VM's name, where its Agents page names the device (`task_place.cloud_vm_station`, [CommaWeb.SalixClient](../../systems/apps/comma_web/lib/comma_web/salix_client.ex)). A Task there that cannot move keeps the VM's own options. BridgeForTeams's swarm settings name that default the Cloud VM. A Host registered for a Group whose Workload is on Cloudflare, or that has none, does not count: the VM's device names that Workload, and its station form is refused as the Cloud VM is. This entry is the contract elsewhere ([execution environments](../compute-devices.md#execution-environments)).

The Cloudflare Container runs the Comma station, the same station a person's machine runs.
It connects out to `/v1/connect` with its Workload's connect credential
([WorkloadCredential](../../systems/apps/salix_store/lib/salix_store/compute/workload_credential.ex)),
which names the Workload and its generation and ends with that generation; a reset advances it.
[Connect](../../systems/apps/salix_web/lib/salix_web/connect.ex) registers the connection as the Group's Cloud VM device, on the VM's own transport.
The Gateway starts, keeps alive and stops the Container; nothing reaches the Container through it.
The station is not a Workload runtime identity, Worker or Task entity: it is the Group VM's Device.

A Task that runs on a station names it (`runs_on`) and may choose its runtime, model and reasoning effort (`model`, a runtime Model Choice among the station's `task_models`).
[StationTasks](../../systems/apps/salix_web/lib/salix_web/station_tasks.ex) tells the station of the Task with those values; the Group's Cloud VM is started or woken first.
Once the station has a delegation, Salix asks it where its Session of the Task stands (`task.status`: running, waiting, idle, cannot start, gone), so [StationTaskWatch](../../systems/apps/salix_im/lib/salix_im/station_task_watch.ex) can tell a long turn from a Worker that stopped without a result, remind it once and then tell the Router with the Worker watch's Messages; the status is read, not kept.
The watch lives in the Task's owner, started on demand. After a node start or placement change, each node's [StationTaskWatchRecovery](../../systems/apps/salix_im/lib/salix_im/station_task_watch_recovery.ex) starts again, from the station rows, the owners of the active station Tasks placed on that node; it owns nothing and adds no entity.
The station picks the account that serves the model from its profiles.
Salix lends a Cloud VM's station the workspace's accounts as profiles over the station's share protocol
([StationProfiles](../../systems/apps/salix_web/lib/salix_web/station_profiles.ex)): Claude and Codex subscriptions, and Anthropic API keys.
Salix also lends them to a member's device station, such as the desktop app's station for one workspace, after its Connector run proves the station with `relay_register`.
It sends no placement and no platform model there. The owner must have a role that may enroll a station (not read-only); else the list is empty and `share.*` is refused. A workspace with no accounts sends an empty list.
A subscription's login and renewal stay with the AccountPool; the station borrows a short-lived token for each process it starts.
An API key's profile carries its key.

Archives move over the station's connection ([DurableArchive](../../systems/apps/salix_web/lib/salix_web/cloud_vm/durable_archive.ex)).
The station packs its root, with consistent snapshots of its databases, as tar+zstd into R2.
A wake writes a manifest of the archive's signed part URLs to R2 and starts the Container with one signed URL of that manifest.
The image unpacks the archive onto the empty disk, then starts the station.
The station therefore says hello with its own key, place, Sessions, and Task progress. A Container that cannot restore exits and starts no station.
Cloudflare links `/home/sprite` to `/workspace/.salix/sprite-home` to retain migrated entry paths.
The station's databases live under `/workspace/.comma/station`, so the archive carries its chats.
Central Salix Sessions, queues, and account credentials are product facts. Cloudflare disk copies are disposable under the Cloud VM data policy.
Targets share the Group VM trust domain. They are not separate hostile-code sandboxes.

[GroupStationLifecycle](../../systems/apps/salix_web/lib/salix_web/group_station_lifecycle.ex) owns idle eligibility, refusal backoff, wake intent and selection holds for Group Stations on Cloudflare and Agent VMM Hosts. Selection holds last at most 30 seconds.
Compute owns whole-resource archive and wake. These fields do not create another VM or Task entity.
The existing Session work projection supplies conservative runnable demand. Human-action waits do not require an active VM.
The station parks for an archive only while no request, process or chat is busy.
Idle suspension retains the station's chats. Dispatch wakes the same VM.
See [local setup](../development.md#cloud-vm-stations).

### Coding sandboxes

By owner decision (2026-12), each writable Comma member uses one shared L4ES sandbox per Group by default (`runs_on {kind: sandbox}`).
Collaboration Groups, external requests without a writable Comma member, and Tasks that select an explicit `account_id` use isolated Task sandboxes.
Concurrent Tasks that use the same repository branch use separate sandboxes.
Existing Task-owned Workloads keep their identity and disk. The change requires no data migration for those Tasks.
A Task with a GitHub repository is a coding Task. Each of its Station Sessions has a separate worktree.

- Reuse: each Task keeps its own Conversation, Messages, status and owner. The Station delegates each Task through `task.invite`, `task.put` and `task.post`.
  One Workload owns the shared machine and its Device. Its Task attachments keep the invite state, lifecycle demand and panel facts of each Conversation.
  A new Task can attach to a starting or ready machine without advancing the Workload generation. Ending a Task detaches only that Task.
  The machine stops when all remaining attachments reach their idle limit. A machine failure notifies each affected active Task once per run.
  <a id="sandbox-keepalive"></a>Runtime keepalive (owner decision 2026-12): a Task on a member sandbox or on its own isolated sandbox can hold one lease, `keepalive_until` on its attachment or in the isolated Workload's spec ([Keepalive](../../systems/apps/salix_web/lib/salix_web/coding_sandboxes/keepalive.ex)). This adds no entity: the lease is a value of the existing Task attachment or Workload, owned by `SalixWeb.CodingSandboxes`.
  The Task's own Worker sets, renews or releases the lease (`internal.task.keepalive`, 1 to 30 days from the call). An active Team Workspace manager, or the owner of an admin-enabled personal `standard` Workspace, can change it via `GET/PUT/DELETE /v1/comma/workspaces/:id/coding/tasks/:task_id/keepalive`. A CFT Swarm station manager can change it in the dashboard or CLI. Another Task's activity never renews it. While unexpired, the lease suspends that Task's idle limits.
  A lease of 4 days or more gets one notice 72 hours before expiry (`keepalive_reminded_for`). Ending the Task, a stopped, lost or failed run, a fee-control refusal, a Workspace fence of the run (suspension, retirement, or a resumption that ends an older epoch's run), or the owner's or a manager's release (`POST /v1/comma/workspaces/:id/coding/sandbox/keepalive/release` or `DELETE .../tasks/:task_id/keepalive`) clears it.
  <a id="always-on-seats"></a>Always-on seats (owner decision 2026-12, org-level and admin-enabled personal cap): a running sandbox with at least one unexpired lease holds one seat of its quota tenant `K` (`org.salix_tenant_id` for Organizations, or the Workspace's own `salix_tenant_id` for personal `standard` Workspaces). The seats are a value of `K`, the tenant config `always_on_sandboxes` (`limit` 0..1000, `revision`; none is 0), not an entity. `SalixStore.StationMembers.canonical_quota_tenant/2` names `K`: a Team Workspace, also one made in a tenant of its own before 2026-12-01, answers its `org_salix_tenant_id`; a `standard` or `cxo` Agent Swarm its Organization's tenant; an active personal `standard` Workspace answers its own `salix_tenant_id` (default `limit` 0, hidden in client UI unless `limit > 0` or `occupied > 0`, with no credit waiver). Guest Workspaces, `privacy` Swarms and Collaborative Task Groups hold no lease. The same `K` carries the Group live-sandbox override (`L4ES.max_sandboxes/2`).
  A grant or renewal needs a manager of the Group's stations who asks: the caller's actor; for a Worker call, the manager whose explicit grant it renews (`keepalive_authorized_by`, checked again at each renewal and cleared with the lease), else the person whose Task it is: the member of a shared member sandbox; for an isolated sandbox, who asked for the Task as written when it was made (the Swarm request member, else `ifc_requester` through the product's identity binding). The sandbox's `requester` and the Task's `owner_user_id` can come from a parent conversation or a later update and name no one: a Task with no protected requester needs a manager's explicit grant. It also needs a billing account whose VM time is charged to credits (`require_metered`: an `allowed_unlimited` route is refused until the Organization is cut over to its pool, and personal accounts without metered credits are refused/stopped when credits run out), and a free seat: one SalixStore transaction takes the seats' advisory lock, reads the limit, counts at the database's time the other Workloads that run and hold a lease (on an `active`, `reopening` or `ending` attachment, or in an isolated spec), and writes the lease ([`grant_keepalive/3`](../../systems/apps/salix_store/lib/salix_store/coding_sandboxes.ex)). Releases, expiries, stops, and an attachment that goes `idle` or `failed` take only the Workload row lock and clear the lease. An isolated idle stop claims the Workload under its row lock (`stopping_for_idle`); a grant after the claim is refused. A lower limit stops nothing; grants and renewals wait until the seats in use fit it.
  Platform control (Comma Admin, human admins only; the ops bearer gets `403`): `GET /v1/comma/admin/organizations/:org_id/sandboxes` reads `K`'s limit and revision, the seats in use with each sandbox's id, kind, Group, state, lease end, start and Task count (never Task content, repositories or member identities), the live sandbox override of `K`, and whether the org's billing still has the legacy unlimited grant. `PUT …/sandboxes/always-on-limit` (`limit`, `expected_revision`), `PUT …/sandboxes/max-sandboxes` (`limit` 1..100 or `null`) and `POST …/sandboxes/always-on/:workload_id/release` are receipted Admin commands on `target_type: "organization"` with exact phrases (`ALWAYS-ON <org_id> <limit>`, `MAX-SANDBOXES <org_id> <limit|default>`, `RELEASE <workload_id>`) ([CommaWeb.AdminOrganizationCommands](../../systems/apps/comma_web/lib/comma_web/admin_organization_commands.ex)). For personal `standard` Workspaces, `GET /v1/comma/admin/users/:id/workspaces/always-on`, `PUT …/workspaces/always-on-limit` (`WORKSPACE-ALWAYS-ON <user_id> <limit>`, `set_workspace_always_on_limit`) and `POST …/workspaces/always-on/:workload_id/release` (`RELEASE <workload_id>`, `release_workspace_always_on_sandbox`) provide the same receipted control on `target_type: "user_workspace"` ([CommaWeb.AdminWorkspaceSandboxCommands](../../systems/apps/comma_web/lib/comma_web/admin_workspace_sandbox_commands.ex)). A limit written at another revision answers `409` with the current one. The audit event keeps `before` (read under the seats' lock), `after` and the answer: the same idempotency key answers that receipt and never writes again. Each of the three writes passes its command id to Salix, which keeps the first answer as the command's receipt (tenant config `admin_sandbox_cmd:<command_id>` of `K`) in the write's transaction, under the seats' lock, `K`'s sandbox limit lock, or the command's own lock for a release. When the answer was lost after Salix committed, the same key run again after the audit lease gets that first answer back and Salix writes nothing: a later limit, or a lease granted after the release, stays. A release takes a sandbox whose seat is of `K` (`seat_of?`): it answers `200` with `released`, `0` when no unexpired lease is left on it, and `404` for a sandbox that does not exist or is of another tenant. The page shows `limit × 85.824` USD a month next to the balance as an estimate: the SKU has no price yet.
  In CFT, the dashboard and CLI release one Task lease with `DELETE /dashboard/api/v1/orgs/:org/projects/:id/tasks/:task_id/keepalive`. A Swarm station manager may release it.
  An organization owner or admin releases the leases on one Workload with `POST /dashboard/api/v1/orgs/:org/sandboxes/always-on/:workload_id/release`. A Swarm release also requires the effective project admin role, including for archived Swarms.
  Each seat row states whether the caller can release it. The release endpoint checks the current role again.
  Each open Task detail view reads its seat status once when the lease dialog opens or when the tab returns to view. These reads add no poll.
  The organization seat list shows a Swarm's name and slug only if the caller can view the active Swarm. It shows archived Swarms as `Agent Swarm`.
  A Team Workspace row uses the label `Team Workspace` and omits workspace, member, and Task identities. Its release audit records the Workload ID and release count.
  Transition (no backfill): a member Workload of tenant `K` leased before 2026-12 carries no `keepalive_quota_tenant`; it counts against `K` and is released by the operator while its lease lasts, and a renewal marks it. A Team Workspace in a tenant of its own leased before then counts nowhere until its next renewal.
  The 15-minute fee check of a sandbox holding a seat also requires metered billing: a route that becomes `allowed_unlimited` releases its leases and the sandbox runs on by idle rules; a deterministic refusal stops it. An organization pool whose month grant is planned but not yet given is undecided (`grant_pending`, with the balance read again after the planned read), so running sandboxes are not stopped at the month boundary. A Team Workspace member's own cap is always decided.
  Without a lease, a Session that only waits (`waiting`, nothing pending) stops once the Station reports a two-hour wait (`for_ms`).
  Sandbox time is metered through an outbox on the Workload (`pending_meters`): a check or stop queues fixed 15-minute segments in the write that moves `meter_cursor_ms` or ends the run, and meters them after it commits. The first segment is charged to the billing owner read at `ready`, each later one to the owner read at the check that moved the cursor to its start: a new billing account takes effect from that check. The Group keeps no history of billing accounts to place a change more exactly.
  A shared sandbox starts with an empty GitHub proxy slot. L4ES holds the Group token and applies the active Tasks' combined grants by repository and full branch ref.
  A Task's fragment leaves the union when the Task ends or exceeds its idle limit. A Task without a repository starts with an empty fragment.
  Salix waits for the L4ES proxy to confirm the grant before it invites a coding Task. A plain Task can attach while that update is pending.
  The Task's active Router can replace its GitHub ACL fragment through `internal.task.update {conversation_id, github}`, or clear it with `github: false`.
  An isolated Task's Router can still replace its complete ACL or remove it with `github: false`. L4ES preserves that ACL across restarts.
  Repository `write` includes reads across branches. `push_refs` and `repo_push_refs` restrict writes.
  Task creation generates a branch when the request omits it. For an open pull request in the same repository, its head and base become the Task's branch and base ref.
- Values on the Task: `runs_on {kind: sandbox, device_id}` and, for a coding Task, `repo {owner, name, base_ref, branch, pull_request?}`, kept on the conversation record at create ([TaskConversationInput](../../systems/apps/salix_im/lib/salix_im/task_conversation_input.ex)).
  A Worker may be bound to it (`station_binding.runs_on {kind: sandbox}`, [StationBinding](../../systems/apps/salix_agent/lib/salix_agent/station_binding.ex)): its Tasks follow the same shared or isolated placement rule; where sandboxes are not set up, its Tasks are refused (`sandbox_unavailable`). A Loop Task accepts a sandbox-bound Worker, while continuing to refuse non-sandbox stations and the Cloud VM. The sandbox may be a Group's default place (`default_task_place {kind: sandbox}`, [TaskPlace](../../systems/apps/salix_agent/lib/salix_agent/task_place.ex)), and where the Cloud VM is retired it is the last automatic candidate, after the requester's own Station ([where a Task runs](../agent-runtime.md#where-a-task-runs)); the clients offer it where the server says sandboxes are set up (Comma: `task_place.sandboxes`; BridgeForTeams: `Salix.Client.sandbox_places/1`).
  <a id="worker-child-tasks"></a>Worker child Tasks: in every Group, whether or not its Cloud VM is retired, a Worker creates plain child Tasks from its round, a Loop run or a sandbox ([SalixIM.Provider.Internal](../../systems/apps/salix_im/lib/salix_im/provider/internal.ex)), only from within its own Task. The call takes `content`, `title`, `runs_on` (exactly `{kind: sandbox}`, with `repo` beside it for a repository, or `{kind: salix}`; omitted, a sandbox with `repo` and Salix without, never the Group's default place), `model`, `files`, `dedup_key` and `report_to` only; a station, the Cloud VM, `default`, a Loop, a Schedule, `agent_id` and the Router's other parameters are refused. The Loop allowlist and the disclosure of a Loop or a Task's station offer it in every Group. Every such Task carries the top-level record `worker_child_task` (`{origin_task_conversation_id, report_to, dedup?}`, `dedup` being `{key, command_digest}` for a `dedup_key` create), a fact like `task_materialization` ([SalixIM.ChildTaskReport](../../systems/apps/salix_im/lib/salix_im/child_task_report.ex)): only the Task create writes it (`SalixIM.ConversationServer.create_task/3`), a generic create ignores it, and a generic update cannot change it (a node of this version refuses the update; an older node ignores the unknown field). It alone decides the Task's depth, its `dedup_key` command and where its report goes. A Task a Worker created creates none (`task_depth`: its `worker_child_task`; a Task from before that record by its `source_refs.origin_task_conversation_id`, and one from before that by its maker, where a maker that cannot be read creates none either), and the Group's live-sandbox limit and its credits bound how many sandbox Tasks. The new Task's parent is the conversation the Worker's Task was made from, with that Task's `parent_message_id`, `origin_chat` and request display origin, never the Worker's own Task or Message; the Worker's Task is its origin, and the Group's Router its delegator. Its `source_refs` keep `origin_task_conversation_id`, `report_to` and `dedup` as provenance, protected from a generic update (`SalixIM.SourceRefProtection`), and decide nothing for a Task that has the record. A child Task an older node made has no record: its depth and `dedup_key` command fall back to those `source_refs`. If an older node's generic update took them away, nothing durable tells it from a root Task, and it behaves as it did before this version; a `dedup_key` create an older owner made whose `source_refs.dedup` was lost is refused as a conflict when asked again under the same key.
  - `dedup_key` (trimmed, at most 128 bytes, no control characters) names one child Task within the Worker's Task: the create's request id is `worker-task:<origin>:<key>`, so the same key in a later turn returns the same Task (`deduplicated`), the same key with another command is refused (`task_dedup_conflict`, from the command digest in `worker_child_task.dedup`; a Task from before that record, from `source_refs.dedup`), and another Task's Worker may reuse the key. A create interrupted after its reservation is made again under the key; a deleted Task is not. A Task found again is answered with where it is and its status, the title the call gave, and no claim that anything was sent. None of the create's refs depend on the Worker's round or Session (its Router Session and reply source are the Worker's Task's, and a Worker's Task with no parent of its own is the parent, with no Message), so a create asked again from another Session is the same command; only `ifc_requester` is who asks now. A create made again under its reservation does not count the sandbox its Task holds already against the Group's limit. This adds no entity: it is the existing Task create request binding.
  - `report_to` is `router` (default: the Router takes the result and tells the requester there) or `parent_task`, kept in `worker_child_task`; only that record sends a report (`SalixIM.ChildTaskReport.reports_to_parent?/1`), never `source_refs`. With `parent_task` the Task's owner makes the Router a silent delegator (`notification_filter` messages and statuses `none`) as it writes the record (`SalixIM.ConversationActor`), so a child Task an older node made, which has neither, stays an ordinary Task whose result its Router delivers. Then the child Task's review or end status (`ready_for_review`, `completed`, `failed`, `cancelled`) is reported into the origin Task's active primary Worker as one system Message (`message_type: child_task_report`, its id, title, status and the head of its Worker's last result) from the child's status publication ([SalixIM.ChildTaskReport](../../systems/apps/salix_im/lib/salix_im/child_task_report.ex)), once per status publication version. A child inside Salix goes into review once every Worker is idle after its result, with no Router turn (`SalixIM.TaskWorkerWatch`); a sandbox child does when its turn ends. When the origin Task's Worker sends a follow-up Message to its own `report_to: parent_task` child Task via `im_api.internal.send_message`, Salix authors the Message as the child Task's silent delegator (the Group's Router, matching task creation) rather than the shared Worker `agent_id`, so `recipients` names the child Worker, `ready_for_review` reopens to `active` (for both sandbox and Salix `report_to: parent_task` child Tasks), and the child Worker wakes instead of treating the follow-up as its own message. A child Worker that stalls (stopped after the reminder, cannot start, its station left) is reported the same way, once per delegation, by `SalixIM.TaskWorkerWatch` and `SalixIM.StationTaskWatch`. A Salix origin Task's Worker is woken by the report; a sandbox origin Task in review is made active again and its sandbox woken (`SalixWeb.StationTasks.worker_owes_answer?/3` does not pass the report over). `report_to: parent_task` child Tasks are omitted from Comma's top-level Task list (`Comma.Conversations.list_page/4`, `SalixIM.Conversations.list_group_conversations/2` with `exclude_parent_reported_children: true`) and Workspace activity projection (`SalixIM.TaskActivityProjection.list/2`) while staying directly readable by conversation id or share link. An origin Task that is gone or ended, has no active primary Worker, or is itself a child Task, is told nothing; a Worker that reads the child Task instead of waiting reads it within its Session's read rules; a child Task whose Messages cannot be read is not reported until they can. A stall the watch goes on checking (`cannot_start`, `vm_not_ready`) tells the Worker not to replace the child Task; a stop tells it to read the child Task first. The report is no new entity: a system Message in an existing Task. Limits: an older node writes no `worker_child_task` and publishes a child's status without a report, and its actors take a generic update of the provenance refs, which decide nothing for a Task with the record; so reports come once every node that can own the Group's Conversations runs this version, and the release reaches every node before Workers rely on `report_to: parent_task`; recovery publishes a Conversation's latest status version only, so while the origin Task cannot be reached, statuses the child Task passed through are not reported, only the latest; and a child Task in `ready_for_review` stays there, for its parent Task's Worker, a person, or the Router to continue or end.
  Each scope has a stable Device id. An isolated Task uses `dev-sbx-<conversation>`. `start.repo` carries the repository to the station.
  Public device and environment lists show coding sandboxes only while connected. Exact reads and internal Registry lists retain disconnected records. Because `dev-sbx-*` keys sort lexicographically before `dev_*` (`'-'` < `'_'`) in the shared Group device prefix and grow with Task history, shared group device list/page/sweep request paths never scan-and-filter `dev-sbx-*` records directly: non-sandbox queries (`page_owned_by_group/3`, `sweep_devices/5`, `MeetingConnectDispatch`, `remove_superseded_devices/2`) jump past the `dev-sbx-*` key range (`start_after: dev-sbx.`), and public device lists (`coding_sandboxes: :connected`) merge only currently connected sandboxes via the per-run live-sandbox index (`ctl/live_sandboxes/<tenant>/<group>/<device>/<run>.json`, whose orphaned markers are reconciled against `ctl/connector_runs/` by `SalixCluster.Recovery`'s deep pass) followed by exact-key Device reads.
  Agent calls express repository isolation with `runs_on.kind=sandbox` and `repo`. Other locations reject repository arguments, including on creation retries.
  User choices can name a model or machine. Salix resolves provider resources, credentials, and unspecified model defaults.
- Workload: kind `member_coding_sandbox` for a shared machine and `coding_sandbox` for an isolated Task. Both use the `l4es` provider. Its Environment uses the tenant's `pool_coding_<tenant>` Pool. The owner is the Group member or the isolated Task.
  Each sandbox run is one Allocation. A new run advances the Environment and Workload generation and revokes old-generation connection authority.
  The Workload spec holds the sandbox's state (`starting`, `ready`, `stopped`, `lost`, `failed`, `ended`), the L4ES sandbox name (`disk`), and when its GitHub token expires (`github_expires_at`) ([SalixStore.CodingSandboxes](../../systems/apps/salix_store/lib/salix_store/coding_sandboxes.ex)).
  Each Task keeps its own `facts` by Conversation id. These include the last token usage, branch change totals and pull request from the sandbox and GitHub.
  The token use says what each model and each account used. An account is a profile id of the station, kept with its `kind` (`subscription`, `api_key` or `platform`) and, for a workspace account, its `source`.
  The owner reads them when the Session ends a turn, and the coding endpoints keep what a read of the whole branch finds. Each part keeps the read that started last.
  The Task's run carries them (`facts`), so its panel shows them before its own reads of the sandbox answer.
  L4ES can reuse the sandbox's local NVMe disk across runs. L4ES can evict this cache after the sandbox stops. The cache holds the Station state.
- Member persistence. [Persist](../../systems/apps/salix_web/lib/salix_web/coding_sandboxes/persist.ex) uses one named L4ES volume per Group member. It mounts a 20 GiB JuiceFS volume backed by R2 at `/persist`.
  Only member sandboxes mount a volume. L4ES owns its checkpoints and retains it across sandbox restarts and host changes.
  A clean shutdown commits the final checkpoint before release. After host failure, L4ES restores the last checkpoint committed to object storage. L4ES schedules checkpoints every 60 to 300 seconds.
  An active Task that joined in an earlier generation receives one notice when its shared sandbox starts on a fresh local disk with the volume mounted.
  The emergency switch selects a separate, volume-free sandbox on the next start. Clearing it starts the original sandbox with its volume. The Workload and Device remain stable.
  The volume and sandbox writes use the same Workspace epoch. L4ES rejects these writes during suspension or retirement, or when the epoch is stale.
- Member sandbox: one Environment with `owner_type: "member"`, scoped by `(tenant_id, group_id, member_user_id)`, owns a `member_coding_sandbox` Workload and its allocations. A Task-owned Environment expires with its Task and cannot express a machine reused by unrelated Tasks. The Comma membership controls admission and terminal access. [SalixWeb.CodingSandboxes](../../systems/apps/salix_web/lib/salix_web/coding_sandboxes.ex) owns reconciliation: starting becomes ready, idle runs stop, and a lost, failed or stopped run can get a new Allocation and generation on demand from an admitted member.
- Sandbox attachment: `coding_sandbox_attachments` relates one Task conversation to its member Workload, keyed by `(tenant_id, conversation_id)` within that member's Group. Workload spec tracks the machine's generation and lifecycle; Station Task Session rows track individual sessions and their delivery. Neither can represent the Task's reservation before any session exists or retain its independent facts and GitHub fragment across machine runs. The Task conversation owns Task status. [SalixWeb.CodingSandboxes](../../systems/apps/salix_web/lib/salix_web/coding_sandboxes.ex) reconciles placement through [SalixStore.CodingSandboxes](../../systems/apps/salix_store/lib/salix_store/coding_sandboxes.ex). Reservations start active, go idle after the Task's idle budget, or fail when the sandbox cannot take them. Demand reactivates an idle or failed attachment. An ending attachment loses its GitHub grant. An ended attachment retains the disks on which the Station has yet to confirm worktree release (`worktree_sandboxes`). A new Task on the same repository and branch uses an isolated sandbox while release is unconfirmed on the current or parked disk. A Task status change can move a finished attachment through reopening to active or idle. The GitHub proxy applies the union of active attachments' grants.
- Limit: a Workspace's most live (`starting`, `ready`) sandboxes is a value, not an entity: the tenant config `coding_sandboxes` (`max_sandboxes`, 1-100), else the deployment default `SALIX_L4ES_MAX_SANDBOXES`.
  Only a Comma admin sets it, through an audited Admin command. Placement and the L4ES workspace assertion read the same value ([SalixWeb.L4ES](../../systems/apps/salix_web/lib/salix_web/l4es.ex)).
- Callback: the sandbox's Session calls Salix registry tools as the Task's Worker (`task.tools`, `task.tool_call`; the station tools `salix_tools`, `salix_call` and the `comma` command there). This adds no entity: the call is the Worker's tool call, dispatched as a round's is, for the Task's owner under the delegated principal `{schedule, "station:<device>", {comma_user, owner}}`, within a closed allowlist ([SalixAgent.StationToolCalls](../../systems/apps/salix_agent/lib/salix_agent/station_tool_calls.ex), [agent runtime](../agent-runtime.md#tool-calls-from-a-tasks-station)). Authority is the sandbox's: the Task's current device and Workload generation, as `task.app_deploy`; a sandbox station alone offers the tools.
- Owner and lifecycle: [SalixWeb.CodingSandboxes](../../systems/apps/salix_web/lib/salix_web/coding_sandboxes.ex) creates, invites, stops and replaces sandboxes, as [compute and devices](../compute-devices.md#coding-sandboxes) says.
  A Task's status change reaches it through `SalixIM.Ports.TaskStations.task_status/3`. A placement reserves it through `sandbox/1`.
  Replacement waits for confirmation that the previous sandbox stopped. Unknown invite and stop results cannot start a second execution carrier.
  Team Workspace suspension (`suspend_group/3`, for the Workspace's Group and the Collaborative Task Groups it hosts) uses L4ES's own workspace lifecycle: `POST /api/workspaces/comma:<group>/lifecycle` `suspend` advances the workspace's `comma_epoch` and, in one transaction, removes every member, closes every terminal and stops every sandbox with its disk kept (services excepted). Salix asks L4ES whether or not it has Workloads of the Group; with sandboxes off on the node, a Group with Workloads retries. Each lifecycle call names the Workspace's binding version (`binding_version`): L4ES refuses an older one than it applied (409 `stale_binding_version`, and the older change is done), and a `resume` at a newer one fences the workspace in a next epoch even when it is active already. After each `resume`, Salix fences each generation whose run was made at an earlier epoch, so a resume asked again finishes the fence and never fences a run made at the resumed epoch. Every other Salix write to the workspace (image, create, delete, stop, GitHub ACL and token, members) names an epoch (`x-comma-epoch`). A create reads it before checking the Workspace's admission and the Workload's generation, and its run keeps it (`l4es_epoch`, until the generation advances; a create asked again keeps it too): the run's stop, remake delete and GitHub writes name it, as does each sandbox still to be stopped (`leftover`). A generation decides its epoch once, under its row lock; one recorded before runs kept their epoch ran at 0, as every workspace was then, unless it had asked L4ES for nothing yet. A create refused for a later epoch fences its generation into a next one. A stopped disk's GitHub ACL is written at the workspace's epoch read then, once the Workload and its admission are read again. L4ES refuses a write once the workspace is suspended or retired (409 `workspace_suspended`, `workspace_retired`: it stopped or deleted the sandboxes itself) or active at a later epoch (409 `workspace_epoch_mismatch`: each epoch it advanced to stopped or deleted the sandboxes of the earlier ones). Salix then reads the epoch again and never resumes the workspace itself. A refused stop of a run at an earlier epoch is done and never sent at the later one, whose run of the same sandbox it would stop. A create L4ES refuses otherwise (409) deletes the sandbox's disk only when L4ES says it takes a new sandbox (a fixed disk layout changed) or the sandbox failed; one still stopping, stopped since, or stopping to change its image, is started again from its disk. Salix also fences each run that still holds its Allocation under its row lock (`SalixStore.CodingSandboxes.fence/2`: a next generation, so its connect credential stops working, idle stopped runs included). Workspace retirement (`retire_group/3`: a deleted Workspace or Collaborative Task Group) asks L4ES to `retire` the workspace for good: it deletes every sandbox with its disk and erases the sealed keys of earlier runs. Salix fences each Workload not yet `retired` as `retiring` and marks it `retired` once L4ES reports the workspace settled, and neither state starts a next run. Settled means the control plane fenced the workspace, erased its keys and stopped or deleted the sandboxes of reachable nodes; the disks of nodes that are offline are discarded when they reconnect (`sandbox_discard`). A retiring workspace is not settled, and a suspension of it waits until it is retired. Until L4ES reports it settled, or when sandboxes are off on the node, the caller's job retries. A reactivated Team Workspace resumes its L4ES workspaces (`resume_group/3`, from [TeamWorkspaceResumption](../../systems/apps/comma_core/lib/comma/workers/team_workspace_resumption.ex) under the lifecycle lock, at the Workspace's current binding version); a create that L4ES refuses as suspended while the Workspace is admitted enqueues that job again. Sandbox admission refuses a suspended or deleted Workspace and the Collaborative Task Groups it hosts ([SandboxAdmission](../../systems/apps/comma_web/lib/comma_web/coding/sandbox_admission.ex)), at placement, at wake and again before a sandbox is created.
  The selected account restricts profile access. Missing owner facts fail closed rather than expose every tenant account.
- L4ES identity: L4ES admits Salix with workspace assertions that the Comma OAuth IdP key signs ([CommaWeb.Coding.L4ESAssertions](../../systems/apps/comma_web/lib/comma_web/coding/l4es_assertions.ex)). Members sign in to L4ES with Comma. Only the shared sandbox owner can open its terminal.
  The L4ES workspace is `comma:<group id>`. It is L4ES's own record, not a Comma or Salix entity.
  Its members are L4ES's records too. Before each sandbox create, Salix sets them to the Workspace's active non-viewer members ([CommaWeb.Coding.Members](../../systems/apps/comma_web/lib/comma_web/coding/members.ex)), by Comma user id. Comma's `WorkspaceMembership` is the authority for its Comma users there: the sync removes the others. Members that L4ES's own members add by login, such as GitHub users, stay. L4ES never asks Comma.
  Salix adds the release's sandbox image to it as an L4ES custom image (`comma-<sha prefix>`), also L4ES's record, named by the release's image manifest.
- Product surface: [CommaWeb.Coding.Endpoints](../../systems/apps/comma_web/lib/comma_web/coding/endpoints.ex) starts sessions and reads their state, changes, pull request and terminal link. Clients call them through `coding.*` ([core](../../clients/packages/core/src/coding.ts)).
  The session branch's pull request is GitHub's record, not a Comma or Salix entity: Comma reads it, edits it, marks it ready and merges it with the Group's GitHub account ([SalixWeb.GitHub](../../systems/apps/salix_web/lib/salix_web/github.ex)), and opens it there once the sandbox is gone. A Task made with `repo.pull_request` has that pull request's head as its session branch, so it is found as the branch's own. Where no open pull request has the session branch as its head, one of another head whose head is the branch's last commit is the session's, open or merged (a Task that continues a pull request): the station, after pushing, and Salix answer it, and Comma opens no second one.
- Station: [tasks/coding.ts](../../systems/station/src/tasks/coding.ts) keeps the checkout and answers `task.diff` and `task.pull_request`.
  The agent controls commits and pushes during coding work. Turn completion and sandbox shutdown leave the repository unchanged.
  Explicit pull-request creation pushes existing commits. Explicit Mini App deployment commits and pushes the source before packaging.

### Google Colab Plugin Account

A Google Colab account is a **Plugin connection** under Comma's external-tool Plugin model (`plugin_id: "google-colab"`, connection kind `oauth_code_paste`), **not** a model subscription Profile under Settings → Models & API and **not** a generic `SalixStore.OAuth` binding.
By construction, `MCPCredentials`, `OAuthCredentials`, `Tools.OAuth`, `SalixWeb.OAuthFlow`, `OAuthApps`, `AccountPool`, and `SubscriptionStore` cannot see, resolve, modify, or delete Google Colab credentials.

- Single-authority PostgreSQL storage: owned by [Colab.Account](../../systems/apps/salix_agent/lib/salix_agent/colab/account.ex) across four tables (plus `colab_vm_leases`), using AES-256-GCM envelope encryption (`:subscription_storage_key`):
  - `colab_accounts`: immutable `binding_id` (`colab_acc_...`), `(tenant_id, group_id)`, `alias` (V1 `"google-colab"`), `google_sub`, `email`, `credentials_ciphertext`, monotonic `credential_revision` (token refresh + reconnect) and `reconnect_revision` (user reconnect epoch) CAS counters, cross-node `refresh_claim_id` / `refresh_claim_expires_at` (30s TTL), `status` (`ok | reauthorization_required`), `state` (`active | draining | retired`), `delete_token` / `delete_started_at`, and CCU telemetry (`ccu_balance`, `ccu_rate_hourly`, `eligible_gpus`, `ccu_observed_at`). Partial unique indexes on `(tenant_id, group_id, alias)` and `(tenant_id, group_id, google_sub)` where `state != 'retired'` natively support multi-account extensibility (`bindingId`, optional `mode: "add_account"`) with zero schema migration when V1's single-account UX limit is lifted.
  - `colab_group_install_states`: durable per-group convergence ledger (`generation`, `desired_state`, `binding_id`, `plugin_synced_generation`).
  - `colab_oauth_attempts`: lock-outside-HTTP two-step PKCE S256 attempts (600s TTL, 60s `exchange_claim_id` lease, claim-fenced `exchanged_ciphertext` staging before `/tun/m/ccu-info`, idempotent replay on `completed`).
  - `colab_retired_scopes`: durable retirement fence (`tenant:<id>` or `group:<id>`) blocking late first-connects.
- Deterministic two-level lock hierarchy (Read Committed safe): every lifecycle transaction acquires advisory xact locks in strict order:
  1. Tenant lock (`pg_advisory_xact_lock_shared` for group operations; `pg_advisory_xact_lock` exclusive for `retire_tenant`) on `hashtextextended('colab_tenant:' || tenant_id, 0)`.
  2. Group lock (`pg_advisory_xact_lock` exclusive) on `hashtextextended('colab_group:' || tenant_id || ':' || group_id, 0)`.
- Two-phase commit-ordered plugin reconciler (`CommaWeb.PluginConnections`): all Google HTTP executes outside `PluginInstallAttempts.with_lock`. Phase A runs inside `Comma.Repo` tx (`enable_group`/`disable_group` + `PluginInstallations`) and commits first; Phase B runs strictly after `Comma.Repo` commit to settle pending `plugin.request_install` cards under the Salix group lock (`settle_install_cards_if_generation_current` -> `CapabilityRequests.complete_plugin_install_strict/3`), then writes the final `plugin_synced_generation` ack.
- OAuth boundary & client risk: Comma requests only 4 minimal scopes (`openid`, `userinfo.email`, `userinfo.profile`, `colaboratory`) and never requests `cloud-platform` or `drive.file`. Tokens without `colaboratory` fail exchange; expanding scopes requires owner approval. The default client is Google's shared Colab CLI installed-app OAuth client (`764086051850-...`, configured via `:salix_agent, :colab_oauth`); Google can revoke it globally (`invalid_client` is reported as `platform_unavailable` without poisoning stored accounts). This risk and the live 4-scope check require owner sign-off.
- Local-only disconnect policy (never calls Google `/revoke`): revoking against Google's shared Colab CLI client invalidates the user's entire grant for that client (breaking reconnects and local `gcloud` ADC). First-connect requires a non-empty `refresh_token`; same-`google_sub` reconnect enforces `incoming_sub == account.google_sub` and preserves the existing `refresh_token` if omitted; disconnect and uninstall perform local credential deletion only (after all leases are confirmed stopped) and direct users to `myaccount.google.com/permissions` if they wish to revoke Google's grant.
- Decoupled token refresh & HTTP error classification: `get_access_token/4` supports `mode: :execute` (Pool/Tools) and `mode: :cleanup` (Reaper/disconnect). Persisting a rotated token is decoupled from caller authorization (`state` is preserved untouched across `active | draining | retired` so a rotated refresh token is never lost during drain/retire, while `:execute` still returns `:account_not_active`). Only deterministic `invalid_grant` (fenced on `binding_id`, `credential_revision`, `refresh_claim_id`) or explicit auth/scope revocation `403` marks `reauthorization_required`; `401` triggers one bounded forced refresh, and non-revocation/quota `403` never poisons credentials.
- Authorization & disable vs uninstall: `Colab.Pool.authorize/3` enforces `GuestPolicy`, `CollaborationPolicy`, `not TenantProfiles.router_only?`, `PluginPolicy`, live cached `PluginStore.enabled?(tenant_id, group_id, "google-colab")` (fail-closed), and `(tenant_id, group_id)` ownership on every acquire, explicit reuse, warm reuse, status, and stop call. Disabling the plugin hides `colab.*` (including `colab.stop`); `Reaper`'s 180s idle sweep automatically releases idle VMs. Uninstalling runs 3-step drain-before-delete (up to 6 inline unassigns outside tx) and returns 409 Conflict (`:colab_account_in_use`) if any lease (`assigning`, `active`, `stopping`, `unassign_unconfirmed`) remains.

### Colab VM Lease

A Colab VM Lease is a new entity: one Google Colab runtime VM that Comma assigned for an Agent.
[Outbound SSH Session](#outbound-ssh-session) cannot represent it. An SSH session is process-local and ends with its session actor. A Colab VM is a metered external resource: Google bills it until Comma unassigns it, whether or not a Comma process still runs. It must survive actor ends, node restarts and rolling deploys. It can also belong to a Coding Sandbox Task, which has no session actor. A Compute Workload and a Cloud VM are Comma-provisioned machines with their own providers and lifecycles; they cannot hold a VM that Google assigns to a third-party Google account.

- Identity: `vm_id` (`colab_<uuid>`), generated by Comma and written before Comma calls Google's `assign`. The notebook hash that Google keys the assignment by derives from the same UUID, so an uncertain assign can be found again.
- Scope: `tenant_id`, `group_id` and `owner_scope`. All queries in `Pool`, `Leases`, `Reaper`, and `Account` filter strictly by `tenant_id AND group_id`. `owner_scope` is `session:<agent_id>:<session_id>` for an internal Agent session, or `task:<agent_id>:<task_conversation_id>` for a Coding Sandbox Task. The server builds it from trusted context only, never from tool arguments. A lookup from another scope returns the same `vm_not_found` as a missing VM. `requester_principal` is an audit column, not part of the scope, so system-triggered follow-up turns can still reach a held VM.
- Owner and storage: the PostgreSQL table `colab_vm_leases` is the only authority for VM ownership, capacity, idle and hold expiry, and orphan cleanup. It stores no bearer secret: nodes fetch the runtime proxy URL and token from Google before each new connection. Node-local tunnels (WebSocket to OTP `:ssh`) are caches of a Lease, not owners.
- Relationships: each Lease belongs to one `colab_accounts` binding (`account_id = binding_id`, with `google_sub` copied for cleanup). An `owner_scope` holds at most 4 `assigning` or `active` Leases. A binding holds at most 3 `assigning`, `active` or `stopping` Leases per accelerator, which is Google's limit.
- Lifecycle: `assigning` → `active` → `stopping` → deleted, or `unassign_unconfirmed`.
  - `assigning`: the row exists before the assign call and is never deleted while an assign request is in flight or indeterminate (zero blind local-timeout deletion without live Google confirmation). On pre-POST failures or deterministic 4xx refusal from `assign_post`, the worker deletes the row immediately; on `assign_post` 5xx or transport/timeout ambiguity, or on late endpoint after the 45s caller deadline (`Leases.insert_late_stopping`), the lease is retained for `Reaper` to probe `Client.assign_get(token, lease.notebook_hash, ...)` (verifying `account.google_sub == lease.google_sub`). Because Google Colab has no 404 for an uncreated `nbh` and returns `200 {"token": xsrf}` both while a POST is still provisioning and permanently if the POST never created a VM, `Reaper` keeps probing on both active and retired accounts with valid credentials and only confirms absence (`:confirmed_absent`) after `>= 600s` past `created_at` **and** a prior live XSRF-only probe (at least 2 live Google 200 XSRF confirmations separated in time). `Pool.stop_vm` reports `billing_stopped: false` (`state: "not_created"`) for confirmed-absent leases rather than claiming `billing_stopped: true`; if credentials are revoked, the lease moves to `unassign_unconfirmed` and keeps blocking active uninstall (409).
  - `active`: Google returned the endpoint. A tool operation extends `busy_until`. `hold_minutes` extends `hold_until` (at most 12 hours) for background jobs. Otherwise a Lease idle for 180 seconds expires.
  - `stopping`: a claim (with `generation + 1`) to unassign. Comma deletes the row only after Google confirms the unassign or that the endpoint is absent.
  - `unassign_unconfirmed`: Comma cannot stop the VM because the grant was revoked. Active (non-retired) accounts are **never** auto-pruned at 7 days and continue blocking uninstall (409 Conflict); `Reaper`'s claim SQL is decoupled from the 7-day window so a Day-8+ same-`google_sub` reconnect in `(tenant_id, group_id)` immediately unblocks Reaper stop and uninstall. Only `unassign_unconfirmed` rows belonging to a `'retired'` account or a scope in `colab_retired_scopes` are pruned after 7 days. Comma never reports billing as stopped for this state.
- Serialization: admission takes the owner advisory lock, then the `colab_accounts` row lock (`FOR UPDATE`), checks both caps and `state = 'active' AND status = 'ok'`, and inserts the `assigning` row in one short transaction. Disconnect takes the group lock and checks for any `assigning` lease before draining.
- Reaper authority: `SalixAgent.Colab.Reaper`, one per node, claims at most 4 due rows per 30-second tick with `FOR UPDATE SKIP LOCKED`. It verifies `account.google_sub == lease.google_sub`, falls back strictly within `(tenant_id, group_id, google_sub)`, hard-deletes `'retired'` `colab_accounts` rows once 0 leases remain, and fences every write on `generation`. All times come from `SystemsClock`, not SQL `NOW()`.
- Cross-node rule: `owner_node` names the node that holds the tunnel. A call on another live node forwards the bounded operation to `owner_node` by `:erpc`; that node checks the scope and `generation` again. Any failure after dispatch returns `result_unknown`. Comma does not replay the operation, drop the tunnel or take over the Lease while `owner_node` is a live peer.
- Rolling deploys: a tunnel's end closes only its WebSocket and SSH connection. It never unassigns the VM. When `owner_node` is not in the cluster, the next call takes over the Lease via one atomic compare-and-set on `vm_id`, `state = 'active'` and `generation`.
- Workspace, Group, and Tenant retirement (zero HTTP inside outer DB tx):
  - `Salix.Control.Groups.delete` calls pure-Postgres `Colab.Account.retire_group_in_tx/2` (`tenant SHARED` → `group EXCLUSIVE`, inserts `group:<gid>` fence, fails open attempts, marks accounts `'retired'`, transitions `active` leases to `'stopping'`, updates `colab_group_install_states` to `'uninstalled'`); `Reaper` runs all unassigns after commit.
  - `BridgeForTeams.Projects.archive_project` enqueues an Outbox job calling `Colab.Account.retire_group/2`.
  - `Comma.Workers.AccountDeletion` -> `CommaWeb.SalixClient` calls `Colab.Account.retire_tenant/1` (`tenant EXCLUSIVE` lock, inserts `tenant:<tid>` fence, retires accounts and `active` leases, preserves `unassign_unconfirmed` 7-day retention, kicks `Reaper` asynchronously outside tx).
- Handwritten Colab adapter: Google publishes no Colab runtime SDK. Its only client is the Python `google-colab-cli`, a command-line tool that dials the runtime itself. Calling it would add a Python runtime to every node, pass bearer tokens to a subprocess, and leave Comma without control of the dial, the stream bounds or the tunnel lifetime. The adapter is isolated in [Colab.Client](../../systems/apps/salix_agent/lib/salix_agent/colab/client.ex) (the `/tun/m/*` control plane over `Req`) and [Colab.Tunnel](../../systems/apps/salix_agent/lib/salix_agent/colab/tunnel.ex) (WebSocket over HTTP/1.1 with `Mint.WebSocket`, bridged to OTP `:ssh`). Loopback WebSocket and `:ssh.daemon` tests cover it without real network ([colab_tunnel_transfer_test](../../systems/apps/salix_agent/test/colab_tunnel_transfer_test.exs), [colab_client_test](../../systems/apps/salix_agent/test/colab_client_test.exs)).
- Host-key pinning (trust on first use): [Colab.KeyCallback](../../systems/apps/salix_agent/lib/salix_agent/colab/key_callback.ex) pins the runtime's SSH host key SHA-256 fingerprint in `colab_vm_leases.host_key_fingerprint`.
  - Threat: a reconnect of the same Lease reaches another host (a replaced runtime or an interposed endpoint behind the proxy URL). Commands and files would then go to a machine the Agent did not start on.
  - Authority for the expected value: the first SSH handshake of the Lease inside Google's TLS connection.
  - Owner: `SalixAgent.Colab.Leases.pin_host_key/3` writes the pin only while the row has none and only for the current `generation`, and compares it on every later connection.
  - Fail-closed result: a mismatch returns `{:host_key_mismatch, stored, presented}`, closes the tunnel and runs no operation.

Implementation: [Colab.Auth](../../systems/apps/salix_agent/lib/salix_agent/colab/auth.ex), [Colab.Account](../../systems/apps/salix_agent/lib/salix_agent/colab/account.ex), [Colab.Leases](../../systems/apps/salix_agent/lib/salix_agent/colab/leases.ex), [Colab.Pool](../../systems/apps/salix_agent/lib/salix_agent/colab/pool.ex), [Colab.Reaper](../../systems/apps/salix_agent/lib/salix_agent/colab/reaper.ex), [Colab.LocalExec](../../systems/apps/salix_agent/lib/salix_agent/colab/local_exec.ex), [Colab.Tunnel](../../systems/apps/salix_agent/lib/salix_agent/colab/tunnel.ex), [Colab.Transfer](../../systems/apps/salix_agent/lib/salix_agent/colab/transfer.ex), and [Tools.Colab](../../systems/apps/salix_agent/lib/salix_agent/tools/colab.ex) (`colab.*`), integrated via `Salix.Control.Plugins`, `Salix.Control.PluginSetup`, `CommaWeb.PluginConnections`, and `BridgeForTeams.Plugins`.

## 8. Billing and entitlements

| Concept | Meaning and boundary |
| --- | --- |
| Billing Account | The charge owner linked to a product owner. It is not a login account or a provider customer ID. It owns one pending subscription Checkout value. [SubscriptionCheckout](../../systems/apps/billing_commerce/lib/billing_commerce/subscription_checkout.ex) fixes the request under its row lock, creates the Stripe Session outside the transaction, and retains unknown results for retry. A paid Subscription or confirmed Session expiry clears this value. |
| Package / Package Version | A product package and its immutable commercial terms version. Provider price IDs are external mappings. |
| Subscription / Cycle / Purchase | A subscription, an issuance period, and a one-time purchase source. The Subscription owns one pending upgrade/downgrade operation and its Stripe Schedule mapping. Stripe owns the scheduled future tier. A Cycle retains payment allocations, each identified by its invoice and PaymentIntent, or by a store `provider` and `payment_id`. [PaidCycles](../../systems/apps/billing_commerce/lib/billing_commerce/paid_cycles.ex) issues an existing Grant per allocation. Its single `credit_grant_id` is not the authority for the collection. |
| Entitlement | Granted capabilities and limits. It is not the remaining credit balance. |
| Credit Grant / Lot | One issued batch of credits with consumption and compensation attribution. |
| Meter Event / Charge | Resource usage evidence and its priced debit. Retrying the same event must not create a new charge identity. |
| Fee Control | Cost availability admission. It is separate from usage metering and charging. |

The public purchase catalog follows Stripe purchase metadata. The private billing summary resolves its current plan through the Subscription's exact provider price mapping. Hiding sales preserves the current plan, its cadence, and its management actions.

Internal subscription redemption reuses Subscription and Cycle. The Package Version's billing period selects one or twelve monthly Cycles, starting in the redemption's UTC calendar month. The scheduler issues each Cycle once. Redemption does not authorize renewal beyond that term.

#### Store purchases

App Store and Google Play purchases add no entity (owner decision, 2026-11-16).
They reuse Subscription, Cycle, Purchase, Provider Customer, and Credit Grant:

- A store Subscription has `source_type` `apple_subscription` or `google_subscription`. Its `source_id` is the store's subscription identity: the Apple original transaction id, or the first Google purchase token.
- A store credit pack is a Purchase with `source_type` `apple_purchase` or `google_purchase`.
- A store payment is identified by `provider` and `payment_id`, with the provider prefix in the id (for example `apple:<transaction id>`). Its Grant carries `provider_payment_id`. Grant keys are `<provider>:cycle:<cycle>:<payment>`. Stripe keeps its existing keys and metadata.
- One payment channel owns a Billing Account's subscription. [SubscriptionCheckout](../../systems/apps/billing_commerce/lib/billing_commerce/subscription_checkout.ex) refuses a new Stripe subscription while a store subscription has an active status (`subscription_active_elsewhere`). A store purchase that the store completes outside Comma is still recorded, because its payment is confirmed.
- Comma does not change or cancel a store subscription. The Stripe change and cancel APIs answer 409 `subscription_managed_by_store`. The Stripe portal stays open: it changes only Stripe objects, such as past invoices, payment methods, and a Stripe subscription that the store channel did not replace. The billing summary names the subscription's `provider`.
- Credits for a plan change follow one rule for every provider. A change at time T from tier P to tier N, with the old cycle [S, E), issues `N × (the new payment's share of its cycle) − P × (E − T) / (E − S)`. Stripe and Google prorated upgrades keep the cycle, so this equals `(N − P) × (E − T) / (E − S)`.
- An App Store upgrade starts a new period at T. [PaidCycles](../../systems/apps/billing_commerce/lib/billing_commerce/paid_cycles.ex) records it as a replacement (`payment.replaces`): the old payment's cycle ends at T, that payment's later unissued Cycles become `replaced`, and the first new Cycle subtracts the old tier's unused share. Issued Grants keep their credits and expiry. A `replaced` Cycle never issues.
- A downgrade, a cadence change, or a renewal takes effect only through the store's renewal payment and its product.
- A store refund uses [PaymentRights](../../systems/apps/billing_commerce/lib/billing_commerce/payment_rights.ex) with the store `payment_id`. An upgraded App Store transaction is not a refund.

App Store ([BillingApple](../../systems/apps/billing_apple/lib/billing_apple.ex)):

- The App Store product id is the Comma plan key. The plan selects the Package Version.
- `POST /v1/comma/workspaces/:id/billing/store/intent` checks the plan and the channel rule. It returns the Billing Account's `appAccountToken`: its `apple` Provider Customer id, a UUID made on first use.
- `POST /v1/comma/workspaces/:id/billing/store/transactions` takes a transaction id from the client. The client finishes the StoreKit transaction after this request succeeds. The request answers 422 `store_transaction_not_recordable` for a transaction that can never be recorded (another app's, a free offer, an unknown account token, a `FAMILY_SHARED` transaction, or a sandbox purchase of another owner), and the client finishes it too. App Store notifications for these same reasons answer 200. After any other failure, the client keeps the transaction and reports it again later.
- `POST /v1/comma/billing/apple/notifications` takes App Store Server Notifications V2.
- A client report and a notification only name a transaction. [Transactions](../../systems/apps/billing_apple/lib/billing_apple/transactions.ex) reads it from the App Store Server API, with the In-App Purchase key, before it records anything. The App Store over TLS is the authority, so Comma does not check the JWS signatures.
- A subscription payment covers `[purchaseDate, expiresDate)`, because sandbox periods last minutes. A renewal replaces no earlier payment. A renewal of a recorded subscription keeps the subscription's Billing Account.
- An `isUpgraded` transaction records nothing. A price of 0 (a free offer) grants nothing. A revoked transaction is a full refund.
- Status follows the subscription's latest transaction: 1 and 4 are `active`, 3 is `past_due`, 2 and 5 are `canceled`. Auto-renew off sets `cancel_at_period_end`. Another auto-renew product sets `scheduled_plan`.
- A transaction that the production App Store does not know is read from the sandbox. App Review and TestFlight buy there and pay nothing. A sandbox transaction is recorded only when the email of the Billing Account's workspace owner is at `cue.surf` or `comma.surf` (`BillingApple.sandbox_email_domains/0`). For other owners it is not recordable (`apple_sandbox_not_allowed`). The App Review account uses one of these domains.

Owners and entry points:
[Billing accounts](../../systems/apps/billing_core/lib/billing_core/accounts.ex),
[PackageCatalog](../../systems/apps/billing_commerce/lib/billing_commerce/package_catalog.ex),
[Subscriptions](../../systems/apps/billing_commerce/lib/billing_commerce/subscriptions.ex),
[Entitlements](../../systems/apps/billing_core/lib/billing_core/entitlements/policy.ex),
[Credits](../../systems/apps/billing_core/lib/billing_core/credits.ex),
[Charges](../../systems/apps/billing_core/lib/billing_core/charges.ex),
[FeeControl](../../systems/apps/billing_core/lib/billing_core/fee_control.ex).

### Paid Teams

Teams self-service purchase reuses Billing Account, its pending Checkout, Organization, Membership, Subscription, and Cycle. It adds no entity.
The Account reserves an Organization UUID before Checkout. Its fixed pending request holds the organization name, owner email, and seat quantity.
The Account's `teams_subscription_required` value selects paid admission. Existing Accounts retain their policy. Operator invite signup remains available.

Self-serve Teams Organizations reuse Billing Account and Organization. They add no entity.
`Orgs.create_org(attrs, billing_tier: :self_serve)` bills the Organization to `ba_teams_<org.id>` and sets the Account's `teams_self_serve` value.
The Organization receives no `bridge_platform_unlimited` default entitlement, so its balance starts at zero. A database check rejects an Account with both `teams_self_serve` and `teams_subscription_required`.
`TeamsAccess.check/1` returns `{:ok, :self_serve}`. Membership additions and Task admission continue, but FeeControl refuses platform-paid model, compute, and storage use until paid or manual credits exist.
Paid-seat pool backfill skips the Organization. `TeamWorkspacePool.grant_manual_pool/1` can fund its Team Workspace pool. Stripe and M2square renewal refuse it (`teams_self_serve_account`).
A registered Comma User creates one with `POST /v1/comma/me/team-workspaces` (`name`, optional `slug`, and `idempotency_key` in the body or the `Idempotency-Key` header), through `Comma.Ports.CftBridge.create_self_serve_team_workspace/2` and [SelfServeTeamWorkspace](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/self_serve_team_workspace.ex). One BFT transaction creates the Organization, the creator's `owner` Membership, and a `provisioning` binding (no consent step: the creator asked). The accepted-invitation path (`TeamWorkspaceBridge.accept_member_binding/1`) then ensures the pool, provisions the Team Workspace, and activates the binding, and `team_workspace.self_serve_created` is audited once with `source: "comma_client"`. The answer is 201 with the Team Workspace and the Organization. The Organization id is a hash of the Comma user and the key, so a repeated or concurrent request with the same key resumes the same Organization. A failed provision keeps the rows and answers 503 `team_workspace_provisioning_failed`; a retry resumes them, and a request for the slug of the creator's own unfinished self-serve Organization (no active Team Workspace yet) resumes it under any key with the requested name, so the creator keeps the chosen slug. The slug of an active Organization is taken, also for its creator. Other answers: 422 `invalid_name` / `invalid_slug` / `reserved_slug`, 409 `slug_taken` / `idempotency_key_conflict`, 429 `rate_limited` (per Comma user, Redis, fails closed with 503) or `self_serve_org_limit_reached` (`:self_serve_max_orgs_per_owner` self-serve Organizations owned, default 5), 403 for a guest, unverified, or inactive account.
Operator and invite Organizations keep the `:default` tier and its `bridge_platform_unlimited` default entitlement. New paid signup Organizations (`Orgs.create_org(attrs, billing_tier: :paid_teams)`) bill to `ba_teams_<org.id>` with `teams_subscription_required = true` and receive no `bridge_platform_unlimited` grant, so their CFT execution shares the Organization's `ba_team_pool_<org.id>` credit pool with Team Comma Workspaces.
[PaidSignup](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/paid_signup.ex) owns this bootstrap and its recovery.

The product terms are USD 80 per seat per month, paid quarterly (USD 240 per seat per quarter).
Stripe self-service checkout requires at least 100 seats (quarterly cadence `month` with `interval_count = 3`, initial payment at least USD 24,000 before tax). Promotion codes and adjustable Checkout quantities are not offered.
M2square local payment (Latin America: PE, EC, BR, CL, disabled by default per country) serves the mutually exclusive 30–48 seat tier; 49–99 seats cannot be purchased through either channel.
The stable lookup key is `bridge_for_teams_seat_quarterly_v1`. The existing monthly Teams Product is reused.
This is a Teams license, with zero personal model credits. Members supply their model subscriptions or API keys.
Normal catalog resolution uses the Tenant's own Profiles ([AccountPool](../../systems/apps/salix_agent/lib/salix_agent/account_pool.ex), `catalog_attempts/4`).
Signup does not assign a platform Router. Existing operator-managed platform Router policy and compute/storage defaults remain separate.

M2square quarterly prepaid terms reuse `Billing Account`, `Subscription` (`source_type: "m2square_term"`), and `Cycle` as the sole seat-entitlement authority.
The `billing_m2square_orders` table in `BillingCore.Repo` is a channel-order, target-slot (`target_slot`), and locked-price projection only; it does not store national IDs, tax IDs, or phone numbers.
Under the `billing_accounts` row lock, [SubscriptionCheckout](../../systems/apps/billing_commerce/lib/billing_commerce/subscription_checkout.ex) blocks new Stripe reservations while an unexpired paid `m2square_term` cycle or a pending M2square order within its 1-hour window exists.
[PaidCycles](../../systems/apps/billing_commerce/lib/billing_commerce/paid_cycles.ex) records positive `teams_seats` allocations and exposes `revoke_payment_source!/5` to revoke one exact payment-source key without modifying other allocations on the same Cycle or Account. It also stores per-invoice confirmation email eligibility and 60-second send leases under `source_metadata["confirmation_emails"]` using the same lock order.
[TeamsAccess](../../systems/apps/billing_core/lib/billing_core/teams_access.ex) admits any positive paid `teams_seats` allocation, provides `coverage/1,2` for single-query current and contiguous-future coverage reads, and provides `batch_admin_summary/2` for bounded single-query owner and admin summaries on the signup chooser.

`GET /signup/teams` starts public paid signup. A signed-in user with existing organizations sees a paginated organization chooser (`Orgs.list_user_orgs_with_roles_page/3`) unless `mode=new` is requested. Member rows perform zero billing queries. Owner and admin rows read `TeamsAccess.batch_admin_summary/2` with a 1-second timeout and show an unavailable state on error.
The signed browser session owns its purchase ID (`:teams_purchase_id`) and sets `:teams_purchase_requires_p` for newly issued purchases. Checkout return URLs include `&p=<purchase_id>`. `GET /signup/payment` polls `GET /signup/payment/status` at most 15 times at 2-second intervals per page load; the `:browser_json` pipeline skips authenticated session loading so status polling performs zero database writes. Both endpoints verify purchase ownership before reading `PaidSignup.purchase_state/1` and return an unmatched state with zero lookup or session cleanup on mismatch.
Only a verified Stripe callback with a confirmed cash payment, or a verified M2square order confirmed via upstream verifyStatus, can provision the reserved Organization and its owner Membership. Organization provisioning allocates a bounded readable slug by trying each slug candidate in its own BFT transaction before falling back to `team-<org_id hex>` and random suffixes. Every candidate follows the Organization slug policy, and checkout accepts only an Organization name that the policy accepts.
The handler reads the current Subscription, Invoice, Price, and payment. It checks local ownership, the fixed Checkout request, and the minimum terms.
The chosen email owns the Organization. Checkout email changes cannot change that owner. Payment and the return URL grant no login Session.
The owner signs in through the existing email-verification flow or slugless email workspace recovery (`LoginLinks.request_workspace_links/2`, which runs asynchronously after synchronous rate limits and never issues magic links for SSO organizations). Each sign-in email carries its own bounded `next` destination instead of a shared session return key. Checkout requires configured email login.
A newly recorded eligible paid Stripe invoice schedules one post-commit confirmation email through `BillingStripe.Events.after_commit/1` and `PaidSignup.after_commit/1`. Pre-existing recorded invoices without a `confirmation_emails` entry trigger zero confirmation emails.
`DashboardSettings.general/3` keeps `"billing" => nil` for unmanaged organizations and adds `"billing_policy"` (`"unmanaged"` with `member_count`, or `"managed"`). A self-serve Organization also reports `"unmanaged"`. The first-run onboarding wizard (`DashboardOnboardingWizard`) accepts an explicit `org` parameter, verifies membership on every step, and returns 403 `organization_unavailable` whenever the `org` parameter key is present with an empty, invalid, or unauthorized target; it falls back to the user's first organization only when the `org` parameter key is omitted.

Organization creation commits in BFT before Billing records the paid Subscription. These databases do not share an atomic transaction.
If Billing fails afterward, the Organization can exist without active paid access. The pending Checkout remains available for event redelivery.
Redelivery reuses the reserved Organization idempotently before recording the payment.
Only a completed Billing allocation makes the return page report readiness. There is no background reconciliation or callback delivery liveness claim.

The Cycle's existing invoice/PaymentIntent allocation records `teams_seats` and its paid interval. It issues no positive-credit Grant on `ba_teams_<org.id>`.
[TeamsAccess](../../systems/apps/billing_core/lib/billing_core/teams_access.ex) reads these facts independently of model-credit admission.

### Team Workspace Credit Pool

Paid and self-serve Teams organizations with a provisioned pool share one credit pool
(`ba_team_pool_<org.id>`, `surface: "comma_team_pool"`, `product_owner_type: "organization_team_pool"`).
CFT Swarms use the pool through `ba_teams_<org.id>` and have no member cap.
Team Comma Workspaces use the same pool through `ba_team_ws_<workspace.id>` and have a monthly member cap.
Personal Workspaces use their own `ba_comma_<workspace.id>` accounts.
CFT accounts with an active `unlimited_metered` entitlement keep their separate billing.
New paid CFT organizations do not receive the legacy `bridge_platform_unlimited` grant.

The pool uses `credit_grants` and `credit_ledger` for seat credits and prepaid top-ups.
Charges consume eligible grants in order of expiry, priority, `valid_from`, and ID.
Grants with no expiry sort last.
Seat credits therefore run out before non-expiring prepaid credits.
Prepaid grants can fund usage in months with no seat window.
The Comma Team Workspace overview shows the expiring and prepaid parts of the active balance to organization owners and admins.
With a seat window, the existing member usage window applies.
Without one, the member cap counts ledger charges from the start of the UTC calendar month to the start of the next month.
Usage follows the member across Team Workspace bindings within the organization.
The member cap gates admission only: admission checks the estimated cost. Settlement debits the pool for a completed call's whole charge, with or without a seat window, and records only a pool shortfall as grace.
Tenant-funded LLM calls bypass credit admission and settlement.
Reuse of `credit_grants` alone is insufficient because a quarterly Teams payment must be sliced into monthly UTC windows with due-only grant issuance (`issued <= due`), order-independent seat-delta proration, per-member monthly spending caps that survive workspace rebinding, and cross-database binding version watermarks that fence out-of-order revocations.

Comma Admin reads and funds the pool of an organization for platform operations ([Comma.Admin.Organizations](../../systems/apps/comma_core/lib/comma/admin/organizations.ex), [AdminOrganizationCommands](../../systems/apps/comma_web/lib/comma_web/admin_organization_commands.ex)). `GET /v1/comma/admin/organizations[/:org_id]` is a read-only projection of the CFT organization ([CommaAdminOrgs](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/comma_admin_orgs.ex) through `CftBridge.list_orgs_for_admin/1` and `get_org_for_admin/1`, 503 when CFT is unreachable), the Team Workspace feature flag, `TeamsAccess` coverage, and the pool and its windows. A human Comma admin (never the deployment bearer) grants monthly pool credits (`POST .../pool-grants`: `seats`, `start_month`, `months`) and voids the future months of a grant (`POST .../pool-grants/:command_id/void`) as receipted Admin commands (`grant_org_monthly_pool`, `void_org_monthly_pool`, `target_type: "organization"`). The org and its billing account come from CFT, and the credits from `credits_per_seat`. The allocation key `comma_admin:<command_id>:YYYY-MM` names the audit event of the grant. It adds no entity.

- **`team_workspace_pools`** (PK `org_id`, owner: [TeamWorkspacePools](../../systems/apps/billing_core/lib/billing_core/team_workspace_pools.ex)): one pool anchor per organization storing `pool_billing_account_id`, `org_billing_account_id`, `default_member_cap_credits` (`80_000_000`, `bigint`), and `credits_per_seat` (`80_000_000`, `bigint`).
- **`team_workspace_pool_windows`** (PK `tpw_*`, owner: [TeamWorkspacePool](../../systems/apps/billing_commerce/lib/billing_commerce/team_workspace_pool.ex)): authoritative non-overlapping UTC calendar-anchor monthly `[period_start, period_end)` windows sliced by [MonthlyWindows](../../systems/apps/billing_commerce/lib/billing_commerce/team_workspace_pool/monthly_windows.ex).
- **`team_workspace_pool_allocations`** (PK `tpa_*`, `UNIQUE (provider, payment_key, window_id)`, owner: [TeamWorkspacePool](../../systems/apps/billing_commerce/lib/billing_commerce/team_workspace_pool.ex)): maps each paid Stripe, M2Square (`m2square:<mch_order_id>`), or manual source to a window and optional `credit_grants.id` (`planned` / `active` / `suspended` / terminal `revoked`). Seat grants keep provider payment attribution on their allocations. Prepaid grants store the Stripe PaymentIntent in their own metadata. [CycleScheduler](../../systems/apps/billing_commerce/lib/billing_commerce/cycle_scheduler.ex) runs `run_due_team_pool_allocations/1` to materialize due windows.
- **`team_workspace_member_caps`** (PK `member_billing_account_id` = `ba_team_ws_<workspace.id>`, owner: [TeamWorkspacePools](../../systems/apps/billing_core/lib/billing_core/team_workspace_pools.ex)): per-member monthly cap, `binding_id`, `binding_version`, and `active`/`suspended` status (`suspended_at`). Missing rows fail closed in [FeeControl](../../systems/apps/billing_core/lib/billing_core/fee_control.ex) and [RepoCharges](../../systems/apps/billing_core/lib/billing_core/repo_charges.ex); pre-suspension in-flight calls (`authorized_at <= suspended_at` on the original `binding_version`) settle once.
- **`team_workspace_binding_watermarks`** (PK `(org_id, bft_user_id)`, owner: [TeamWorkspacePools](../../systems/apps/billing_core/lib/billing_core/team_workspace_pools.ex)): monotonic `(last_version, last_op, binding_id, target_workspace_id)` fence so revocations arriving before first provision cannot be undone by stale replays.
- **`team_workspace_member_usage_windows`** (PK `(org_id, bft_user_id, window_id)`, owner: [RepoCharges](../../systems/apps/billing_core/lib/billing_core/repo_charges.ex)): monthly `used_credits` and `pool_debited_credits` keyed by `(org_id, bft_user_id, window_id)` so rebinding a member's workspace preserves current-month usage.
- **Team Comma Workspace (`comma_workspaces` with `kind = "team"`)** (owner: [TeamWorkspaces](../../systems/apps/comma_core/lib/comma/team_workspaces.ex)): organization-managed per-member workspace (`org_id`, `org_name`, `org_salix_tenant_id`, `bft_user_id`, `binding_id`, `binding_version`, `UNIQUE (org_id, owner_user_id) WHERE kind = 'team' AND status NOT IN ('deleted', 'suspended')`) billed to `ba_team_ws_<workspace.id>`, isolated from personal `kind = "standard"` workspaces, personal billing, personal IM channels, and personal account deletion; skips Synchronicity Drive provisioning during convergence. Archived (`suspended`) team workspaces retain `owner_user_id` pointing to the soft-deleted user row to preserve the non-null foreign key and audit lineage while remaining excluded from active listings and the active partial unique index. Its `org_name`, `org_slug`, `org_icon_hash`, `org_status`, `org_model_policy` and `org_role` columns are an explicit read-only projection of the CFT `Organization` and the owner's `OrgMembership` role ([TeamWorkspaceProjection](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/team_workspace_projection.ex) -> `TeamWorkspaces.apply_org_projection/1`), not a second authority: `organizations.team_projection_version` increases with each projected change and fences `org_projection_version` (org fields) and `org_role_version` (role), so stale or reordered snapshots never roll back. `org_icon_hash` is a cache key, never the icon bytes: the workspace payload sends `org_icon_url` (`GET /v1/comma/workspaces/:id/org-icon?v=<org_icon_hash>`, which reads the icon live from CFT for the workspace owner). `org_role` is for UI display only and never authorizes an organization management write. `name` follows `org_name` until the owner renames the workspace.
  Each new Team Workspace has its own Group and Router Agent in the Organization's Salix Tenant. CFT owns that Tenant and its VM configuration.
  CFT reconciliation creates the Tenant. Workspace convergence retries a missing Tenant and creates the Group and Router when the Tenant exists.
  The Organization manages VM settings for its Tenant.
  Existing Team Workspaces with independent Tenants keep their Tenant, Group, and Router when a member returns.
  Suspension, unbinding, self-leave, and personal account deletion revoke the departing member's access and clean up the affected Group.
  Other Groups and the Organization's Tenant configuration remain available.
  The Workspace Tenant index enforces uniqueness for `standard` Workspaces. Guest Workspaces continue to share the guest Tenant.
- **Lost team Workspace (client projection, no entity)** (owner: [Workspaces](../../clients/packages/core/src/workspaces.ts)): when a list read drops the team Workspace the app works in (the member left or was unbound), the client core keeps the selection on it and stores its summary under the account's device meta `lostWorkspace`. Until the person selects another Workspace (`workspace.select`), every resolution without a matching explicit Workspace is null and `workspace`/`workspaces` carry `lost`: nothing falls back to the personal Workspace. Drafts stay where they were typed. Quick Chat's helper keeps its words and sends nothing until the person chooses another target, and Main and the core refuse such a send (`workspace_lost`); AirDrop intake (failure `workspace`) and the Raycast extension (`workspace_lost`) refuse too. Quick Chat's target and the desktop call name the workspace and its payer (`Acme · Company funded`, `Personal`) before a send or a call starts. A team Workspace has no desktop calls (product decision, zanwei.guo, 2026-12-01): its Home shows no call button, Settings hides Voice, and `voiceCall.start` refuses it (`forbidden`). A non-team Workspace that leaves the list still falls back to the first.

- **`comma_team_binding_watermarks`** (PK `(org_id, bft_user_id)`, owner: [TeamWorkspaces](../../systems/apps/comma_core/lib/comma/team_workspaces.ex)): Comma-database monotonic `(binding_id, last_version, last_op, target_comma_user_id, target_workspace_id)` fence because `Comma.Repo` and `BillingCore.Repo` are separate databases; prevents out-of-order or pre-provision revocations from being undone by stale replays.
- **Domain-scoped Task Requests (`comma_task_request_grants.org_id`, `comma_task_requests.org_id`)** (owner: [TaskRequests](../../systems/apps/comma_core/lib/comma/task_requests.ex)): nullable `org_id` partitions personal (`NULL`) and per-organization colleague grants/requests while reusing `sender_group_id`.
- **`org_member_comma_bindings`** (PK `id`, `UNIQUE (org_id, user_id)`, partial `UNIQUE (org_id, comma_user_id)` on active/pending_acceptance/provisioning rows, partial `UNIQUE (org_id, comma_email)` on active/pending_signup/pending_acceptance/provisioning rows, owner: [TeamWorkspaceBindings](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/team_workspace_bindings.ex)): BFT-owned consent-gated mapping from an organization member to a Comma user and Team Comma Workspace (`pending_signup` -> `pending_acceptance` -> `provisioning` -> `active` -> `suspended` | `unbound`) with a monotonic `binding_version` fence. Reuse of `org_memberships` is insufficient because a member can exist in the directory without a Team Comma Workspace, rebinding to another Comma account must preserve `(org_id, bft_user_id)` usage while suspending the prior workspace, and cross-database revocation requires transactional outbox retry ([TeamWorkspaceSync](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/workers/team_workspace_sync.ex)) paired with [TeamWorkspaceBridge](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/team_workspace_bridge.ex). A Comma user acting on the org through a Team Workspace is authorized by [TeamWorkspaceAdminAuth](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/team_workspace_admin_auth.ex), which reads the `active` binding and the live `org_memberships` role on every request and keeps no role copy. The Comma client's Team Workspace settings read the org through [TeamWorkspaceAdminRead](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/team_workspace_admin_read.ex), a role-shaped read-only projection of these rows, `org_memberships`, the SSO connection (never its secret), `TeamsAccess`, and the Team Workspace pool; it adds no entity. A self-leave (`TeamWorkspaceBridge.leave_org/3`, Comma `POST /v1/comma/workspaces/:id/leave`) removes the `org_memberships` row and suspends the binding in one transaction, and the suspended Team Comma Workspace keeps its data for a re-invite. [Memberships](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/memberships.ex) keeps at least one org owner: under the org row lock it refuses to remove or demote the only owner (`:last_owner`; a self-leave answers `409 sole_owner_must_transfer`). Its member writes (invite, role, cap, unbind, remove) run in [TeamWorkspaceAdminMembers](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/team_workspace_admin_members.ex). `initial_cap_credits` holds the monthly cap chosen at invitation until activation creates the billing cap with it; it is a value of the binding, not a second cap authority. The Router of an active Team Workspace makes the same settings reads and writes with the `team_workspace.*` tools ([SalixAgent.Tools.TeamWorkspaceAdmin](../../systems/apps/salix_agent/lib/salix_agent/tools/team_workspace_admin.ex) -> [CommaWeb.TeamWorkspaceAdminTools](../../systems/apps/comma_web/lib/comma_web/team_workspace_admin_tools.ex)): the server builds the principal from the sealed sender and the calling Group with `source: "comma_agent"`, never from tool arguments, and a write runs at once with no confirmation step (product decision D3); it adds no entity. Only a live org `owner` (the CXO) reads and changes every Agent Swarm with the `team_workspace.swarm_*` tools ([TeamWorkspaceAdminSwarms](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/team_workspace_admin_swarms.ex), capabilities `:read_swarm_usage` and `:manage_swarm_models`, the only `owner`-only ones); an `admin` or `member` gets `org_owner_required` (a refused write leaves a `denied` audit row, a refused read none), and a demoted owner is refused on the next call. `swarm_usage` lists the `standard`, `cxo` and `privacy` Projects with the usage of their dashboard snapshots ([Analytics](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/analytics.ex) `org_swarm_usage/3`); a `privacy` row has token usage only, with no conversation count, and no row has a conversation, Task, message, meeting or chat. The model writes reuse `Projects.set_default_task_model/3` and `Agents.update_agent/3` for the swarm's Router, refuse a choice the org does not allow (`Models.allowed?/3`) or no enabled account serves (`Models.served?/2`), refuse any choice with `models_unavailable` while the catalog or what serves each model cannot be read in full, and write a `team_workspace.manage_swarm_models` audit row with `metadata.project_id`, so the audit trail hides it as it hides the Project; they add no entity. Tenant-level configuration that every Group of a Salix Tenant shares (MCP definitions, Tenant-scoped plugin definitions, a custom OAuth provider, the Tenant's own OAuth provider app) is written from a Group of a Team Workspace only by a live org owner or admin: [CommaWeb.TenantConfigWrites](../../systems/apps/comma_web/lib/comma_web/tenant_config_writes.ex) asks CFT for `:manage_tenant_config`, which audits the grant or refusal with the named operation, and refuses a Collaborative Task Group the Team Workspace hosts. The Agent tools reach it through [SalixAgent.TenantConfigWrites](../../systems/apps/salix_agent/lib/salix_agent/tenant_config_writes.ex). A member still binds, enables, and connects that configuration in their own Group. A personal or guest Workspace and a Group of no Comma Workspace (a CFT Swarm) keep their rules; it adds no entity.
- **Personal link (`org_memberships.personal_comma_user_id`, `personal_link_version`, `personal_linked_at`; partial `UNIQUE (org_id, personal_comma_user_id)`)** (owner: [PersonalBridge](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/personal_bridge.ex)): an organization member's own personal Comma account, so that work can move between the organization and that member's personal Comma without a Team Workspace. It is a value of the membership, not a new entity: it lives and dies with the `org_memberships` row (removal deletes it, a rejoin gets a new `id`), and a Team Workspace that stops does not touch it. It is independent of the Team binding and may name another account of the same person (a work and a private Comma account); one Comma account never belongs to two members of one organization, by a `pending_acceptance`, `provisioning` or `active` binding (the binding table's unique index states; a removed member's `suspended` binding keeps its account as history only) or a personal link ([OrgCommaAccounts](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/org_comma_accounts.ex)): every Team binding write that gives an account (create, claim, accept) and every personal link write takes the organization row lock first and then checks both tables, with each table's unique index as the backstop. A link is made only from both signed-in sides: Comma (`POST /v1/comma/me/cft-personal-links/requests` with a PKCE S256 challenge, a full registered session) gets a sealed request, the member approves one organization in the dashboard (`POST /dashboard/api/v1/orgs/:org/personal-link/approve`), and Comma completes it with the sealed grant and the verifier (`POST /v1/comma/me/cft-personal-links`). Request and grant last ten minutes; the grant fixes the Comma account, the starting client and the membership's `(id, personal_link_version)`, so it works once. Completion reads the grant's expiry, the active organization, the membership and the active member user again under the organization row lock. Rollout: a BridgeForTeams from before writes Team bindings without that lock, so making links is off in prod (`bridge_for_teams.personal_link_writes_enabled`, `{:error, :personal_link_disabled}`) until every BridgeForTeams node runs the release with the locked Team writes; Unlinking and erasure always run. Turning it off alone does not make a rollback safe, because a release from before would bind an account that is already another member's personal link: roll back past this release only with the switch off, requests in flight drained and `PersonalBridge.rollback_check/0` answering `:ok` (no personal link left). While personal links must be kept, this release is the rollback floor: turn the switch off and keep the code. A chat link (`ProviderUserLink`) or a matching email never makes one. Every link, unlink (Comma `DELETE /v1/comma/me/cft-personal-links/:org_id`, dashboard `DELETE /dashboard/api/v1/orgs/:org/personal-link`) and erasure with the Comma account advances `personal_link_version`, so a request's `(membership_id, personal_link_version)` snapshot stops matching; each is audited. The member-role changeset never writes these columns. The organization switches `organizations.allow_cft_to_personal` and `allow_personal_to_cft` (both `false` by default; owner or admin, checked again under the organization row lock, `GET`/`PUT /dashboard/api/v1/orgs/:org/settings/task-handoff`, audited `org.task_handoff.updated`) gate the two handoff directions. `allow_personal_to_cft` also covers the summary the Swarm Router chooses to send back with `task_request.report`. `PersonalBridge` gives the handoff paths live reads, each only for an active organization, member and member user (switches, membership and link, the organization's members with a personal link, Team binding, project role, conversation audience, link list and dispatch targets by source `personal_link` or `team_binding`) and Comma reaches them through `Comma.Ports.CftBridge`; a BridgeForTeams without them answers `bft_subsystem_unavailable`.
- **Comma for Teams reply of a personal Task Request (`comma_task_requests.cft_reply_draft`, `cft_reply_status`, `cft_reply_published_content`, `cft_reply_published_at`)** (owner: [TaskRequests](../../systems/apps/comma_core/lib/comma/task_requests.ex), [CftPersonalHandoff](../../systems/apps/comma_core/lib/comma/cft_personal_handoff.ex)): values of a request an organization's Group sent to a member's own or a colleague's personal Comma (see Task Request), kept apart from `task_reply` so that sent views, pushes and releases from before never read a draft or a suppressed reply.
  Each new or changed pending binding and each admin resend adds a `send_binding_invite` outbox row in the binding transaction.
  [TeamWorkspaceInvites](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/team_workspace_invites.ex) sends the email only if that binding version is still pending.
  The email has a text and an HTML part in English or Chinese. It names the inviter and the team workspace (with the Organization's icon as an inline attachment when it is PNG, JPEG or GIF, else its initial), has one Join button to Comma on the web, and names the address to sign in with. The text part also says where the invitation is: the account menu at the bottom left, Switch workspace › Invitations.
  An admin can withdraw a pending invitation by unbinding it.

CFT owners and admins manage cards, one-time top-ups and auto top-up settings through the CFT dashboard API.
The settings and saved card summary belong to `team_workspace_pools`.
Stripe charges use USD cents. Each cent buys 10,000 credits. Prepaid Grants have no expiration date.
The auto top-up threshold tests the total spendable pool balance. The cap counts successful auto top-ups in the current UTC calendar month.
Hosted Stripe Checkout supports initial card setup and one-time credit purchases.
The Billing Portal manages cards held by Stripe. Customer updates refresh the saved summary.
Before it sends a new payment, the worker verifies that the Stripe default matches the saved card.

- **`org_auto_topup_jobs`** (owner: [OrgAutoTopupWorker](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/org_auto_topup_worker.ex)).
  One job identifies one Stripe request for a shared pool after a committed charge, or after an admin saves enabled settings. A Grant exists only after a successful payment.
  A settings save checks the pool once after commit, so a pool already below its threshold is charged at once. Enabling requires a saved card.
  The job stores the Stripe idempotency key and the payment terms. A partial unique index reserves one in-flight job per organization.
  The worker checks the current settings, balance and monthly cap before it calls Stripe. Successful webhook deliveries settle the same job and Grant.
  A confirmed card failure closes the job and pauses auto top-ups. The configured alert hook runs after commit.
  The cycle scheduler checks at most one aged job per tick. It reuses the original request and Stripe key only within 23 hours.
  A job with an unknown outcome keeps its reservation after that window. Stripe webhook delivery can still settle it.

Cancellation preserves the paid interval. A failed renewal does not extend it. Full refunds and lost disputes revoke that payment's remaining seat rights and pool allocations.
Open disputes suspend those rights. Partial refunds preserve them.
Full refunds and lost disputes also revoke the unspent portion of the selected prepaid grant.
Current payment reads prevent an old invoice replay from restoring revoked rights. Existing `BillingCommerce.PaymentRights.apply/3` preserves the repository baseline lock-then-read provider invariant (see `subscriptions.ex:180-186`), while all new Team Workspace Pool financial transactions perform zero external calls inside database transactions and, when invoked at top level, `RepoCharges` dispatches analytics strictly after its DB transaction commits.

Human owner policy decision (2026-11-27, darksky, Jimmfly, zanwei.guo; updated 2026-12-02, darksky): organization directory membership is not hard-capped at `purchased_seats` and has no 101st-member paywall; `purchased_seats` strictly anchors the shared credit pool (`$80 × purchased_seats / month`) and renewal minimums remain anchored to package/licensed seat floors rather than directory headcount. For new paid CFT organizations, CFT execution (`ba_teams_<org.id>`) shares `ba_team_pool_<org.id>` with Team Comma Workspaces (no `bridge_platform_unlimited` grant); existing organizations keep their existing `bridge_platform_unlimited` grant until an operator manually switches them.
[Memberships](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/memberships.ex) still requires an active subscription (`teams_subscription_required`) for managed organizations before adding new Memberships, serializes additions under the Organization row lock, and cascades crash-recoverable Team Comma Workspace revocation when a member is removed.
No expiry or refund deletes Users, Memberships, Projects, Messages, files, or credentials.

Paid expiry refuses new work, including BYOK input, before its canonical Conversation Message commits.
[ConversationActor](../../systems/apps/salix_im/lib/salix_im/conversation_actor.ex) checks user and provider input, mail interactions, loop wakes, and scheduled Task commands.
An exact committed-message retry retains its original result. Agent output, tool completion, and work already accepted before expiry continue.
Direct BFT user Task creation checks before calling Salix. Other user Task creation checks before station invitation or sandbox reservation.
A Task derived from its owner's committed parent Message inherits that accepted input. Station Tasks use the same canonical input boundary.
Schedules and pending occurrences remain stored. They cannot execute new work during expiry and can resume after renewal.
Billing failure returns an actionable dependency error. There is no full child scan, polling loop, or expiry timer.
Each new Message needs one indexed Account/Cycle read with a one-second query timeout. A direct Task needs at most two such reads.

Organization admins on Stripe manage payment methods, invoices, and cancellation through the restricted Stripe portal from Settings, General (omitted for M2square-only Organizations without a Stripe customer).
Active M2square Organizations without a paid future cycle can purchase one contiguous renewal quarter in advance covering at least their licensed seats (minimum 30 seats); once any paid term ends, admins can purchase another quarter via Stripe (100+ seats) or M2square (30–48 seats) without a directory-headcount floor.
An existing active or past-due Stripe subscription directs the admin to its billing portal instead of creating another subscription.
Provider synchronization is an explicit mainline release operation, not a migration or request action:

```sh
bin/comma eval 'Comma.Release.sync_teams_billing(dry_run: true, max_attempts: 3)'
bin/comma eval 'Comma.Release.sync_teams_billing(max_attempts: 3)'
```

The dry-run reads Stripe without catalog writes. Synchronization reuses the monthly Teams Product, rejects price drift, and records the quarterly mapping.
Read staging's active Stripe account before selecting a sandbox. Configure and exercise that sandbox before live.
If the live Price already exists, copy its commercial terms to the staging sandbox. Provider IDs remain separate mappings.
Use the existing Comma Stripe webhook and secret. Unmerged artifacts cannot be deployed to staging or production.
Each M2square country (`PE`, `EC`, `BR`, `CL`) stays `enabled = false` until operators register Comma's outbound egress IPs with M2square, configure Cloudflare/ingress IP allowlisting for `/v1/billing/m2square/webhook` (M2square South America callback IPs `18.228.164.232`, `18.228.73.43`, `54.233.252.236`, `54.94.8.45`, or an updated environment-specific IP list confirmed in writing by M2square, with direct origin bypass blocked), and verify in the M2square sandbox that `pay` returns a single `data` item with matching currency and `verifyStatus` binds `(mchOrderId, orderId, orderType = "PAYMENT")`.
Salix Admin (`/dash/m2square`, stored in `ctl/system/m2square_settings.json` with conditional CAS writes) is the sole authority for enabling each currency and its allowed `payment_types` (defaulting all four currencies off and failing closed on read errors), strictly isolated from local webhook/reconciliation settlement paths.
Browser payment entry mints a signed 1-hour `QuoteToken` locking payable seat bounds and local quote parameters against a shared FX 24-hour hard-TTL deadline; submissions after expiry are rejected under the `billing_accounts` row lock on both Stripe and M2square without mid-flow refresh.
`EC` uses a 1:1 USD peg (`ECS`) without external FX quotes; enabling `PE`, `BR`, or `CL` additionally requires third-party acquiring FX clearance for Stripe FX Quotes or an authorized `FX.Provider`.
Setting `enabled = false` stops new quotes and orders for that country while preserving `verifyStatus` reconciliation, webhook convergence, and `REVERSED`/offline-refund handling for existing orders.
The signed-callback and SQL tests in [TeamsPaymentContractTest](../../systems/apps/bridge_for_teams_web/test/teams_payment_contract_test.exs) and [M2squareTeamsPaymentContractTest](../../systems/apps/bridge_for_teams_web/test/m2square_teams_payment_contract_test.exs) exercise the purchase and admission chain.
The retained Billing models still cover journal commit and payment-allocation safety. This feature adds allocation data, not another transaction protocol.
They do not prove BFT provisioning, seat counting, external identity verification, provider delivery, or runtime conformance.

Self-hosted Workspace convergence reuses Credit Grant and the existing
`unlimited_metered` entitlement policy. It issues one idempotent grant per Workspace
through [WorkspaceConvergence](../../systems/apps/comma_core/lib/comma/workers/workspace_convergence.ex).
BillingCore remains the grant and admission authority. No separate self-hosted billing identity is introduced.

Hosted Comma registration reuses User eligibility and Credit Grant. New self-service
Eligible Users receive 20,000,000 credits without expiry in their earliest non-deleted
owned Workspace, only on their registration UTC day. Historical and admin-created
Users are ineligible. Plus addresses and configured excluded email domains do not
receive the gift. New `gmail.com` registrations can receive the gift with dots in
the username when email verification succeeds and no prior registered User has
that canonical Gmail address. Gmail eligibility removes username dots and the plus
tag. It does not map `googlemail.com` or other domains to Gmail.
A prior User consumes eligibility even without a gift, including disabled,
admin-created, plus-address, and deleted Users. These checks do not change login identity.
The canonical rule applies after release convergence. Older replicas retain the prior gift policy during rollout.

The existing `comma_released_emails` projection owns canonical Gmail occupancy.
Its primary key contains purpose-separated canonical HMACs alongside the existing exact released-email HMACs.
For canonical rows, `released_at` records the first occupancy reservation time.
OTP, Google, and Apple registration pass verified-email evidence at User creation.
Registration reserves canonical occupancy and creates the User in one transaction.
Only the first reservation can make a new User eligible. Later aliases remain separate Users without gift eligibility.
An indexed email projection accounts for registered Gmail Users from before this change.
Email change reserves its source and destination Gmail addresses through the same unique occupancy authority.
Final deletion records the current Gmail address before it clears the email.
The User retains a Boolean claimant marker to distinguish new registration from historical pending eligibility.
The hash uses the existing auth secret with a separate purpose to prevent guessed-email tests by database readers.
It grants no login authority. A missing key skips Gmail gift eligibility without blocking account creation.
Existing exact released-email and deleted-email hashes continue to prevent exact reuse.
Historical deleted or released dotted addresses cannot supply canonical history from their exact hashes.
Canonical history protection starts with this change. No historical gift, eligibility repair, or hash backfill occurs.
Historical pending dotted registrations without a stored claim remain ineligible. BFT and self-hosted
Workspaces receive no registration gift. [SignupCredits](../../systems/apps/comma_core/lib/comma/billing/signup_credits.ex)
locks the Comma User and issues a fixed per-User Grant through BillingCore's own
Repo. A shared BillingCore transaction lock enforces the configured daily USD cap,
which defaults to 2,000. The transaction samples the UTC day after acquiring the lock
and counts issued original credits by Grant insertion time. Spending or revocation
does not free this budget. A normal skip ends User eligibility without delaying
Workspace readiness. Existing Grants remain authoritative after consumption or Workspace deletion.
Workspace convergence delivers the gift before readiness; post-rollout release
convergence closes the old-worker window with bounded User pages and the same helper.
There is no Redeem Code, Purchase, or additional claim entity.

A restricted email address can give one person many Users: its domain is in the
excluded domain list, or an MX host of its domain is under `mx.cloudflare.net`
(Cloudflare Email Routing, where catch-all addresses are free).
[EmailRestriction](../../systems/apps/comma_core/lib/comma/auth/email_restriction.ex)
decides it from the User's current email; it is a rule on that value, not an entity.
Registration reads the MX records before its transaction and makes a routed address
ineligible for the gift. Monthly free credits skip restricted addresses. A Workspace
whose owner's address is restricted starts no managed sandbox (L4ES):
[SandboxAdmission](../../systems/apps/comma_web/lib/comma_web/coding/sandbox_admission.ex)
refuses it before the fee control with the denial `sandbox_restricted`. The
Workspace's own stations are not affected. A restricted address signs in to no other
service through the Comma OAuth/OIDC identity provider: the authorize page answers
`restricted_email`, and resource owner lookups fail, so its earlier tokens and
refreshes stop working too. It still signs in to Comma. The MX records are read on
each decision; a failed or timed-out lookup restricts nobody.

Free hosted Comma Users receive one Credit Grant of 5,000,000 credits per UTC calendar month in their earliest
non-deleted owned Workspace. The grant expires at the end of the month, so unspent credits do not carry over.
[FreeMonthlyCredits](../../systems/apps/comma_core/lib/comma/billing/free_monthly_credits.ex) issues it at Workspace
convergence and in an hourly bounded pass. A free User is an active registered User with an eligible email address
(the plus-address and excluded-domain rules of registration credits) and no live Subscription on an owned Workspace.
The Grant is `usage_credits.resource_kinds = ["vm", "storage"]` in its policy snapshot. It is a value of Credit Grant,
not a new entity. Admission and charging count a Grant only for a resource kind it lists; a Grant without a list pays
for every kind. Hosted LLM and voice use therefore cannot spend it. The billing summary keeps it out of
`current_credits` and `active_grants`, and reports it as `non_llm_credits`.

Comma's free Router list is a Fee Control policy value, not a package, grant, or new model identity.
[Comma.Billing.RouterModels](../../systems/apps/comma_core/lib/comma/billing/router_models.ex) owns the global provider/SKU list in `comma_billing_policy`.
Admin updates the bounded singleton through the existing audit authority. Its revision prevents concurrent edits from overwriting each other.
The Workspace Router relation determines eligibility. Each main-model Meter Event retains its admitted exemption until settlement.
See [free Router billing](../billing-models.md#free-comma-router-models).

#### Organization spend limits and alerts

The existing pool holds optional UTC daily and monthly spend limits and alert settings.
[FeeControl](../../systems/apps/billing_core/lib/billing_core/fee_control.ex) checks settled ledger charges plus the new estimate.
Concurrent or in-flight calls can settle above a limit. Admission refuses subsequent work when the organization reaches the limit.
Tenant-funded calls and CFT accounts with active unlimited entitlements keep their existing admission behavior.

[Billing Controls](../../systems/apps/billing_core/lib/billing_core/org_billing_controls.ex) owns the pool settings.
Only CFT organization owners and admins can read or update them at `/dashboard/api/v1/orgs/:org/billing/controls`.
If the organization has no pool, GET returns the default controls without creating a pool.
The first valid PATCH creates the pool and records the change in the audit log.
Each IM channel uses a Swarm and connect in that organization.
When the organization has several Swarms or the Swarm has several connects for that provider, select the corresponding target IDs.
The IM transports use the existing Daily Brief eligibility checks for internal public channels and groups.

[OrgBillingAlerts](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/org_billing_alerts.ex) owns delivery receipts in `org_billing_alert_deliveries`.
Ledger entries cannot track once-per-period delivery because several independent charges can cross the same threshold.
A receipt covers an organization, alert kind, UTC period, threshold, and channel.
It starts as pending before the send, then records success or a redacted failure.
Receipts stay available for the organization's recent alert history. A failed or uncertain attempt keeps its deduplication claim.
The charge engine schedules evaluation after commit on CFT-enabled nodes. A later charge can evaluate thresholds that an interrupted task missed.

### Team Workspaces run only in the cloud

A Team Workspace (`kind = "team"`) runs only in the cloud: inside Salix and on its Tasks' L4ES sandboxes. It never connects a member's own computer, and it has no [Voice Call](#voice-call) (owner decisions, Heyang Zhou and zanwei.guo, 2026-12-01). Only a personal Workspace connects computers. This is a rule on existing entities and adds none.
[Comma.Workspaces](../../systems/apps/comma_core/lib/comma/workspaces.ex) checks ownership, session scope, and the grant for the Workspace's `kind` in `authorize_capability/4`. It answers `team_group?/1` for the Salix Group. Salix reads that answer through [SalixAgent.TeamWorkspace](../../systems/apps/salix_agent/lib/salix_agent/team_workspace.ex) `cloud_only?/1`.

- Refused with 403 `forbidden`: [Station](#station) enrollment, also a token issued before (`POST …/stations/enrollments`, `POST /v1/comma/stations/enroll`), and the Router's and Settings' install command (`team_workspace_cloud_only`); a device's own station mesh (`Comma.Stations.device_mesh/3`); a Connector credential (`POST …/connector-token`); a local file ref (`POST …/local-file-refs`); a [still.fail station](#stillfail-station) install; a plugin that runs on a member's computer ([Mac apps](#mac-apps-plugin), [Blender](#blender-plugin): a `device_client` connection); an Agent VMM Host install, claim, recovery, retry, enable or Workload initialization ([Comma.Compute](../../systems/apps/comma_core/lib/comma/compute.ex)); a read, probe, rename or access change of any device but the Group's Cloud VM and its Tasks' sandboxes ([Comma.Devices](../../systems/apps/comma_core/lib/comma/devices.ex)); and every voice route (`…/voice-api-keys`, `…/integrations/voice/*`).
- Answered empty, so clients from before render: Settings › Devices (`GET …/devices`: no computers, `cloud_vm` as before), the Workspace's Task place (`cloud_vm_retired` true, no `cloud_vm_station`), and a phone's nearby device report (each device `ignored`, no [Device Setup Offer](#device-setup-offer)).
- Tasks: `runs_on` a station or the Cloud VM, a Worker binding to either, and such a Group default are refused (`team_workspace_cloud_only`); automatic placement takes a sandbox and offers no computer ([TaskStations](../../systems/apps/salix_web/lib/salix_web/task_stations.ex)). `salix` and `sandbox` places are unchanged.
- Agents: [ToolDisclosure](../../systems/apps/salix_agent/lib/salix_agent/tool_disclosure.ex) withholds `station.*`, the station install command, the local account choice, the LAN tools and the device secrets. `env.*`, which serves the Task's sandbox, stays.
- Still open: reading the station roster and its events, a member credential and the client relay (a sandbox's screen reaches the Task's owner over the mesh), removing a device, a station or an Agent VMM Host, and the Workspace's device secrets list. A computer connected before this rule stays until removed; it takes no new Task.

### Team Workspace feature flag

Team Workspaces are behind a feature flag (zanwei.guo, 2026-12-04). This is a rule on existing entities and adds none.
[Comma.TeamWorkspaces.Availability](../../systems/apps/comma_core/lib/comma/team_workspaces/availability.ex) decides if a User has Team Workspaces:

- `comma.team_workspaces_enabled` in the deployment's `config.json` turns them on for every User. Production is off when the value is absent. Development and tests are on.
- `comma.team_workspaces_org_ids` (Comma for Teams Organization ids) turns on the Team Workspaces and invitations of those Organizations for their members. It does not let a member create a new Organization.
- A Comma admin (`Comma.Admin.admin_user?/1`: the operator's admin email domain, or an `allow` admin access override) always has them.

When the flag is off for a User, [Comma.Workspaces](../../systems/apps/comma_core/lib/comma/workspaces.ex) does not list their Team Workspaces, and `authorize/3` and `authorize_group/3` answer `not_found` for one. Each route and read that authorizes a Team Workspace through them (team settings, members, colleagues, chats and Tasks) is closed. The invitation list leaves out the hidden Organizations, and accepting one answers 404. Creating a Team Workspace and the slug check answer 403 `team_workspaces_unavailable`. `GET /v1/comma/workspaces` says `can_create_team_workspace`; the desktop and web account menu offers creation only when it is true. Phones show only the listed Workspaces.
The flag only hides. It does not suspend, delete, or change a Workspace, binding, or Organization. Comma for Teams, its dashboard, and Salix work that is already accepted continue. When the flag turns on again, the same Team Workspaces show again.
The CFT Members page reads the deployment flag and the Organization list from the same `:comma_core` settings ([DashboardMembers](../../systems/apps/bridge_for_teams_web/lib/bridge_for_teams_web/controllers/dashboard_members.ex)). When either is on, it shows admins the first-binding action before the Organization has a pool or seats. It does not narrow existing bindings or dashboard writes.

## 9. BFT product concepts and representations

| Concept | Meaning and boundary |
| --- | --- |
| Organization / Org Membership | BFT's account and authorization scope. Organization maps to Salix Tenant. A new or changed Organization slug and name follow `BridgeForTeams.OrgSlug` (slug: 3-40 of `a-z0-9` and single inner hyphens, not a reserved `comma.surf` top-level path; name: 2-80 characters, no control or format characters). Existing values stay valid until changed. Comma checks slug availability through `Comma.Ports.CftBridge.check_org_slug_availability/2` (`GET /v1/comma/me/team-workspaces/slug-availability`, rate limited per user); the unique index decides at insert. Its `strict_swarm_governance` value, off by default, is described in [Strict Swarm governance](#strict-swarm-governance). |
| Agent Swarm / Project | BFT's Agent work scope, stored under the historical Project name. It maps to Salix Group and optionally belongs to at most one Organization Department (`department_id`, unassigned by default). Its `kind` value (`standard`, the default and every existing row; `privacy`; `cxo`) is set when the Project is created and never changes; an Organization has at most one active `cxo` and one active `privacy` Project, and archiving frees the slot ([Project](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/project.ex)). The value is projected once onto the Salix Group record as `project_kind` when the Group is created (absent for `standard`, [Groups](../../systems/apps/salix_web/lib/salix/control/groups.ex) refuses it on update). A Feishu or Lark connect of a `cxo` Group admits a person's event only from an Organization owner on its always-on [inbound whitelist](#inbound-whitelist); anyone else's group message is kept in the mirror only (no triage, no Router), the bot added to a chat by them records only its presence, and anything else of theirs is kept nowhere ([LarkSuiteInboundGate](../../systems/apps/salix_im/lib/salix_im/lark_suite_inbound_gate.ex)). A `privacy` Group's connect hands a message for the bot, and the bot added to or leaving a chat, to that chat's own Worker and Task, and nothing else ([Privacy chat binding](#privacy-chat-binding)). The mirror backfill neither records nor walks a connect of either kind. A `cxo` or `privacy` Project exists only for the Organization `owner`: the owner is its admin, and nobody else has a role on it, sees it in a list, count or audit row, or reaches it by id, an explicit grant included; a `privacy` Project takes no grant and a `cxo` one only an owner's ([Memberships](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/memberships.ex) `project_role/2`, `visible_projects_query/2`, `visible_kinds/1`). Nobody reads, writes or sends work to a `privacy` Project's conversations, meetings or Group coverage, the owner included; the owner keeps its settings, app bindings and lifecycle ([Conversations](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/conversations.ex)). Neither kind is in a Department, is a search target or has a daily brief, and a `privacy` Project searches nothing ([Departments](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/departments.ex)). Both bind only Feishu or Lark connects ([ProjectIMConnects](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/project_im_connects.ex)). The dashboard creates one through `POST /dashboard/api/v1/orgs/:org/projects` with `kind` (`standard` when absent; another value is 422 `invalid_kind`): a `cxo` or `privacy` kind is for an active `owner` only (anyone else 403 `forbidden`, checked before the one-per-Organization slot, so the refusal says nothing about an existing one), takes no department (422 `invalid_department`), and a taken slot is 409 `swarm_kind_taken`. Only an owner's Agent Swarms page `viewer` carries `existing_restricted_kinds`, and only an owner's list rows carry a `kind` other than `standard`. Single sign-on provisions `admin` or `member`, never `owner`. The org-scoped slug index still covers them: another Project cannot take a `cxo` or `privacy` Project's slug, and that refusal says only that the slug is taken. |
| Department / Search grant | CFT-only single-level grouping of Agent Swarms within an Organization (`departments`) and directed conversation-search rules (`search_grants`, subject `department` or `project` to target `department`, `project`, or `all_departments` where `all_departments` dynamically matches all active Agent Swarms assigned to any department in the Organization, excluding unassigned). Organization or Project alone cannot represent this because a Department has its own UUID identity, name, and lifecycle within an Organization so cohort-level search rules automatically include new or reassigned Agent Swarms. Organization owners and admins own creation, update, assignment, and deletion; under [strict Swarm governance](#strict-swarm-governance) only owners do. Deleting a Department unassigns its Agent Swarms (`department_id = nil`) and removes its rules. Salix stores no Departments: each write compiles active memberships and rules into flat per-Group `search_group_ids` via `BridgeForTeams.Outbox`. A rule says which conversations a Swarm's agent may search, not who may ask it: [`group.search_conversations` and `group.read_conversation`](../../systems/apps/salix_agent/lib/salix_agent/tools/group_search.ex) run only when every input of the turn that asks something has a sealed origin naming it and every such origin names one of the caller Group's current supervisors (set on the Data policy page, stored as `ifc.supervisors` on the Group record, the key's historical name), checked on every call. Staged `no_wake` context, such as an overheard context-only Telegram message, asks nothing and names no requester. A schedule or Loop acts for its sealed creator (`SalixAgent.Principal.creator/1`, recorded from the creating turn's primary origin, the same creator boundary used by `memory_writers`). A turn with an unattributed asking input, anyone else's request, or an automation whose creator is not a current supervisor is refused. |
| Group meeting preparation settings | Calendar enrollment choices owned by the existing Group, keyed by Group ID. Enabled state and revision authorize subsequent meeting effects. This configuration does not own a second MeetingPlan lifecycle. With calendar scope `members`, each Google Calendar account connected to the Group gets an existing Comma Calendar (identity kind `meeting_enrollment_member`) as its own scan unit; no new entity is added. The settings' bot is where reminders, join notices and minutes go; `calendar_source` (Google or the Feishu/Lark bot's own calendars) and `destination_confirmed_at` (an admin chose the bot) are values of the same configuration, not a second setting. |
| BFT Agent | A product reference to a Salix Agent. The product row owns association and slot facts, not a second runtime configuration. |
| Calendar Task projection | A read-only calendar representation of a scheduled canonical Task, not another editable Task aggregate. |
| Triage / Receipt / Bucket | Message triage, processing evidence, and grouping. BFT's workbench scopes access to Salix-owned triage facts. |
| Group triage source / chat / batch | Group chat triage for Feishu, Lark and Telegram (`lark_suite_triage_*` tables, owner `SalixStore.GroupTriage`). A source is one IM connect of a Group with its switch; a chat is one watched group, held by at most one enabled source of a Tenant per `(provider, chat_id)`; a batch is one debounced run of ambient messages and its one decision. Platform differences live in adapters (`SalixIM.GroupTriage.Adapter`), which declare how a decision escalates: a Task bound to the thread (`task_thread`) or the Router answering the message (`router_reply`). Group triage reads active `project`-scoped `project_fact`/`decision` entries from `triage_context_entries` (excluding `person` and `follow_up` entries, resolved through `SalixIM.Ports.GroupTriageScope` -> `BridgeForTeams.Triage.resolve_scope/3`) and shares the unaddressed-message restraint policy (`SalixAgent.SlackParticipationPrompt`). Group-chat `context_candidates` are grounded against evaluated `messages_json`, checked with `SalixIM.Triage.IdentityContract` (including across `"subject: value"` concatenation), persisted only after batch lease confirmation, and follow the same automatic activation rule as Slack under the project's canonical `subject_key` (`explicit` non-conflicting facts activate automatically, matching active entries reinforce evidence without evicting original provenance, and `inferred` or conflicting values land as `proposed`). Slack triage keeps its own ClickHouse patrol, run-fence, and freshness model above, and drops credential-triggering retained facts at `BridgeForTeams.TriageContext` read time so a single entry cannot block a run. |
| Triage follow-up | A retained context entry owned by `TriageProductRuntime`, with one Schedule for its next check. Explicit duplicate maintenance reuses `superseded_by`. It preserves evidence and leaves one selected entry active. It does not resolve the source goal. |
| Project Knowledge / Assertion / Alias | Source-backed shared knowledge and identity aliases. These do not replace product users, projects, or memberships. |
| Sourced Context / Context Bundle | Source-backed material and its shared lifecycle identity. Source adapters do not independently decide retention authority. |
| Daily brief member | A BFT User in one Organization who receives the personal brief, linked once per IM provider: a Slack member (workspace and user ID) or a Feishu or Lark person (the app's `app_id` and app-scoped `open_id`). Only the members of the settings' `provider` get briefs; an Organization that changes provider keeps each provider's links apart. Member aliases (`daily_brief_aliases`) also store optional `role` (seeded from Slack `profile.title` on first link), `duty`, and `exclusion` terms managed via `daily_brief.set_profile` so personal brief composition and Jev recall scope ownership without adding a new entity. The retained `station_task_notified` column is no longer written because CFT does not send real-time connected `still.fail` DMs. It is not a second User or IM identity authority: the BFT User owns login, and the Slack workspace or Feishu/Lark app owns the user ID. |
| Daily brief run | One written brief: the team's (`team_brief`) or a member's (`personal_brief`), with its window, token use, coverage, and the text the model wrote, kept until retention so the next brief can tell what changed. It is a record of what was sent, not a Message: message text stays in the provider's Salix message mirror (Slack, Feishu or Lark); a Feishu or Lark run keeps where it was posted in `provider_chat_id` and `provider_message_id`. A pass reads source data as `SourceItem`s from the settings' provider's source adapter (`DailyBrief.Sources.Slack`, `Sources.Feishu`, `Sources.Lark`). |
| Owner notification | One system email to an Agent Swarm's owners (project admins plus org owners and admins) about a problem only they can fix: an agent stopped because its model kept failing, or an OAuth connection must be reconnected. Salix reports the problem through `SalixAgent.Ports.OwnerAlerts`; the row keeps the kind, subject and sanitized facts and is sent from a fixed template by the teams Postmark sender, at most once a UTC day per kind and subject (`dedupe_key`). Agents have no email tool: they never choose recipients or write the text. It is a delivery record, not a Message or an alert store; unsent rows expire after a day. |
| Dreaming Skill proposal | A Skill that the CXO proposes for some `standard` Agent Swarms of one Organization, an owner's decision on it, and its delivery result per Swarm (`dreaming_skill_proposals`). See [Dreaming Skill proposal](#dreaming-skill-proposal). |
| Agent Swarm creation request | An org member's request for a new `standard` Swarm while strict Swarm governance is on, and an owner's approval (which creates the Swarm with the requested lead) or rejection (`project_creation_requests`). See [Agent Swarm creation request](#agent-swarm-creation-request). |
| Cross-Swarm ask | One question a `standard` Swarm's Router asks another `standard` Swarm of the same Organization for a person in its chat, answered in the target's own Task and sent back after a lead's approval or at once (`cross_swarm_asks`). See [Cross-Swarm ask](#cross-swarm-ask). |
| Dreaming schedule / run | An Organization's offline Dreaming schedule (`dreaming_schedules`: on or off, period, the owner it runs as, the window cursor) and one row per distillation window (`dreaming_runs`) with its Task, status and read budget. See [Dreaming schedule and run](#dreaming-schedule-and-run). |

Owners and entry points:
[Organization](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/organization.ex),
[Project](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/project.ex),
[Departments and search grants](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/departments.ex),
[Group meeting settings](../../systems/apps/salix_store/lib/salix_store/meeting_calendar_settings.ex),
[Meeting configuration authority](../../systems/apps/salix_meet/lib/salix_meet/calendar_configuration.ex),
[BFT Agent](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/agent.ex),
[Canonical item commands](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/conversations.ex),
[Calendar projection adapter](../../systems/apps/salix_calendar/lib/salix_calendar/source_adapter/salix_task_schedule.ex),
[Triage](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/triage.ex),
[Follow-up owner](../../systems/apps/salix_store/lib/salix_store/triage_product_runtime.ex),
[Group triage](../../systems/apps/salix_im/lib/salix_im/group_triage.ex),
[ProjectKnowledge](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/project_knowledge.ex),
[SourcedContextObject](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/schema/sourced_context_object.ex),
[ContextLifecycle](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/context_lifecycle.ex),
[DailyBrief](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/daily_brief.ex),
[OwnerNotifications](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/owner_notifications.ex).

User Assistant Chat and WorkspaceItem are retired with the My Space board. BFT has no per-user Chat
binding or local board item. The `user_assistant_chats` and `workspace_items` tables keep only stored
rows, which the conversation and session identity migrations still rewrite.
BFT Agent's salix field is virtual. It is not a persisted copy of Salix Agent configuration.
ContextLifecycle supports explicit deletion and erasure. A worker drains due requests on every Pod.
A member may request deletion of a `personal` bundle whose subjects include that member; other requests need an administrator.
It does not yet schedule retention periods or implement legal holds.

## Desktop concepts and naming traps

Browser Tab, Browser Session, Site Permission, and Meeting Recording are client concepts.
Browser Session is neither Auth Session nor Agent Runtime Session.
See [Browser sidebar](../../clients/apps/electron/src/main/modules/browser-sidebar/index.ts),
[Site permissions](../../clients/apps/electron/src/main/modules/browser-sidebar/site-permissions.ts),
and [Meeting recorder](../../clients/packages/core/src/meeting/recorder.ts) (the client core decides; Main's
[meeting parts](../../clients/apps/electron/src/main/modules/meeting-recorder/index.ts) capture and keep files).

Historical Comma.Data.Session describes migration and archive data.
Serving login authority is [Comma.Accounts.AuthSession](../../systems/apps/comma_core/lib/comma/accounts/auth_session.ex).
Do not infer current authentication ownership from the old schema name.

Actors, stores, RPC, CAS, outboxes, projections, and generation fences are implementation mechanisms.
They do not each require a new product entity.
Distinct Session, Task, Message, Draft, Skill, and Plugin semantics remain necessary even when their representations overlap.

### Subscription runtime credential projection

The [subscription runtime owner](../../systems/apps/salix_web/lib/salix_web/subscription_runtime_auth.ex)
binds an existing tenant organization account to a Connector runtime or a Compute Workload.
Device bindings use tenant, Group, device, and device-runtime identity. Compute bindings use tenant and Workload, with project scope.
Both are the same account-selection relationship, not a new account or Session.
The existing Agent runtime binding alone cannot select the credential shared by all sessions on one native process.
The server stores this account selection durably in `runtime_subscription_bindings`.
It survives socket and process replacement. Workload bindings also survive RuntimeInstance replacement.
The [Compute owner](../../systems/apps/salix_web/lib/salix_web/compute_subscription_auth.ex) resolves the current instance for each delivery.
Explicit unbinding removes the relationship after confirmed native revocation.
Device Codex account changes replace the selected account atomically and issue a new delivery revision.
The same app-server accepts external tokens without deleting native login storage. No task wait or process restart is required for binding.
Disabled or deleted accounts make the relationship unavailable rather than selecting another account.
AccountPool owns encrypted credentials and their account type.
Subscription OAuth accounts own refresh and quota state.
Codex and Claude OAuth accounts support both Device and Workload bindings. Claude receives only the access token in its child environment.
Provider API key accounts own a name, an HTTPS endpoint, a protocol, and an authentication scheme.
An account created for a Model Catalog source also records that source, its endpoints by protocol, and a key hint.
A Custom account may have no key. It then has no key hint, and requests to it carry no authentication header.
The product calls these accounts Profiles.
They reuse the existing account identity, encrypted credential field, version, and binding lifecycle.
The connector holds a runtime copy of the selected credential in native process memory.
It can create a secret-free launch projection for a managed native process.
Delivery status and revisions are coordination state of this relationship, not separate credential identities or security authorities.
See [the binding contract](../compute-devices.md#managed-runtime-credential-binding).

### SSH login and terminal projection

SSH keys reuse Login Identity under `Comma.Accounts`. The canonical key and its
account binding remain in `comma_user_identities`. Revocation reuses `disabled_at`.
One account can have multiple SSH identities. A key has one account owner and
cannot transfer or silently enroll after revocation. SSH connections create
ordinary Auth Sessions with a reference to that identity. Google identity
cardinality remains unchanged. See [SSH account access](../identity-security.md#ssh-account-access).

The terminal model, authentication handoff, and chat subscriber are ephemeral
connection projections. They own no account or execution lifecycle. The terminal
uses the existing shared Router Conversation through Comma's authorization layer.
It never creates a second Router Session or persists participant aggregates.

The persisted SSH host key is endpoint configuration, not a User, Login Identity,
or compute Device. Its owner is the Comma SSH listener. A shared database record
preserves the endpoint identity across process and replica replacement. Its
lifecycle is first-use creation, continued reuse, and explicit operator rotation.
The private material is separate from OAuth signing keys because SSH clients
pin a different protocol identity with an independent trust lifecycle.

Implementation: [Login Identity](../../systems/apps/comma_core/lib/comma/accounts/ssh_identities.ex),
[endpoint key](../../systems/apps/comma_core/lib/comma/ssh_host_key.ex),
[terminal chat](../../systems/apps/comma_ssh/lib/comma_ssh/chat.ex).

### Outbound SSH Session

Agents connect to remote hosts with the `ssh.*` tools. This direction is
separate from inbound SSH login above: the Group is the SSH client.

Two values belong to the existing Group. They add no entity.

- The Group SSH client key is one Ed25519 key, stored unencrypted as PKCS#8 PEM
  at `ctl/ssh/groups/<group_id>/identity.pem`. The first use creates it with a
  create-once write, so concurrent callers get the same key. It has no rotation.
- The trusted host keys are one JSON record at
  `ctl/ssh/groups/<group_id>/known_hosts.json`. Compare-and-swap writes change it.
  Each entry is keyed by the host name that the Agent typed and the port, not by
  the resolved address. A Tailcat server's entry is keyed by
  `tailcat:<server node key>`, which the Tailcat tunnel authenticates, not by
  its address. The first connection records the host key before user
  authentication continues. A changed key fails closed and shows both
  fingerprints. `ssh.known_hosts.remove` deletes one entry. The record holds at
  most 512 hosts.

Group deletion removes both objects before it removes the Group record.

An Outbound SSH Session is a new runtime entity. A Compute process belongs to a
Workload in the Group VM, and a remote-shell target is a consenting user device
reached through the gateway. Neither one represents a platform-originated SSH
connection with its own interactive terminal.

- Identity: `ssh_session_id`, scoped to one Agent session
  (`{agent_id, session_id}`). A retry of the same `ssh.open` tool call returns
  the same session. Another Agent session cannot find it.
- Owner: one `SalixAgent.SSH.Session` process, supervised by the session actor
  of its Agent session through a supervisor that the actor starts on the first
  `ssh.open`. It holds the OTP SSH connection, one PTY shell channel, 1 MiB of
  output, and a VT100 screen. Exec and SFTP channels use the same connection
  for one tool call. Tool jobs run beside their session actor, so lookups are
  local and need no placement.
- Lifecycle: connecting, open, then closed or failed. It closes on `ssh.close`,
  shell exit, disconnect, 30 minutes without a tool call, and 8 hours of age.
  It ends with its session actor, for example on Agent stop, archive, fencing
  or node drain. It is not durable. It never reconnects or replays input. A
  closed session keeps its final output for five minutes.
- Relationships: a session actor with SSH sessions is not idle, so it is not
  stopped or evicted for idleness. An Agent session has at most 4 open SSH
  sessions.
- Destination policy: the host must resolve to public addresses only. The
  connection uses the checked address. Through a gateway device, Salix does
  not check or resolve the host.
- Tailcat transport: `ssh.open` with `tailcat` (an address or a DNS name with a
  `tailcat=` TXT record) connects through the node's Tailcat gateway, one Go
  process per Pod started on first use. Each SSH connection gets its own Unix
  socket stream and its own Tailcat client with a new ephemeral node key. The
  Group has no Tailcat key: its Agents run on many nodes at once, and two peers
  with one node key would replace each other at the server. So a Tailcat server
  cannot admit the Group by key (`--allow`); the Group SSH key authenticates.
  The gateway uses DERP relays only from the trusted DERP map and dials only a
  port on the Tailcat server itself. It owns no durable state, and its exit ends
  its SSH connections like a disconnect.
- Gateway device transport: `ssh.open` with `via_device_id` and `host` asks that
  LAN gateway's connector to dial `host` (`lan_tcp_dial`). One relay process
  per connection carries the bytes as `stream` frames over the connector
  socket, with a per-direction window of acknowledged bytes. The tunnel is
  not durable: it ends with the SSH connection, the connector socket, or the
  connector's command scope. The known_hosts entry is keyed by
  `device:<device_id>:<host>`, because one name can mean different hosts on
  different networks.

Implementation: [tools](../../systems/apps/salix_agent/lib/salix_agent/tools/ssh.ex),
[sessions](../../systems/apps/salix_agent/lib/salix_agent/ssh/sessions.ex),
[session process](../../systems/apps/salix_agent/lib/salix_agent/ssh/session.ex),
[terminal emulator](../../systems/native/verified_kernel/runtime/VerifiedKernel/Terminal.lean),
[client key](../../systems/apps/salix_agent/lib/salix_agent/ssh/identity.ex),
[trusted host keys](../../systems/apps/salix_agent/lib/salix_agent/ssh/known_hosts.ex),
[destination policy](../../systems/apps/salix_agent/lib/salix_agent/egress/destination.ex),
[Tailcat gateway owner](../../systems/apps/salix_agent/lib/salix_agent/ssh/tailcat_gateway.ex),
[Tailcat gateway](../../systems/tailcat-gateway/gateway.go),
[device relay](../../systems/apps/salix_agent/lib/salix_agent/ssh/device_relay.ex),
[connector tunnel](../../systems/station/src/connector/lan-tunnel.ts).


### Device Secret

A Device Secret is a key that a LAN codec tool needs to talk to one device on
the user's network, for example the 32-hex miIO token of a Xiaomi lamp. The
user gives it once in a conversation. The Agent saves it and later names it
(`token_ref`). Salix reads the value only at dispatch and uses it as the codec
key, so the value never returns to a model, a tool result or a client.

Existing credential owners cannot represent it:

- An OAuth Binding, an MCP credential and an X plugin credential authorize a
  provider account and are resolved for HTTP requests to that provider. A
  device token has no provider, account or refresh, and it is never sent: it
  only keys the encryption of UDP packets.
- A Connector credential authenticates a Device to Salix. The secret is for
  the opposite direction, from Salix to a device behind a gateway, and one
  gateway reaches many such devices.
- An API Key / Provider Credential is inbound authority or platform provider
  access, not user-supplied device material.
- The Group SSH key and trusted host keys are generated or observed by Salix
  and are readable by the Agent. A Device Secret is supplied by the user and
  is write-only.

Facts:

- Identity: `(group_id, name)`. Saving an existing name replaces its value and
  metadata and keeps `created_at`.
- Scope and owner: the existing Group. In Comma this is the Workspace's
  default Group, so every Agent of the Workspace can use the secret.
  [DeviceSecrets](../../systems/apps/salix_agent/lib/salix_agent/device_secrets.ex)
  owns one JSON record per Group at `ctl/device_secrets/groups/<group_id>.json`,
  changed only by compare-and-swap. The record holds at most 128 secrets.
- Value: `kind` (`api_token`, `miio_token` or `onvif_password`) fixes the accepted
  format. The value is sealed with AES-256-GCM under a key derived from the
  deployment credential root for purpose `device-secret-v1`. The AAD binds the ciphertext to the
  Group, name and kind. The root protects a copied object store; application
  compromise is outside this boundary.
- Metadata in clear: name, kind, optional host and model, `created_at`,
  `updated_at` and `last_used_at`. A successful use writes `last_used_at` at
  most once per hour, and a failed write does not fail the use.
- Lifecycle: the Agent creates, replaces and deletes secrets with
  `device.secret_save`, `device.secret_list` and `device.secret_delete`.
  Workspace owners list and delete them with `GET` and
  `DELETE /v1/comma/workspaces/:workspace_id/device-secrets[/:name]`. No API
  returns a value. Group deletion removes the record before it removes the
  Group record. There is no Workspace export.
- Relationships: `device.lan_script` takes `secrets`, which maps an args key
  to a secret's name: Salix puts the value into the script's args at
  dispatch, defaults `args.host` to the saved host, and removes the value from
  what the script returns. A missing name fails with `saved_token_not_found`.
  The gateway that runs the script receives the value.
  `device.lan_request` takes `auth.secret_ref`, the name of an
  `onvif_password`, and inserts a WS-Security UsernameToken with its
  PasswordDigest into the SOAP body at dispatch. With `auth.type:
  "http_digest"` it answers a `401` Digest challenge with the same password,
  and for an `rtsp://` url it answers the camera's RTSP challenge with it
  ([RtspSnapshot](../../systems/apps/salix_agent/lib/salix_agent/rtsp_snapshot.ex)).

Implementation: [store](../../systems/apps/salix_agent/lib/salix_agent/device_secrets.ex),
[tools](../../systems/apps/salix_agent/lib/salix_agent/tools/device_secrets.ex),
[miIO tool](../../systems/apps/salix_agent/lib/salix_agent/tools/miio.ex),
[ONVIF auth](../../systems/apps/salix_agent/lib/salix_agent/onvif_ws_security.ex),
[Comma routes](../../systems/apps/comma_web/lib/comma_web/router.ex).

### Device Setup Offer

When the Comma Android app opens, it scans BLE briefly for unprovisioned Comma
devices (the T-Circle-S3 advertises its model, state and a 4-hex short id) and
reports them with `POST /v1/comma/workspaces/:workspace_id/nearby-devices`.
A new device gets an offer: a Router Message in Home with fixed template text
and a `device_setup_offer` content block, which the reporting phone renders
as a Connect button into Add device.

Existing concepts cannot represent it. A Device exists only once its
Connector connects, and the offer is about a device before that. A Capability
Request answers one Agent tool call, and no Agent asked here. A Home matter
(`MailInteraction` value) is an owner's source item that the Router judges,
and this offer needs no model and no Router decision. Task status cards follow
a Task.

- Identity: `offer_id` (`dso_…`). Offers in `open`, `started` or `dismissed`
  suppress new offers for the same Workspace and short id for 30 minutes,
  under a transaction lock. `done` and `expired` offers do not suppress new offers.
- Scope and owner: [DeviceSetupOffers](../../systems/apps/comma_web/lib/comma_web/device_setup_offers.ex)
  owns `comma_device_setup_offers` rows in one Workspace and its Group.
  Reporting and resolving need the same admission as minting a connector
  token: a full session of the Workspace owner.
- Lifecycle: `open`, then `started` (setup began on the phone; another 30
  minutes), `dismissed`, `done` (the device connected) or `expired` (30
  minutes without completion). Terminal statuses do not change. A matching
  device connection completes all `open` or `started` offers for the same
  Workspace and short id.
- Relationships: the Home Message is appended once (`client_request_id`
  `device-setup-offer:<offer_id>`). Each status change takes the next
  `revision` and queues a hidden `device_setup_offer.updated` app event with
  the whole card. A job that reads a newer revision skips its stale snapshot.
  Repeated `started` actions also take a new revision when they extend setup.
  Clients select the highest revision across the initial Message and update
  events, not the latest Message sequence. A delayed event must not replace
  a higher revision. The Router receives the offer as context that does not wake it,
  and answers a text reply that setup happens on the phone.
  Reaching `done` appends one more template Router Message in Home
  (`device-setup-offer-connected:<offer_id>`) that says the device is
  connected and points to its Access in Settings › Devices; it is pushed
  like any Router Message.
- Device match: device records hold no MAC address. A Workspace device matches
  when its id is the one the app gave with `started`, or its name, alias or
  hostname ends with `-<short id>`. An online match gets no offer. Salix calls
  the product's device-connect observer after a Connector connects; a match
  closes the offer as `done`.
- The "automatic messages" switch does not apply: it governs background
  attention on the owner's sources, and this offer answers the member's own
  app opening without a model call. The Router Message notifies like other
  Router replies.

Implementation: [offers](../../systems/apps/comma_web/lib/comma_web/device_setup_offers.ex),
[Home product events](../../systems/apps/salix_im/lib/salix_im/conversation_server.ex),
[connect observer](../../systems/apps/salix_env/lib/salix_env/registry.ex).

### Linear agent installation

[Comma.LinearInstallations](../../systems/apps/comma_core/lib/comma/linear_installations.ex) owns a Linear Installation: one Linear organization that installed Comma as an agent, held by the Workspace that installed it.
It is a product authorization relationship like the iMessage and Telegram bindings, not a Conversation, IM Connect, or Agent.
Reuse is insufficient because no existing concept holds an `actor=app` OAuth installation with its organization identity and app user id.
The holding Workspace's owner creates it and removes it for everyone. When the holder is a Team Workspace (one member's own), removing it also needs a live org owner or admin, because every colleague who links that Linear organization uses it ([CommaWeb.LinearIntegration](../../systems/apps/comma_web/lib/comma_web/linear_integration.ex) through [CommaWeb.TenantConfigWrites](../../systems/apps/comma_web/lib/comma_web/tenant_config_writes.ex), operation `uninstall_linear`): a member gets 403 and the installation stays. A Linear `OAuthApp revoked` webhook retires it; retired installations accept no sessions and post no activities, and the next connect installs again.
The access token is a Salix OAuth connection referenced by `connection_id`; the installation adds no credential identity.
The deployment's Linear OAuth application is configured under `:comma_web, :linear_agent`; installation uses `actor=app` with scopes `read write app:assignable app:mentionable`.

A Linear Member links one Linear user of that organization to one Workspace (`comma_linear_members`, same owner module).
It is a product identity link, not a Workspace member or an Agent: it records which Linear user the Workspace's owner is and the completion policy. It names no Worker: a Task for a delegated issue runs where and on what the Workspace's defaults say. The stored `worker_agent_id` is ignored and answered as null for desktop apps already shipped.
Reuse is insufficient because Workspaces have one owner and no concept names a user of an external organization.
Its identity is the pair (installation, Linear user id); a Workspace holds at most one link, and the latest authorization wins on both sides.
A person creates it from their Workspace: they authorize as themselves (`actor=user`, scope `read`), which tells Comma their Linear user and organization; the person's token is revoked as soon as it is read. When the organization has no active installation, the callback continues in the same window to the `actor=app` installation, which the person's Workspace then holds; an installation that landed meanwhile is joined instead, and its holder stays. The install step refuses an organization other than the linked one; it revokes that token only when no Workspace holds that organization.
An `OAuthApp revoked` webhook retires the installation only after its own token fails a check, since a person revoking their own authorization reports the same event.
The owner removes the link; removing the installation removes every link. A link that disappears leaves its Tasks in their Workspace.
A Workspace that holds one organization's installation while linked to another sees and manages only the linked one; the held installation stays until that organization removes Comma.

`POST /v1/comma/integrations/linear/webhook` verifies `Linear-Signature` (HMAC-SHA256 over the raw body with the application's webhook secret) and a five-minute `webhookTimestamp` window, then answers inside Linear's five-second budget. Task creation runs after the answer.

A Linear AgentSession maps to one `user_chat` Conversation with the Router in the Workspace of the member whose Linear user created it (`agentSession.creatorId`). [CommaWeb.LinearAgentSession](../../systems/apps/comma_web/lib/comma_web/linear_agent_session.ex) creates it with the Workspace owner and the Router as Participants, owned by the owner, and appends the issue as a `provider_user` Message the Router answers; the Router's Messages there become `response` activities, so a question, a triage or a summary needs no Worker; the Router's own model calls are billed like any chat message.
The Workspace owner opens that chat in Comma by the session's link and writes in it like the Workspace chat: [Comma.Conversations](../../systems/apps/comma_core/lib/comma/conversations.ex) reads and accepts Messages for a `user_chat` whose `owner_user_id` is the Workspace owner and whose `source_refs` carry `linear`, beside Tasks and the Workspace chat. Linear sees whole exchanges: a Router Message answers the latest human Message before it, and only an answer to a Linear prompt becomes a `response`; an exchange the owner started in Comma stays in Comma.
The `comma_linear_agent_sessions` row is the creation receipt and an inbound route index from the session to that chat and its Workspace, like the Telegram topic projection. A redelivered `created` webhook finds the same chat. It adds no Conversation, Session, or lifecycle authority.
A creator without a link gets one `error` activity that says how to connect; nothing starts.
Follow-up prompts append `provider_user` Messages to the chat whose `source_message_id` is the Linear activity id.

When the Router creates a Task while answering that chat, the Task carries the chat as `parent_conversation_id` and inherits its owner. At creation, `TaskConversationInput` asks the product (`origin_provider_participants_adapter`) for the Participants such a Task keeps: the session's `linear` Participant. The session row records the Task (`task_conversation_id`): one at a time, a Task created while the bound one still runs gets no Participant, and one created after it reached review or ended takes the binding over; the Task that lost the binding posts nothing more. Once the Task is seen to exist, the issue moves to its team's first `started` state unless it is already started, completed or canceled, and the session gets the Task link, labelled with the Task's title so the links of successive Tasks read apart; a Task that never comes to exist loses the binding again.
The `stop` signal appends the request to the chat, then ends the bound Task as the owner of its Workspace through the existing manual status transition (`cancelled`, a soft stop) and answers once; without a Task it answers that nothing is running. The cancelled status then posts no error. A redelivered stop answers nothing; a stop after the Task ended says so and changes nothing.
An `Issue` webhook ends the same way the Task still working (`active` or `escalated`) for that issue when the issue moves to a `completed` or `canceled` state, is deleted, or is taken away from Comma's app user (its `delegateId`, or `assigneeId`, leaves the app user): the reason lands in the Task as a Linear Message, the Task ends as cancelled by the owner, and the session hears that Comma stopped, except for a deleted issue, whose session is gone. A Task in review keeps its answer; any other issue change is ignored, including edits to an issue that was already closed. The sessions of an issue are found by (installation, issue id).

Outbound mirroring uses one `linear` provider Participant with role `linear_agent_session` on the chat and on the Task. Its payload carries the installation id, the session id and the surface (`chat` or `task`).
In the Task, Worker Messages become `thought` activities. A `ready_for_review` or `completed` status becomes one `response` whose body is the latest Worker text; a repeated status with the same body posts nothing. `failed` and `cancelled` become `error`.
A Message naming a GitHub pull request adds that link to the session beside the Comma links.
Issue state moves are best effort and never gate the Task: a review or completion applies the member's policy (`unchanged`, the team's In Review state, or its first `completed` state) unless the issue is already completed or canceled.
Conversations own their lifecycle. Linear session state follows the posted activities and never changes them.

### Telegram Task topic projection

[TelegramTaskTopics](../../systems/apps/salix_im/lib/salix_im/telegram_task_topics.ex) maps a Comma-managed private chat topic to an existing Task Conversation.
The connection and Task own the creation reservation. A topic address provides an indexed inbound route.
The existing Telegram Participant owns outbound delivery. These records add no Task, Session, or lifecycle authority.
An address never moves between Tasks. Disconnect retires transport access, without deleting the Task or its messages.
Topic creation uncertainty requires operator recovery. Topic closure does not cancel work.
The inbound index uses the existing bot, chat, and topic address. It rejects a retired connection after reconnect or Workspace switch.

### Comma proactive attention relationships

Proactive attention adds no lifecycle entity. Automatic messages are on by default, and the owner can turn them off in Routine settings.
Home Conversation metadata owns that switch beside the budget. ConversationActor checks it in the same write that reserves an automatic message.
While it is off, the collection chain stops, trigger events read nothing, and the consumer judges nothing.
Turning it on again resets the owner's Member Source Items. The next collection records a new baseline, so nothing that arrived while it was off interrupts.
One collection job per owner runs in the existing Oban queue every 15 minutes, at most 96 bounded member collections a day.
Home entry starts the chain. A waiting or running collection absorbs later entries, and each collection schedules its successor. The chain stops when the owner no longer holds the Workspace.
Collection reuses the Routine member collector and candidates and records them as Member Source Items. When items wait, it queues the proactive consumer.
The existing Lifeline also recovers orphaned collection, consumer and notebook jobs after eight minutes. Each pass selects at most 1,000 Routine and proactive jobs combined.
Financial refusals keep items pending. A denied billing account cancels the current judgment job without immediate retries. A later collection queues another judgment.
Routine failures retain their billing cause and previous briefing. Insufficient credits expose `lastError: insufficient_credits` through the Routine API.
A Gmail or Outlook trigger event reads that one source sooner. See [Member Source Items](#member-source-items).
A source recorded for the first time is a baseline and interrupts nobody. Only items that arrive or change later wait for consumers.
With waiting items, the consumer screens each matter in its own model call, at most eight calls at once and 24 matters for each check, each with 2.4 KB of Home history and without a Router turn. A batch call reasons over every item and outlasts the timeout, so matters are not batched. Closed budgets limit handoffs and notifications, not this screening.
The screening is the only place that decides whether a matter interrupts the owner. The Router delivers that decision and does not judge importance again. One bar decides, the same in the screening prompt and in the proactive skill: a matter interrupts only when the owner must act before the next daily briefing, or when a cost that cannot be undone lands within seven days and the owner may need the days. It does not interrupt when the latest evidence shows the matter resolved, taken up by another person or an agent, or already answered by the owner. A person who mentions the owner directly and asks them to look, answer or decide is waiting on the owner now, even when the message is short and names no deadline. Remarks in a thread that do not address the owner do not count. An agent or bot that asks the owner counts only when its request lapses (a sign-in, a code, an approval window) or when it blocks another person, a customer or a deployment now. An agent that waits for the owner's review, opinion or go-ahead on its own work is briefing. A request that lapses unless the owner acts, such as an invitation, an approval, a code or an offer, meets the bar when it lapses within three days. An automated report about work, such as a failed CI run, a monitoring alert or a digest, is briefing unless the evidence shows a person blocked now, users of the owner's product affected now, or the owner asked to be told. When people in the report's thread wait on the owner, or on a person the owner plausibly is, it is judged as their request. A production system, job or monitor that is the owner's duty and has stopped working counts as users affected now, even when its alert names only a bot. A blocked development workflow, such as a stuck CI run or a pull request that cannot merge, is briefing. A notice about the owner's own account, device or money is not a routine report: an unrecognized sign-in or sign-in attempt, a new credential, an unexpected password or security-setting change, or an unexpected request or notice adding the owner as another account's recovery contact or recovery email is judged by its account-takeover risk rather than a multi-day link or request expiration window (whereas a routine sign-in confirmation or receipt explicitly stating no action is needed with no unrecognized device or compromise warning stays briefing); a failed or declined payment or card charge needing an updated payment method interrupts only when service is already disrupted or an explicit cutoff or suspension date lands before the next briefing or within three days, and stays briefing when a longer grace period or no cutoff date is stated (routine succeeded receipts and credit-covered invoices stay briefing). Every other matter of the owner goes to the daily briefing and the notebook.
Before the screening, the consumer groups the items into matters without a provider read or model call: items that name the same GitHub pull request, issue or Actions run, Linear issue, Notion page, Drive file, Slack thread (including its root message permalink) or email address are one matter. Resource keys join regardless of count; an email address that more than six items share joins nothing, and an email address never joins items with distinct resource keys. The screening reads each matter through its newest item, with up to four others as `related`, and settles, retries or hands over every item of the matter together. Matters are run-local values, not entities.
Before the screening, the consumer reads the current state of the candidate matters' links with the owner's managed GitHub or Slack grant and bounded Exa web contents (public HTTPS content URLs normalized and filtered through one shared policy boundary `ProactiveEvidence.sanitize_public_fetch_url/1` — trailing-dot hosts normalized, fragments stripped, no userinfo, no query string, no malformed/double percent-encoding, and no auth/capability/billing/redirect path segments — permitted only on Slack, Web Radar, or watched-term `mentions_your_work` items, never on ordinary private mail or junk mail, excluding provider, asset and tracking links), outside the item locks: an Actions run's status and attempt, a pull request's or issue's state (including `draft`), the starter, non-bot human participants, whether the owner spoke or was mentioned (`owner_in_thread`, `nil` if truncated), thread-wide broadcast (`has_broadcast`, including `subteam^` groups) preserved before shortening, opening message (when longer than the tail), and last messages of a Slack thread, for a message posted straight in a channel the channel's messages in the hour after it, and unfurled public web pages (`web_page`). External URL unfurling and research `web_read`/`web_search` call the configured third-party Exa API; private email items (outside matched `mentions_your_work` Gmail promotions rescues) never trigger automatic link unfurling or `web_read` fetches. It reads at most three links (at most two web pages) for each matter and at most eight matters for each check, newest first. A mail whose pooled excerpt was cut off, or whose attachments were not read, is read in full once through the owner's consented mail account before the screening, at most eight mails for each check. The screening reads them as `linked`, and the handoff carries the same `linked`. A link that cannot be read is left out. A handed-over matter whose links were not read before the screening is read at the handoff; the handoff carries that read as `linked_after_screening`, evidence the screening did not have, for which the Router may withhold the matter.
For non-junk matters, the screening builds one bounded snapshot per check (at most 8 `/memory/semantic/*.md` and 14 `/memory/episodes/YYYY-MM-DD.md` files within 14 days, excluding `/memory/scoped/`, skipping workspace blobs larger than 64 KB via manifest size before reading and capping total retained text at 64 KB; up to 200 current pool items bounded in SQL via `MemberSourceItems.current_recent/2`; and up to 50 owner-filtered station tasks via `CommaWeb.ProactiveOwner` on personal workspaces only) to attach zero-cost local cross-source matches (`relatedContext`, at most 2,000 bytes, matching `/memory/semantic/*.md` and current pool/task items with `outcome` and timestamp `at`, never auto-injecting `/memory/episodes/*`) via structural anchors (`ProactiveKernel.strong_keys/1`, ticket codes, meeting attendee emails, and code/version/CamelCase/portrait-term headline matches without generic email-footer scanning), and may invoke at most one bounded read-only research round (`decision: "investigate"`, 1 to 3 queries over `memory` including fresh `<=14d` episodes, `pool`, `web_search` and `web_read` — with `web_read` enforcing the same `ProactiveEvidence.sanitize_public_fetch_url/1` and source-privacy rules as unfurling — capped at 12 seconds and 4,500 bytes, implemented in [ProactiveResearch](../../systems/apps/comma_web/lib/comma_web/proactive_research.ex)) before making its terminal decision; `ProactiveCheck` attaches `local_context` to `research` only on `signal` handoffs while `interrupt`/`ask` handoffs carry only explicit `investigate` findings alongside `account_id`.
The consumer also scans already-collected Calendar (`googlecalendar`, `outlook`) pool items on each check (and `MemberSourceIngest` queues `ProactiveCheck` whenever pending items OR due meetings exist) with zero extra provider API calls for non-solo meetings starting within 5 to 35 minutes ([ProactiveMeetingPrep](../../systems/apps/comma_web/lib/comma_web/proactive_meeting_prep.ex), `SalixStore.ProactiveKernel.upcoming_meetings/3`). Calendar sources strip pre-rename `cue:meeting-preparation` blocks at ingestion via `SalixMeet.CalendarPreparation.strip_legacy_block/1` and store `attendeeCount` and bounded `attendeesSummary` inside `facts` (surviving long-description `context` truncation while excluded from `MemberSourceItems` fingerprint calculation to avoid deploy-time mass re-screening; `unchanged` recordings refresh changed `facts` in place without resetting `attention`, `baseline`, or `changed_at`, so pre-existing rows backfill and `0→>0` attendee additions trigger prep automatically, whereas attendee-only edits after prep already settled for the same `start_ms` update `facts` without re-triggering prep); already-started confirmed calendar events settle quietly before screening, confirmed calendar items inside an active prep window yield cleanly to their `upcoming_meeting_prep` candidate without double-screening, solo focus blocks (`attendeeCount == 0`) are excluded deterministically, meeting-prep handoffs hold the source/item `FOR SHARE` lock (`MemberSourceItems.while_current/2`), and primary `settle/2` plus prep `merge_attention/2` atomically preserve each other's JSONB fields in SQL (`pending_items` treats `attention->>'outcome' IS NULL` as still pending, marking `prep_start_ms` only on terminal outcomes and retrying deferred prep after `prep_deferred_until`). Synthetic `meeting_prep`, `web_radar`, and Gmail Promotions rescue (`mentions_your_work`) candidates are server-enforced in `ProactiveCheck.decide/5` to never set `code: true` and to route only as `signal` through the capped `signal` pool (settling any `interrupt`/`ask` as `briefing`, and `reserve_eligible?/2` returns `false`), and any `signal` decision forces `code: false` so it cannot spend the `code` pool. A 6-hourly Oban worker ([ProactiveWebRadar](../../systems/apps/comma_web/lib/comma_web/proactive_web_radar.ex), gated behind `comma.proactive.web_radar_enabled` / `:proactive_web_radar_enabled`, default `false` until per-user Exa metering is wired, and requiring Exa configuration) sweeps public mentions published in the last 48 hours for up to three non-`interest` portrait `term:` watch targets (`MemberPortrait.web_radar_terms/1`) on personal Workspaces (180 s worker timeout, propagating search errors for Oban retry, filtering seen URLs before capping at 3 hits/sweep, and quoting each watched term verbatim), requires a word-boundary term match on a clean public HTTPS content URL, deduplicates both handed-over Home `MailInteraction` keys (`["web_radar", sha256(url)]`) and recently settled URLs (72 h bounded Redis cache), and screens hits through `ProactiveCheck.screen_external/6` under the same `signal` cap.
For each matter, the screening returns whose move it is (`role`), what happens if the owner does nothing (`cost`, `due` time and whether it is `reversible`), and a `decision`: `interrupt`, `ask`, `signal`, `briefing` or `resolved`, with a one-sentence `reason` that cites the evidence. An `interrupt`, `ask` or `signal` matter also gets a chat message whose inline Markdown links, autolinks, and bare `http(s)://` URLs are verified server-side against `https://` URLs present in the candidate, `linked`, notebook, `relatedContext`, or `research` (unverified or junk-body links are stripped). The role is `act` (the owner must do something), `waiting` (another person or an agent has the next move), `calendar`, `someday` or `reference`. Seeing an item is not owning it: a subscription or another person's pull request is `reference`. Importance does not depend on whether the item is work or personal. Mail and notices addressed to the owner are about the owner unless the evidence shows otherwise. The server does not change a decision (except enforcing that `meeting_prep`/`web_radar`/Gmail `mentions_your_work` triggers cannot escalate to `interrupt`/`ask`/`code`, that `signal` always clears `code: false`, that already-started confirmed calendar events settle as `briefing` with `role: "calendar"`, and that watched-channel Slack bystander messages classified structurally by Slack protocol facts into `slackAudience` `other_users`, `other_thread`, or `unaddressed_group` settle as `briefing` with `role: "reference"` and `link: "watch"` when claiming `link: "named"` or escalating bystander chatter to `interrupt`/`ask` without Home continuity or urgent/deadline portrait duty). `ask` marks a matter that waits on an unnamed person whom the owner plausibly is; the Router asks the owner instead of reminding them. `signal` marks a strictly capped non-obligation high-value insight tied directly to a product, project, draft, active work, or explicit personal interest in the owner's portrait or notebook (actionable readiness with non-obvious context, cross-source contradiction, a direct milestone or public mention for the owner's own product, a pre-meeting brief with concrete cross-source context, or a high-match personal opportunity tied to an explicit `interest`/`preference` with tailored buying or curation advice; grounded by a link beyond `subscribed`/`none` or a server-verified literal `watch:` portrait term hit, `matchedPortraitTerms`), never from `in_your_junk_folder`; `ConversationActor` delivers `signal` handoffs with dedicated non-rejudging delivery text, and `ProactiveExecution.actionable?/1` keeps `someday` and `mentions_your_work` signals plain text without a `draft_task` card. `resolved` settles the matter when `linked` or the Home history shows it closed or answered.
The screening also reads the owner's latest Home matters, at most 20 changed within 60 days, as the notebook shows them: subject, state, level (the projection of the screening decision: `interrupt` is high, `ask` is ask, `signal` and `briefing` are normal, `resolved` is low), the Router's decision and reason, cost and due time. It may answer that the item `continues` one of them, a later step of or new evidence about the same matter in another thread; the handoff carries that matter's subject, level and Router decision to the Router, and the notebook shows the two together. The screening also reads the owner's Router memory file `/memory/semantic/user.md`, the portrait first (at most 6,144 bytes). The portrait adds no entity: it is a section of that file between `<!-- comma:portrait -->` markers, at most 3,072 bytes and 14 entries (priority-ordered preserving exclusions and preferences first, at most 2 `alias` entries, and at most 5 `interest` entries), one line per entry: a name or account of the owner, a duty, ongoing work, a place, a preference, a personal interest, or an exclusion, each with the date it was last confirmed (parsed once via `MemberPortrait.entries/1`, passing structured `previous` entries 1:1 with the output schema). The Router corrects it with its memory tools. Only a Workspace whose owner is its only member gets a portrait. The Decide pre-gate receives up to 12 portrait lines selected structurally via `MemberPortrait.select_for_pregate/3` (`exclusion`/`preference` first, then exact channel/term/repo matches, then up to 8 newest `duty`/`ongoing`, then up to 3 `interest`), up to 8 active notebook lines, and unfurled `web_page` titles/excerpts so arrivals touching the owner's portrait or notebook escalate to full screening without interests starving exclusions or work duties.
The screening also reads recent Home conversation messages (within 6 hours when timestamped, carrying `minutesAgo`, and excluding Comma's own prior agent messages for `meeting_prep` candidates) and the owner's proactive notebook as last rendered (`/Comma/Notebook.md`, see below) with each candidate: what needs the owner, the briefing, what comes up later, what waits on others, the owner's open threads (stripped for `meeting_prep` candidates so unverified open-thread state is not asserted before live verification), the watches and the portrait. It leaves out what Comma did not interrupt the owner about and what is done, and cuts the rest at a line end within 10,000 bytes. It reads the notebook only while the owner is the Workspace's only member, also before a render deletes it. It reads each candidate with that context. A candidate that delivers, answers, changes or repeats something the notebook lists, also from another source or thread, such as a release mail for a release the owner asked about in Slack, is judged as part of it, and its reason and message say how it relates. The same bar decides. A candidate that relates to nothing listed is judged alone. A notebook that is missing or withdrawn is left out.
A portrait line can end with `watch:` targets that the input names (up to four per entry, complementary rather than mutually exclusive): Slack channels (at most eight, non-`interest` only), GitHub repositories (at most three, non-`interest` only), and distinctive product, project, or personal-interest proper names (`term:<name>`, at most five total with work terms ranked first and up to three `interest:` terms filling remaining slots; excluding generic English and Chinese retail/hobby/work words); an exclusion's targets are never read, and `interest:` terms rescue matching Gmail promotions (which may unfurl public links under `mentions_your_work`) without entering Slack work-channel ranking or triggering `ProactiveWebRadar` sweeps. In the first collection of each hour, the Slack member read adds the last day's bot posts, requests, work watched-term mentions (ranked ahead of link-only shares) and at most two public content-link shares per channel, at most five threads each and ten in total, as `posted_where_your_work_is`, the GitHub read adds each repository's failed Actions runs of the last day as `failed_in_your_repo`, and the Gmail read runs one bounded promotions-tab query (`maxResults: 5`) matching the owner's watched terms to rescue matching product/project newsletters or interest notices as `mentions_your_work`. Gmail inbox, promotions-rescue, and spam queries do not restrict by `to:me`, so shared-alias and Google Group mail delivered to the member's mailbox enters the pool (carrying a bounded `to` recipient header when not addressed directly to the member's own address, and keeping attachment-only mail with a subject as readable with unread-attachment marking). The judgment gets each item's minutes since arrival; a login or verification code at most ten minutes old is `interrupt`, and the proactive skill sends it only to Home.
A collection queues the day's portrait refresh. It reads the owner's own Slack messages of 30 days (degrading to empty Slack messages when Slack is unavailable so portrait refreshes still run from other sources), at most 15 thread starts, at most 30 of the owner's own pool items from other sources (pull requests, assigned issues, edited pages), up to 15 newest non-junk Gmail/Outlook mail items ordered by `facts["messageTimestamp"]` falling back to `first_seen_at` (`personalSignals`, reading real email snippets from `context["text"]`, excluding Outlook calendar events, items previously marked `code: true`, and items matching best-effort noise regexes for automated CI/alerts, login/2FA/reset-code cues, and financial/medical notices across title and full pooled body/excerpt before 160-char snippet truncation, at most 3,000 bytes, zero extra provider reads; personal-signal URLs stay out of watch-term `corpus`), bounded Router memory notes (`/memory/semantic/people.md` and `/memory/semantic/glossary.md` read first with a reserved share, followed by up to seven newest `/memory/episodes/YYYY-MM-DD.md` files within 14 days, at most 6,000 bytes total), up to 30 recent owner Comma Tasks and owner-filtered connected station Task index rows (`CommaWeb.ProactiveOwner`, fail-closed by owner email and device owner binding, at most 4,000 bytes), the owner's own substantive Home messages (excluding agent reminders and skipped/dismissed question-card replies) and the rest of the file, and asks the Router model once without tools. The server keeps an entry only with typed evidence from that input (`duty`/`ongoing`/`place`/`alias`/`preference`/`exclusion` require active first-party evidence — `home`, `facts`, `memory`, `tasks`, `sentMail`, `calendar`, or matching first-party URLs — while `personalSignals` may ground `interest` entries only) or as an unchanged earlier entry, caps `interest` entries at 5 and total entries at 14 in priority order, and drops an `ongoing` entry not confirmed for 14 days and any other non-permanent entry not confirmed for 60 days unless it is an exclusion, a preference, or an interest. It then rewrites only the portrait section through the Router's workspace operation, billed as storage. A failed refresh changes nothing. The notebook lists the portrait.

The team glossary adds no entity either. It is the Router memory file `/memory/semantic/glossary.md` that the meeting paths read (`Salix.Bindings.MeetingGlossary`): its correct forms go to the recording ASR, and its corrections (`heard → Right`) replace text in transcripts and meeting memory. The Router writes its own lines with `memory.write` when a person corrects a name; Comma never changes or expires them and adds nothing they already hold. Comma keeps a section between `<!-- comma:glossary` markers ([member glossary](../../systems/apps/comma_web/lib/comma_web/member_glossary.ex)) with two kinds of entries. A correction comes only from the owner's own words: the server keeps one only when both forms appear in the owner's messages of one desktop meeting Task, and it does not expire. A name (`→ Right`) only guides ASR spelling; the Router model may find it in the owner's messages or in `/memory/semantic/people.md`, its form must appear there. It stays while `people.md` holds it; otherwise it expires 60 days after the owner's new messages last showed it, as the server, not the model, checks. A line of the section Comma does not recognize stays as the Router's, and a section without its end marker ends at its first line that is not an entry. The section's start marker holds where the last refresh stopped reading. A refresh reads the messages the owner wrote after it (not those Comma sends under the owner's name, such as the recording instruction), from meeting Tasks active since then and the Home conversation, at most 16,000 bytes, and the next one continues; it lists at most 4,000 Tasks active since then, newest first, and does not read older ones beyond them. The first refresh reads meeting Tasks of the last 60 days. Comma's section stays at the end of the file, so a Router line wins a heard form, and the owner's newer correction replaces Comma's older one. Without new messages and with an unchanged `people.md` it asks no model. At most one refresh runs a day per Workspace, queued with the portrait's collection and by a daily sweep ([sweep](../../systems/apps/comma_web/lib/comma_web/member_glossary_sweep.ex)) of Workspaces whose owner was seen in the last day, one page of 500 Workspaces a job. Only a Workspace whose owner is its only member gets the refresh.

The server validates the matter IDs and hands each `interrupt` or `ask` matter whose role is `act`, with its assessment, reason and `linked`, to the canonical Router session as hidden Home input. One check hands over at most three matters, earliest `due` first, then oldest arrival. Other roles settle as `waiting` or `quiet` with their role. `briefing` matters stay in the daily briefing and the notebook. An `interrupt` matter that this check did not hand over stays pending and is screened again at the next check.
The judgment also says what ties the item to the owner (`link`: named, assigned, authored, review_requested, account, portrait, conversation, subscribed or none). An obligation (`interrupt` or `ask`) whose link is `subscribed` or `none` reaches no one: watching or being copied is not responsibility. A `signal` requires either a link beyond `subscribed`/`none` or a server-verified literal portrait term hit (`matchedPortraitTerms`) and never routes from `in_your_junk_folder`.
The judgment also says whether the item only `repeats` a listed matter: a copy, a resend or another alert of the same failure, with no new cost, deadline, person waiting or change of state. A Home matter of the same key that changed within 24 hours (seven days once handled), or the earlier matter the item `continues` once it was decided `quiet` or handled in that time, absorbs the item only when the judgment says it repeats that matter, unless it decides `interrupt` where the earlier matter did not, gives an earlier due time or makes it reserve-eligible. The server tells a copy from a new event in the same thread or chain only through that answer. A later step that is not a copy reaches the Router with the earlier matter, its state, decision and reason (`continues`), and the Router weighs what the owner already decided. The item settles as `duplicate` with the matter it repeats (`of`).
An item that the judgment did not rate stays pending as `retry`, a bounded number of times; nothing settles it without a rating.
Each matter is screened in its own model call. Comma billing denials (`:insufficient_credits` or denied `:billing_unavailable`) cancel the check without job retries. Account-level provider unavailability (HTTP 401/402, provider quota/billing unavailability, empty subscription pools, and HTTP 429 or cooling responses carrying a long `retry_after_ms`/`reset_at` of at least 60 seconds) short-circuits the batch and snoozes the check (15 minutes to 6 hours, 1 hour default) without counting per-item failures or marking items `isolated`; brief 429 or short cooling responses without a long backoff stay on normal Oban retries. HTTP 403/404 snoozes as account-level when no peer matter's model call in the batch succeeds (local worker absorption and pre-gate settlements do not count as provider success), and isolates only the failing matter when a peer model call succeeds. Mixed batch errors resolve deterministically by recovery precedence regardless of matter order (billing denial cancel, then account-level provider snooze, then retryable error). A per-item unusable answer (`:invalid_attention_decision` or `:invalid_briefing_content`) retries on its own matter alone without discarding other matters screened in the same check, and `:dependency_saturated` leaves only the saturated matter pending untouched while settling completed peers (retrying the check only when every matter is saturated). A per-item timeout or item-level `permanent_provider_error` (such as an output limit) ends the check without job retries: its items stay pending with `failures` counted apart from usable-answer attempts, and are judged apart from new arrivals after a backoff of 15 minutes that doubles with each failure up to 6 hours, when nothing new waits or an hour after the backoff, fewest failures first, in a batch that halves with each failure. A single-item matter that fails with an item-level `permanent_provider_error` or repeated timeouts (`failures >= 2`) is marked `isolated`; it keeps being retried at its backoff, and the notebook lists it, until it is judged or expires with the pool. Full Gmail and Outlook mail normalization and reads accept attachment-only emails (empty body with non-empty attachments) without overwriting pooled excerpts when both body and attachments are empty. Oversized single-message bodies (over 8 KB) and single-page threads exceeding 12 KB (or Gmail threads over 20 messages) truncate at UTF-8 boundaries while keeping the target message and newest replies in chronological order, preserving attachment reads and setting `thread_complete: false` (and `truncated: true` on trimmed bodies and merged `full_message` context); paginated Outlook threads (`@odata.nextLink`) continue to fail closed.
The Router reads current context, writes the reminder and sends it. It withholds a handed-over matter only for evidence that the screening did not have, such as a Home message or a source read after the handoff. It records that with `quiet` and a short reason. The screening result is evidence, not a user-visible reply.
The consumer routes only while the judged item still waits, unchanged. It holds the item and source state rows locked during the handoff. A revocation, source change, or new collection commits before the check, which routes nothing, or after the accepted input.
The consumer records the outcome and assessment when it settles a rated matter. Routed, briefing and resolved settlements also keep the screening decision and reason. Deferred settlements keep the budget reason instead; duplicate settlements keep the repeated matter reference. Only the handoff carries link evidence; the pool does not keep it.
An `unclear` or unusable screening decides nothing: the matter's items stay pending as `retry` and are screened again, at most three times, before they settle as `invalid`. Other matters of the check are screened apart and do not wait for it. A pool item whose matter the owner's watch follows is not handed over again by the check. The judgment decides only from the evidence. For a handed-over matter, `recommendation.read` returns the item from the latest Routine snapshot, or the pool item when no fresh snapshot names it.
Home Conversation metadata holds two budgets per owner, each an ordinary pool and a reserve. At most twelve ordinary and six reserve automatic Router handoffs in 24 hours bound the Router's cost.
A matter is reserve-eligible only when its assessment's role is `act`, it has a cost, and the cost is due between one day ago and one day ahead, or three days ahead when it cannot be undone, or it cannot be undone and names no time, such as a sign-in the owner may not recognize. A cost that is already landing is due now. The urgency label, the sender and the folder do not decide it; the judgment weighs junk-folder claims by their evidence. The check asks for the reserve with `pool` `reserve`; [MailInteraction](../../systems/apps/salix_im/lib/salix_im/mail_interaction.ex) checks eligibility again from the stored assessment at every spend. It spends the ordinary pool while that is open and the reserve only after it closes; other matters never spend the reserve.
ConversationActor spends the handoff budget when it reserves the hidden input, in the same write that checks it, so concurrent handoffs cannot overspend a pool.
The Router records its decision on the matter with `proactive.act`: `notify`, `quiet` with a reason, or `snooze` to recheck later. The value keeps the latest decision and reason. A `quiet` that withholds a matter the screening decided to interrupt names the evidence the screening did not have.
When the handoff or the notification pool the matter may use is closed, the check hands nothing over. The item settles as `deferred` with the `reason` (`handoff_budget`, `notification_budget` or `budgets`), the `pool` and `next_at`, when the pool opens or, for an `act` matter with a due time, when the due time enters the reserve window if that is sooner. A `waiting` item with a due time also gets that `next_at`. Such items wait again from `next_at` (`trigger` `budget`) at most four times (`rechecks`); after that they stay in the owner's next actions. A wait for the matter's own due time (`trigger` `due`) always runs. `next_at` is always later than the check.
`notify` on an automatic matter spends the notification budget: an ordinary pool at least 30 minutes apart and at most five in 24 hours, and a reserve of four for a reserve-eligible matter, which also skips the spacing.
A login or verification code is a matter whose screening sets `code` true. The check hands it over with `pool` `code`. It spends neither the ordinary pools nor the reserve, but a code pool of six handoffs and six notifications in 24 hours, without spacing. [MailInteraction](../../systems/apps/salix_im/lib/salix_im/mail_interaction.ex) spends the code pool only when the stored assessment also says `code`; a caller's `pool` alone is an ordinary request. A high-value non-obligation `signal` matter sets `signal` true in its assessment and hands over with `pool` `signal`; it spends its own isolated signal pool (four handoffs and two notifications in 24 hours, spaced at least two hours apart), defers behind active calendar meetings like ordinary handoffs, and never earns the reserve. Owner-initiated agent stops (accounts `station_task` and `task`) spend independent agent pools so active agent work neither starves nor is starved by external inbox limits: `pool` `agent` (120 handoffs and 30 notifications in 24 hours, without spacing) and `pool` `agent_code` for expiring interactive agent cards when the stored assessment sets `code` true (40 handoffs and 40 notifications in 24 hours, without spacing). Non-agent accounts requesting `agent` or `agent_code` fall back to the ordinary pools. `notify` fails while the pool it may use is closed. Staying quiet spends no notification.
The proactive replay keeps a fixed set of real matters from owners who agree to it. It is stored outside the repository because it holds private source content. Each matter carries the decision that the owner's feedback or a reviewed sample confirms. A change to the screening prompt, the bar, the evidence reads or the budgets reports three measures on the full set: the share of handoffs that the Router delivers, the confirmed `interrupt` matters that were not delivered, and the 90th percentile time from arrival to delivery. Each item runs three times, because the model can decide one item differently on two runs; the report names the items whose decision changes between runs. A change is tuned on one part of the set and accepted on matters that did not take part in the tuning. A single case does not accept or reject a change.
The screening timeout comes from the measured latency of one matter's screening, so that at most 2% of screenings fail on time. A failed screening counts toward that measure.
An automatic handoff marks its hidden input `proactive_handoff`; continuations of that turn keep the origin. While an activation holds such an input, both `im_api.internal.task.create` and `im_api.internal.send_message` targeting a `station:*` conversation (`SalixAgent.ToolCallProvenance`) must name the owner's message that asks for the delegation as `source_message_id` (normal Home `cnv1_*` replies remain allowed), and a turn that only such inputs started cannot create a draft Task (`proactive.act` `draft`): importance does not delegate work. At handoff time, [ProactiveExecution](../../systems/apps/comma_web/lib/comma_web/proactive_execution.ex) attaches a bounded read-only `execution` map (grounded GitHub `repo` / `pull_request` parsed via strict `URI.parse` `https://github.com` host/path grammar only from the item's canonical GitHub URL, structured GitHub-linked evidence whose PR/issue is open, or portrait-watched `repo:owner/name` targets — never non-GitHub redirect URLs, research text, or arbitrary third-party links — up to three connected stations from `SalixEnv.StillfailDevices`, and `actionable` / `suggested_actions`; omitted (`nil`) for verification codes and non-actionable pure read-only FYIs), forwarded alongside `research` by `ConversationActor` into the Home Router input (`signal` handoffs receive dedicated non-rejudging delivery text). For actionable Home handoffs, the Router may attach one native `ConversationQuestion` card offering grounded one-tap next steps (`sandbox_pr`/`sandbox_repo`, `new_station_task`, or `draft_task`) plus a close/skip option; the owner's tap sends an ordinary user Message that supplies `source_message_id` and authorizes the Task without weakening the delegation invariant. Watch wakes, schedules and Loops keep the origins and authority the owner gave them; no automatic handoff carries standing authority to start work.
Replies, reminders the owner scheduled and reports from watches the owner asked for do not spend the budget.
Only a Router decision creates a visible reminder: the need, an offered next step, then the source link. Raw Slack/Feishu channel and user IDs are resolved upstream at collection and screening (`ProviderDisplay.humanize_text/2` and `ProviderDisplay.replace_raw_ids/2`) rather than rewritten again on Home egress.
Background checks and due reminders cannot select personal IM delivery targets. Queued effects from the removed personal reminder sender fail closed.
The Router uses ordinary reply tools. `proactive.act` with `track` updates source state without sending a message.
Fixed system receipts, Task status cards, and direct Telegram Task topics retain their existing delivery contracts.
Snooze, handled and other actions append hidden app events. Earlier reminders keep a stored `mail_reference` block. Clients render only their text.
A proactive watch is a Background Loop with a Comma owner source binding, enrolled only when the owner asks Comma to follow one matter. Comma installs one bundled source-neutral program. Its `agent.notify` wakes become the owner's Home matter, not automatic, on the one proactive handoff path; the Router input keeps the Loop's origin and label. Salix lets a product that owns a Loop deliver its wakes through the authorization adapter's `deliver/4`; other Loops wake their Session directly.
Generic Loops remain Agent-authored. The binding pins a Workspace, user, connection, and consent revision. Slack, GitHub, Linear, and Notion watches pin the Group's active managed OAuth binding. Public web watches (`web.search` with a query up to 200 bytes, or `web.read_pages` with 1 to 3 `SalixAgent.Tools.Web.public_url?/1` URLs) require a poll interval of at least 15 minutes (`900_000` ms) and accept no Composio trigger. The Loop may call only the pinned read and receives a bounded projection of it; a Slack thread read keeps its end, where replies arrive. A new watch that cannot start leaves no Loop; a replaced watch returns to its earlier recipe. Each Agent admits at most 16 product bindings. Loop pause/resume and durable events retain their existing owners.
Collection deletes the default Home and Gmail Loops that earlier releases enrolled. It discards their pending events and reads those items from the sources.
A Task may hold existing `source_refs.comma_mail` or `source_refs.proactive` correlation metadata. ConversationServer and ConversationActor own atomic association writes.
This metadata grants no source authority. Every provider read independently checks current consent.
ConversationSearch projects the account/thread for positive discovery only. Routine reads canonical Task status and never creates a Task from lookup absence.
Home Conversation metadata owns bounded source interaction values, keyed by account/source reference. These are not new entities.
The existing snapshot retains at most 18 selected source references and contexts before UI Task rewriting.
Gmail retains canonical account/thread/message identity and optional Task correlation. Other matters use compact source URL references and
the pool evidence version for deduplication, never authorization. Earlier snapshots without a version use their quoted source excerpt. Routine and the proactive consumer share these keys, so handled state hides the matching Routine row.
No generated suggestion title or refresh generation can undo handled state. Older snapshots need a refresh for structured recipes.
Non-mail rechecks read published Routine evidence with its generation/time, not live provider state.
The current Routine member binding and source revision still authorize every read.
A single bounded Home read removes matching handled matters from the Routine rail and attention overview.
A failed Routine run has a status read recipe that expires on recovery. Missing or stale snapshots do not prove completion.
Existing mail_interactions keys and durable values remain in place. Personal App, Telegram and WeChat actions use this same owner.
The value holds current message, owner, generation, handled state, one Schedule, optional Task, an exact pending command while in flight, and a compact idempotency witness (`action`, `generation`, `request_id`, and canonical command digest) for finalized replay and conflict checks. An automatic handoff adds its assessment and the earlier matter it continues.
ConversationServer and ConversationActor serialize actions. They reserve, perform idempotent effects, append a Message or app event, and finalize.
A failed operation remains pending. The owner can resume it after reload. Due retries resume their saved result before stale-generation checks.
The shared scheduler's `comma_mail` receiver owns timing and occurrence settlement. It preserves its Schedule until the due result commits.
Handled and snooze changes fence older final Home appends. A latest canonical Task read stops ended work without cross-Actor atomicity claims.
A resolved reply delivers once to the existing active Task through its Actor. It cannot reopen a terminal Task.
Routine projects handled source state and canonical Task status. A distinct new message can start new attention after the old message was handled or its linked Task ended.
Capacity is 128 sources and 256 KB per Home value. At capacity, finalized legacy command payloads are compacted in place first; if still full, a new matter drops the oldest settled unlinked matters first (handled, quiet or failed, with nothing pending, no Schedule, no Task, and not followed by an active watch). When no settled unlinked matter remains, matters untouched for at least 14 days with nothing pending, no Schedule, not followed by an active watch, and not an owned `task` matter still awaiting its `left:` leave observation (either unlinked active matters or settled matters retaining an old Task link) are dropped oldest first. When neither remains, unlinked automatic (`automatic: true`) active reminders untouched for at least 3 days (with nothing pending, no Schedule, no Task, not followed by an active watch, and not awaiting a `left:` leave observation) are dropped oldest first. Pending, scheduled, active task-linked, watched, awaiting-leave `task`, recent (<14 days) non-automatic active matters, and recent (<3 days) automatic active reminders are never dropped, and eviction fails closed if active watches cannot be queried; when none can be dropped, new tracking fails.
The due decision projects at most eight recent mail messages, 4 KB body text, and 1.2 KB Home history. Omitted evidence is explicit.
A watch Loop screens fresh evidence with the decision tool. Only confident, complete quiet decisions avoid the Router.
Uncertain, invalid, or unavailable screening decisions wake the canonical Router for a fresh source read and a Home decision.
A due reminder rechecks its source. A resolved matter or ended Task stops it. Every other recheck reaches the Router, including one that cannot decide. The due event itself never sends a user message; the Router sends the reminder the owner asked for unless it is resolved.
Comma conversations are also a proactive source. An owned Task that becomes escalated or failed is handed to the owner's Router as a Home matter with key `["task", task_id]`.
Salix calls the product's Task status observer when it publishes a Task status; the publication recovery row makes that call at least once per change. For an escalated or failed Task the observer queues one Oban job per status version; other statuses touch no Comma state. It never mutates the Task.
The job re-reads the Task, requires the Workspace owner, and presents the matter as automatic with the observation `status:message_tail_seq`. One escalation hands over once, also after the owner answered. The switch and the handoff budget apply.
The collection chain closes the matter when the Task left escalated or failed, which re-arms the next escalation even after the matter was handled, and when the owner wrote in the Task after it asked. It checks at most eight task matters from Home metadata and never lists Tasks.
`proactive.state` lists the owner's bound personal chats as `personal_targets`: the exact Telegram, WeChat, iMessage or LINE reply tool and arguments, never credentials. A WeChat target is ready only after the owner wrote once since binding. The Router sends a reminder it decided on to each ready target after its Home reply while `app_active` is false. `app_active` is true when a signed-in desktop App reported use in the last three minutes. The App reports use at most once a minute through `POST /v1/comma/auth/session/activity`, only while the computer had input in the last two minutes, its main window is open, and its system and Router message notifications are on and allowed by the OS. Then a Router reply in Home reaches the owner as a banner or in the open window. [Sessions](../../systems/apps/comma_core/lib/comma/accounts/sessions.ex) records it as `active_at` on the existing Auth Session; it adds no presence entity. One `notify` spends one notification for every channel.

When `app_active` is true and the Router commits `notify` for an automatic non-code, non-signal matter while the owner has at least one ready `personal_targets` entry, [ProactiveUnreadFallback](../../systems/apps/comma_web/lib/comma_web/proactive_unread_fallback.ex) schedules one bounded 3-minute Oban check after initializing the Router read baseline. If after 3 minutes the Router's committed Home reminder remains unread (`read_seq < msg.seq`), unanswered in Home (including inbound personal IM replies), and the matter has not been handled, quieted, snoozed, or superseded, the server forwards that exact Router-authored reminder text (zero LLM calls) to each currently ready personal target through `SalixIM.Provider.call_api`. Verification codes (`code`/`agent_code`) and `signal` insights are never forwarded. Both iOS and desktop/web Home advance `read_seq` through `POST /v1/comma/groups/:group_id/router-notifications/read` when the person opens or interacts with Home.
Publishing a scheduled Routine briefing updates the Routine projection and queues a proactive notebook render; it does not hand over to the Router or emit a briefing-updated notification.
Draft actions create one Task through the durable creation receipt. Retries recover that Task. Source-only reminders create no Task.
The proactive notebook is a projection, not an entity. It is one Markdown file, `/Comma/Notebook.md`, in the Router's VFS. The owner reads it in Drive's System Files, read-only, without a device.
The server renders it from the owner's Home values, watch Loops, pool source states and the latest judged pool items. No model writes it.
It also lists the owner's open [Open Threads](#open-threads) and the latest published Routine briefing, also while a run refreshes it or after a failed run, with what happened to each item since, and marks quiet pool items that the briefing includes. Routine publication queues a render.
It groups matters by what needs the owner, what comes up later, what waits, what the Router did not interrupt them about with its reason, and what is done. Each Home value keeps the time it last changed for this order. Judged pool items whose role is `act` and that were not handed over, quiet or deferred with the reason and `next_at`, come up later; `waiting` items wait. `proactive.state` lists the same items as `next_actions` and `waiting` for the Router, under the same single-member rule. A change to the source item, a due-time recheck or a deferral's `next_at` judges it again.
Matter changes, owner-scheduled due reminders, collections and proactive checks queue one render. Renders merge within one minute. A render equal to the stored file writes nothing, and source read times show only the hour.
A lost or edited file is replaced by the next render.
Every member's Router turn can read the Router's VFS. The notebook holds private source titles, so it is written only while the owner is the Workspace's only member. Otherwise the render deletes it.
`proactive.state` returns its VFS path when the file exists, so the Router can point to it.
Implementation: [product controls](../../systems/apps/comma_web/lib/comma_web/proactive.ex),
[proactive notebook](../../systems/apps/comma_web/lib/comma_web/proactive_notebook.ex),
[proactive consumer](../../systems/apps/comma_web/lib/comma_web/proactive_check.ex),
[attention judgment](../../systems/apps/comma_web/lib/comma_web/recommendation_renderer.ex),
[member portrait](../../systems/apps/comma_web/lib/comma_web/member_portrait.ex),
[state kernel](../../systems/apps/salix_store/lib/salix_store/proactive_kernel.ex),
[matters](../../systems/apps/comma_web/lib/comma_web/proactive_matters.ex),
[linked evidence](../../systems/apps/comma_web/lib/comma_web/proactive_evidence.ex),
[local/web research](../../systems/apps/comma_web/lib/comma_web/proactive_research.ex),
[meeting prep](../../systems/apps/comma_web/lib/comma_web/proactive_meeting_prep.ex),
[web radar](../../systems/apps/comma_web/lib/comma_web/proactive_web_radar.ex),
[execution targeting](../../systems/apps/comma_web/lib/comma_web/proactive_execution.ex),
[bundled watch and consent](../../systems/apps/comma_web/lib/comma_web/proactive_watch.ex),
[personal destinations](../../systems/apps/comma_web/lib/comma_web/proactive_delivery.ex),
[unread personal IM fallback](../../systems/apps/comma_web/lib/comma_web/proactive_unread_fallback.ex),
[Routine projection](../../systems/apps/comma_web/lib/comma_web/proactive_routine.ex),
[mail Task projection](../../systems/apps/comma_web/lib/comma_web/recommendation_mail_tasks.ex),
[Home owner value](../../systems/apps/salix_im/lib/salix_im/mail_interaction.ex),
[Home API and receiver](../../systems/apps/comma_web/lib/comma_web/home_mail.ex).

### Member source items

A Member Source Item is one normalized item that reaches a member through a connected source: mail, a message, a pull request, an issue, a document comment or an event.
Reuse is insufficient: a Recommendation Run holds source evidence only until it settles, and a Snapshot keeps only selected items. Consumers need arrivals and changes across runs.
Identity is the Recommendation Profile, the source account and the item URL digest. Scope is one member in one Workspace.
Collection is the only writer of item content. It stores bounded excerpts, never raw provider payloads: title, a 1,200-character excerpt, a 600-character prompt context, a 1.2 KB context, relationship, recipient, facts and mail IDs.
A version fingerprint covers all bounded stored evidence, including dates, roles and surrounding context, not only the shortened prompt. A changed version waits for consumers again. Each consumer owns its own outcome on the item.
Collection also stores the record's source quote, which the Routine card shows under its task and a briefing link shows on hover. It is display text outside the version, so each collection rewrites it in place, and a new wording keeps the version, the outcomes and the queue position.
An item waits for consumers while its source's latest successful collection returns it and no later attempt failed as a whole. A retryable item from a rolling-window source or a truncated read keeps a 48-hour recovery window for up to three attempts and three failures even after its key leaves the latest page. Mail the member answered in a non-truncated mailbox read leaves the result and stops waiting.
Mail collection also reads the junk or spam folder. It keeps at most 10 recent junk items outside inbox threads, with the relationship `in_your_junk_folder`. A failed junk read leaves only those items out.
An item expires 5 days after collection last saw it. An hourly sweep deletes it. Each source keeps at most 400 items, retaining active retry, wakeable deferred, waiting and due-scheduled items first, then unjudged arrivals, ahead of settled history.
Each source also has one collection state in the pool: the last attempt, the last successful collection and the items it returned, the member subject, any failure and the trigger ID.
The state has no lifecycle of its own. Collection writes it, and it leaves with the source's items.
Disabling or removing a source, rebinding its app, disconnecting its account or removing the app deletes the source's items and state at once. Leaving member mode deletes all of them. The setting change and the deletion commit together. Recording rechecks the locked profile selection and current source binding, so late reads cannot restore withdrawn items. Source purges share the profile lock. Profile deletion deletes both.
A source collected for the first time, or not collected for 5 days, records a baseline: its items are history, not arrivals, so expired history never returns.
A member Routine Run reads each source's latest successful collection, in the order the source returned its items, excluding items settled at that version as `resolved`, `dismissed`, `duplicate`, `reference` or unowned (`subscribed` or `none`).
It collects first when a source was not attempted within the Run's window, when its latest attempt failed, or when the member changed the account binding.
The window is the 15-minute collection interval for a scheduled Run and one minute for other Runs.
Collection runs every 15 minutes for the owner, and when a Routine Run needs it.
When the Composio settings have webhook ingress, collection also creates one trigger for each owner Gmail or Outlook source and records its ID.
A trigger event only schedules a read of that one source, at least one minute after the source's previous read. The event data is neither stored nor shown.
Mail screening uses the provider receipt time for age, not the first collection time. A missing or invalid receipt time leaves age unknown.
The provider trigger stays provider-owned. Removing the source deletes only the recorded ID.
Items grant no source authority. Consent and bindings authorize every collection.
Implementation: [item pool](../../systems/apps/comma_core/lib/comma/member_source_items.ex),
[collection](../../systems/apps/comma_web/lib/comma_web/member_source_ingest.ex),
[triggers](../../systems/apps/comma_web/lib/comma_web/member_source_triggers.ex),
[ingress](../../systems/apps/salix_web/lib/salix_web/composio_webhook.ex),
[retention](../../systems/apps/comma_core/lib/comma/workers/member_source_item_retention.ex).

### Open threads

An Open Thread is something the Workspace owner left open in their own messages: a promise (`promised`), a question nobody answered yet (`asked`) or a problem they raised (`blocked`).
Reuse is insufficient. A Member Source Item is what reaches the member, expires after 5 days and has collection as its only writer; an open thread comes from the owner's own messages, lasts weeks and keeps the owner's correction.
A Home matter is the Router's reminder state with budgets and decisions; an open thread interrupts no one by itself and spends nothing. The proactive screening reads the open ones through the notebook, so a later arrival about one is judged with it. The portrait is free text without per-entry state.
Identity is the Recommendation Profile, the source, the provider thread (`slack:<channel>/<thread ts>`) and the kind. Scope is the owner of a single-member Workspace.
`CommaWeb.OpenThreads` is the only writer of content. At most once an hour, beside member source ingestion, it reads through the first enabled Slack source and asks the Router model without tools, billed as the portrait. Discovery is best effort. Each refresh reads up to 300 own messages of 30 days (paginating past 100 until reaching the source's cursor), with the first 15 messages of at most 15 of their threads newer than the cursor, read one at a time, and sends the model those after the source's cursor (the first refresh starts a day back), in chronological oldest-first batches that each fit 60 messages and 24 KB and carry open state forward across batches; a message too large alone is cut to fit. The cursor then moves to the newest message sent. When more than 300 messages arrived since the last refresh, the older ones are skipped and the job logs it. A failed batch moves nothing, so a retry may judge earlier batches again. A question someone answered counts as resolved; an acknowledgement alone does not. An answer lists at most 5 open threads, and may also return `closed` entries (`{id, evidence}`) to resolve an earlier open thread (including one discovered in an earlier batch of the same run, or a flat channel or group DM message outside a Slack thread) when the server verifies `evidence` is a strictly newer own message in the same Slack channel, recording the closing permalink, quote, and evidence timestamp without setting `corrected_at`. Tracking reads, at most once every 12 hours per thread and one thread at a time, the messages since the last check of at most 10 open uncorrected threads, those read longest ago first (`tracked_at`), falling back to the channel's messages in the hour after a root post that has no thread replies, so every open thread takes its turn; a read without news counts as a turn. A tracked thread whose cited GitHub pull requests or issues are all merged or closed settles without a model call; otherwise it asks the model once which of those with news are closed. A thread's checked position moves monotonically only when the model judged it, so news the model did not judge is read again. The cursor is a per-source row (`comma_open_thread_cursors`) with the threads' lifecycle.
The server keeps a thread only when it cites a permalink of those messages, and only that thread's cited messages are its evidence. A later message in the same thread updates it; an uncorrected resolved thread reopens only on strictly newer evidence. A thread the answer leaves out keeps its state.
The owner corrects a thread through the Router with `proactive.thread`, only while they are the Workspace's only member: `resolved`, `dismissed` or `open`. A resolved or dismissed thread keeps that status and its text until it expires; no extraction changes it. `open` returns it to the extraction. A correction takes the profile lock that recording holds, so it lands wholly before or after an extraction.
Silence never closes a thread. A thread expires 45 days after its latest evidence: reads leave it out, and the hourly retention sweep that deletes expired source items deletes it. Retention is longer than the 30-day read window, so a correction outlives the messages that could bring the thread back.
A profile keeps at most 40 uncorrected threads; the oldest beyond that leave. Corrections leave only by retention.
It runs only while automatic messages are on and the owner is the Workspace's only member. Otherwise the job deletes the owner's threads.
Recording holds the profile lock that source purges and setting changes take. Under it, the job checks again that the source is enabled, that the account the read used is still the source's current member account, and that the owner still holds a single-member Workspace with automatic messages on. A read that a rebind, revocation or setting change overtook records nothing.
Open threads share the item pool's source lifecycle: disabling or removing the source, rebinding or disconnecting its account, removing the app, leaving member mode or turning automatic messages on again deletes them with the source's items. Profile deletion deletes them.
The notebook lists at most 5 open threads that have evidence within 7 days or an upcoming `due_on`, showing each thread's evidence date, by priority: a due date first, then promises, then the newest, and counts the rest. `proactive.state` lists every open one and the 12 latest resolved ones as `open_threads`, so the Router can show what the notebook only counts. The proactive screening reads the ones the notebook lists as context for non-`meeting_prep` candidates (`meeting_prep` strips `open_threads` from the notebook); an open thread starts no screening by itself and does not reach the briefing or a handoff.
Implementation: [threads](../../systems/apps/comma_core/lib/comma/open_threads.ex),
[extraction](../../systems/apps/comma_web/lib/comma_web/open_threads.ex),
[retention](../../systems/apps/comma_core/lib/comma/workers/member_source_item_retention.ex),
[Router correction](../../systems/apps/comma_web/lib/comma_web/proactive.ex).

### Platform alert handling

[Alert Router Incident](../../systems/apps/alert_router/lib/alert_router/data/incident.ex) owns the source alert, Slack root, owner, and latest attributed report.
A Slack user claim or owner transfer changes the existing owner. A report does not verify recovery or close the source alert.
The handling revision fences scheduled reminders after a report or owner change. It is not a separate lifecycle entity.
[EventRecord](../../systems/apps/alert_router/lib/alert_router/data/event_record.ex) retains both source events and handling notices.
The existing delivery workers own channel/thread delivery, leases, and uncertain-result reconciliation for both.
[Remind](../../systems/apps/alert_router/lib/alert_router/workers/remind.ex) schedules one overdue notice per handling revision.
It does not own incident closure or service recovery. See [alert handling](../observability.md#slack-cards-and-investigation-progress).

### Paid-work admission

`BillingCore.FeeControl` owns availability; runtime owners own operation outcomes.
[BillingAvailability](../../systems/apps/salix_agent/lib/salix_agent/billing_availability.ex)
normalizes `billing_unavailable`, its reason, message and retryability. It stores no balance.
`insufficient_credits`, `account_inactive` and `missing_account` end the current attempt
without automatic business retry. Billing infrastructure errors retain existing recovery.

Paid platform LLM calls require at least one spendable credit before dispatch, including
background and auxiliary calls. Free Router models, tenant credentials, account pools
and unlimited grants retain their existing exemptions. This is availability admission,
not a reservation or a guarantee that an unknown-duration call cannot exhaust its balance.
Actual incurred usage still reaches the existing charging seam.

Cloud VM creation, archive wake, runtime installation and paid voice start check at request
and execution boundaries. A known refusal returns immediately through tools and Session
errors, instead of waiting for READY. It does not discard files, archives, credentials or
prior usage. A suspended resource remains recoverable under its existing lifecycle;
a rejected command is not automatically replayed when credits return.
Installation refusal retires only unclaimed pending targets. An accepted installation
keeps its existing claim owner and can commit its result.

Internal Sessions commit existing `llm_call_failed` at the materialized transcript HWM,
with `retryable=false`, then use existing failure notification and settlement. Matching
input cannot trigger another provider call after restart. Accepted messages, running tools
and their results remain. Explicit resume or new input authorizes again. Existing
`runtime_failure_reply` carries the financial reason after notification/compaction;
financial failures must not appear as model connection failures.
A tenant-funded call (tenant credentials or an account pool) whose provider reports an
exhausted account (HTTP 402, `insufficient_quota`, `billing_error`, a too-low credit
balance) uses the same path with reason `provider_quota_exhausted`. Its notice names the
provider account instead of Comma credits, and chat raises a provider toast rather than the credit toast.
A platform-funded call with the same provider report uses the path with reason `model_unavailable`.
The member cannot fund the platform's provider account. The Participant issue asks them to choose
another model or try again later, and the notice keeps the model failure text.
Each such refusal, and each platform-funded call whose key the provider rejects (401 or 403),
is counted in `salix_llm_platform_account_failures_total`, which pages operators (`platform_model_account_failed`).
The platform's DeepSeek balance is read every 5 minutes into `salix_llm_platform_account_balance`;
a low balance raises `platform_model_account_low_balance` before the account runs out.
The failed attempt records the catalog source and the member's Profile id and name, never a credential.
The Participant status publishes them as a bounded `issue_detail` with that issue only.
Clients name the provider and Profile, link its billing page when known, and open
Model & API at that Profile.

Implementation: [LLMMetering](../../systems/apps/billing_core/lib/billing_core/metering/llm_metering.ex),
[Drive](../../systems/native/verified_kernel/runtime/VerifiedKernel/Session/Drive.lean),
[Cloudflare](../../systems/apps/salix_web/lib/salix_web/compute_providers/cloudflare.ex),
[VoiceMetering](../../systems/apps/billing_core/lib/billing_core/voice_metering.ex).

An idle Session projects the financial reason.

## Comma Machine for Teams (CMFT)

A BridgeForTeams Project (`BridgeForTeams.Schema.Project`, an Agent Swarm) carries an `execution_mode` (`"cloud"` or `"cmft"`) and optional `cmft_config`. It does not touch Comma personal or team Workspaces (`comma_workspaces`). Mode changes broadcast cluster-wide over `SalixStore.Stations.PubSub` (`cmft:mode_changed`) into `Comma.Ports.CmftControl.Cache` (ETS), keeping non-CMFT groups isolated with zero blast radius if BFT is degraded.

- **CMFT Sandbox (`cmft_sandboxes`)**: A managed L4ES VM owned by a BFT Project, provisioned through `SalixWeb.L4ES` under `comma:<salix_group_id>`. On enrollment, the VM's Pion station joins `SalixStore.Stations` and is linked back to the sandbox's `station_id`. Moving a station to another Group revokes its prior Group's CMFT binding, and every CMFT profile/MCP/channel path checks active Roster `group_id` and `tenant_id` match. Deleting a sandbox removes it from `SalixStore.Stations` first, then deletes the L4ES VM, keeping `station_id` intact on roster failure so deletion is retryable.
- **CMFT Enroll Token (`cmft_enroll_tokens`)**: A single-use, SHA-256-hashed enrollment credential (`cmft.<tenant_id>.<group_id>.<id>.<secret>`) injected solely via L4ES `secrets.CMFT_ENROLL_TOKEN` on `create_sandbox` and `start_sandbox` (never returned in plaintext over HTTP).
- **CMFT Subscription Profiles (`SalixAgent.CmftProfiles`)**: Managed provider credentials reuse the native `SalixAgent.SubscriptionStore` Profile schema (`credential`, `source`, `name`, `email`, `disabled`, `status`, `quota`, `credentials`, plus `"managed_by" => "cmft_station"` and minimal pool/handover metadata) in `subscription_accounts` under `SalixStore.Ids.cmft_pool_tenant_id/0` (`"ten1_0000000000000000001"`), readable directly by `SubscriptionStore.public/1` and `wire_kind/1`. `SalixAgent.SubscriptionQuotaWorker` and cloud `AccountPool` refresh/quota paths explicitly exclude `managed_by = "cmft_station"` because OAuth refresh tokens belong exclusively to the station after one-time handover. Handover reservation and `managed_profiles` frame assembly execute inside a single `FOR UPDATE` transaction, serializing with `assign_account/2` (`409 oauth_handover_requires_reimport` on reassignment until credentials are rotated).
- **CMFT Channel Thread (`cmft_channel_threads`)**: Maps a CMFT `thread_key` to its BFT Project, Salix group, latest Conversation and verified reply target, plus `last_station_id` (the station or workspace device that last accepted it; the next dispatch prefers it while it stays eligible). CMFT v2 keys: the Project Router is one continuous Swarm session `cmft:router:<project_id>` across every channel; a Swarm Task Request runs in its own `cft_req:<srq_id>` thread (`conversation_id` is the request id; `mcp_only`, no `channel_outbound`; its turns settle no Router input); each Worker Session without its own station binding is isolated as `cmft:worker:<project_id>:<agent_id>:<session_id>`. Router and Worker deliveries of every business kind (user and attachment-only messages, cron, heartbeat, proactive, meeting `session_log`, Task callbacks, system notices; not lifecycle control frames, `no_wake`, `cmft_handled`, or `triage_investigation` Worker deliveries which stay in Salix cloud runtime as `:passthrough`; Slack ordinary intake still runs the Stage-1 `SalixWeb.TriageIntakeGate` (`SalixAgent.Decide`) silence filter before delegating non-silenced obligations to the CMFT Router) are intercepted in `SalixAgent.AgentActor.SessionDelivery.stage/3` after `EventArchive.Emit.delivery/2` (a Worker whose agent record cannot be read, or a Swarm whose CMFT mode cannot be read, fails the delivery; `SalixAgent.ConversationConsumer` keeps its frontier and asks again instead of running it in the cloud or rejecting it), and never enter the Session's actor: no Session record, input, archive or segment is written for them, and the Session is stored once, empty (one context, no message), when it accepts its first input, so readers of any release find its frontiers and accepted inputs; its revision then stays until the cloud writes it ([SalixAgent.InternalSessionStore.PG](../../systems/apps/salix_agent/lib/salix_agent/internal_session_store/pg.ex) `prepare_external_delivery/4`, `commit_external_delivery/4`). Before the frame leaves, the Session's row is born if missing (a refused first input stores nothing more) and a pending `salix_session_input_dedupe` row keeps the input's provenance under its own key (never the input's dedupe key), so a tool call the frame's token makes finds the input's origin at once. Once a target acknowledges, one transaction writes the input's dedupe row, drops the pending row and moves the Conversation frontier (`salix_session_sources`) to the input; a frontier never moves back. Both transactions hold the agent at the owner epoch the delivery started with (a cold agent's owner is started and has claimed first): an owner superseded or reclaimed before the ack writes nothing. A pending row is no duplicate for any release: the retry of a refused frame, on CMFT or in the cloud, stages the input again. A Conversation message the Session is not the target of moves only the frontier. A Session that runs in the cloud again, or the new Router Session a switch creates, starts from those frontiers (`SalixAgent.ConversationConsumer`, `InternalSessionStore.read_or_new_revision/3`), so nothing taken on CMFT replays, and a resident Session actor drops its revision after each such write. A turn's end (`cmft_turn_usage`) acknowledges only a Session that holds a transcript or queued input from before; a draft (`cmft_draft`) is placed by the latest input a target took on the Session's own thread (`BridgeForTeams.Cmft.channel_thread_source/2`; a refused frame does not move it), and shows no text when the report names another Conversation or, for a Router (whose thread spans its Conversations), names none. A delivery builds no cloud round configuration ahead for an agent that runs on CMFT, decided from the node's cache alone (`Comma.Ports.CmftControl.runs_on_cmft_cached?/2`; a `workers_only` Router still gets one). Frames carry `outbound_mode: "mcp_only"`, `metadata` (`event_kind`, `source_message_id`, `conversation_id`, `trusted_origin`, `attachments`), the agent's `CommaWeb.CmftContextBundle` (`system_instructions`, `context_rev`, `runtime`, `model`, `effort`) and a per-session `session_mcp`. Replies go out only through CFT MCP `im_api.*`, `ui.create` and `oauth.request_authorization`. The legacy v1 `channel_outbound` frame still delivers to the thread's latest verified reply target. Implementation: `CommaWeb.ChannelBridge`, `CommaWeb.CmftTransport`. A machine's `_meta` source ids cannot name an input Comma did not deliver to the Session (an id with no `salix_session_input_dedupe` row of the Session has no origin) and keep placing replies: a send without a destination defaults to their `reply_origin` (`SalixIM.Provider.reply_origin/0`), the one destination they name, or none when they name several, never the acting person's origin; among them, `CommaWeb.StationMcp` binds only the ids the call's verified `CmftMcpToken` signs (narrowed to the ids the call names, if any). A call runs in the MCP request's process (`SalixAgent.ExternalToolCall`, through `SessionToolDispatch` as a Session tool call), without the Session actor: the origins of its ids come from the token (the signed input's `origin`), else from the input's dedupe row (`provenance`, written before its frame leaves), else, for a row written before that column, from the Session's current turn; an id with no row, or an input whose role is not `user`, has none, and a read that fails ends the call before the tool runs. A call whose `_meta` names no input answers the one its token signs; a batch names all of its inputs. A direct capability call (`oauth.request_authorization`, `permission.request`, `location.request`, `runtime.auth`) commits its direct-poll record on the Session owner before it runs. A result that names Session state (an external-callback handoff and its wait) commits on the Session owner through its own owner RPC `AgentActor.commit_external_tool_events/4` (an owner of an older release answers `session_owner_outdated`), owned by the caller's direct poll. The bound ids alone decide the person a tool acts for (`requester_source_message_ids`: credentials, sign-ins, personal services and IM delegation discovery; none bound means no person), except that an `im_api.internal.task.create` that names no `source_message_id` while its `_meta` ids hold more than one person is refused with `acting_source_required`, as in a Router round (a token signs only its dispatch's input, the newest of the turn, so the Task and its card would otherwise go to whoever wrote last), and a `source_message_id` it names must be a bound id, the catalog every discovery method and execution share, and `StationMcp.policy/2`: `task_request.targets` and `task_request.send` run with the bound ids only and are refused with `cmft_source_binding_required` when none is bound (no token, a token without signed ids, or no common id).
- **CMFT Workspace Binding (`projects.cmft_workspace_device_id`, `projects.cmft_workspace_mode`)**: Why reuse of Sandbox is insufficient: an existing Monoid (still.fail) workspace is a user Device of the Swarm's group (`device_kind: "stillfail"`, `SalixEnv.StillfailDevices`, `comma <server> <token>`), never an enrolled managed station, so it is a value on the Project naming that Device, not a new entity. Scope: one Device per Project; `"workers_only"` runs Workers there and keeps the Router in the cloud, `"full"` runs both. Owner: `BridgeForTeams.Cmft` (`bind_workspace/3`, `set_workspace_mode/2`, `unbind_workspace/1`), driven by the audited Admin API `/v1/comma/admin/cmft/projects/:id/workspace(s)`. Lifecycle: bound and unbound by an operator; a bound Device that is connected (with a live connector run), is a still.fail station and declares `capabilities.cmft_v2 == 1` and `session_scoped_mcp == 1` makes the Project `ready_for_cmft` without a managed station or subscription pool. Unbinding a `"cmft"` Project that has no eligible managed station returns it to `"cloud"`. Dispatch is the `/v1/connect` request `cmft.dispatch`; the workspace reports `cmft.usage` and `cmft.draft`.
- **CMFT Session MCP Token (`CommaWeb.CmftMcpToken`)**: A signed credential minted per dispatch for one agent Session, binding `{tenant_id, group_id, project_id, agent_id, cft_session_id, role}`, the `source_message_ids` of the input its dispatch carried (with that input's trusted `origin` and the Session's `platform` when they fit in 4 KiB: provenance from the same dispatch, not a second authority, used only for the signed id), and exactly one machine: a bound workspace's `device_id` (sent as `Authorization: Bearer`) or a managed station's `station_id` (sent as `x-cmft-session-token` beside the Ed25519 signature, so a Worker chat's `tools/list` lists the Worker's catalog). Threat: without it any group Device or leaked transcript could act as any agent, and a station's Worker chat would act as the Router. Authority and verifier: Comma (`CommaWeb.StationMcp`), which re-checks on every request that the Project is in `"cmft"` mode, the workspace is still bound or the station still owns the sandbox, the role runs on CMFT (`workers_only` refuses the Router) and the agent belongs to the group; failure is HTTP 401 (bad or foreign-machine token) or 403. A token for a Swarm Task Request's own thread also signs `srq_id` and `thread_key` (`cft_req:<srq_id>`): the only authority for which request a CMFT `task_request.report` may publish (Comma's dispatch signs it; `StationMcp` checks it with the stored thread mapping). Threat for the signed ids: within a Session's unacknowledged inputs (several people's in a Router's continuous Session) a machine could otherwise pick another person's message to act with their credentials or send Task requests for them; the signed ids are the only authority for the acting person (a `_meta` id only narrows them), and a token signed before the claim existed binds no input. TTL 24 hours; revocation is the live check. The signed ids stay bound for the token's life: the Session acknowledging the input does not end them, so no call reads the Session's read position to decide. Not stored; queued retries never hold one.
- **CMFT Turn Usage (`cmft_turn_usages`)**: Why reuse is insufficient: stations run the model themselves, so no Salix provider response exists to meter; CFT needs raw per-turn counts for its own Token ROI rules. Identity: `(project_id, turn id)` (a re-sent report is stored and archived once; another Project's turn with the same id is its own row). Scope: one Project and one of its agents (Router or a Worker of its group); a report for another Project's agent is refused. Owner: `BridgeForTeams.Cmft.record_turn_usage/3`, `usage_summary/2` and `usage_totals/2` (merged into the overview token usage and the usage page by `BridgeForTeams.UsageReport`); each report is also archived at the external-runtime seam (`SalixAgent.AgentActor.SessionCommand.record_external_usage/3`, boundary `llm_response`, kind `external_usage`). Lifecycle: append-only, deleted with the Project.
- **Model usage by the hour (`salix_llm_usage_hours`, `salix_llm_usage_days`)**: a disposable projection, not an entity. The metered model calls stay in ClickHouse (`llm_call_events`), which cannot be read by Group within a bound; [SalixWeb.LLMUsageRollup](../../systems/apps/salix_web/lib/salix_web/llm_usage_rollup.ex) replaces one UTC day of every Comma for Teams Group at a time, priced at list prices, with each Session's Conversation and the person a call was for (the call's `requester`, else the Task's `ifc_requester`). [SalixStore.LLMUsage](../../systems/apps/salix_store/lib/salix_store/llm_usage.ex) owns both tables; a day is read again until a day after it ended, and days older than a year are deleted. The usage page reads it through [SalixWeb.LLMUsageReport](../../systems/apps/salix_web/lib/salix_web/llm_usage_report.ex) and [BridgeForTeams.UsageReport](../../systems/apps/bridge_for_teams_core/lib/bridge_for_teams/usage_report.ex).
- **CMFT Dispatch Retry (`CommaWeb.CmftDispatchWorker`, Oban queue `cmft_dispatch`)**: A frame no target took (offline, disconnected, timed out) waits here, one job per frame id, with exponential backoff up to 5 minutes for 40 attempts; each attempt re-resolves the Project and its targets with session affinity first. Each attempt first re-checks that the agent still runs on CMFT; an agent that no longer does, or a target that refuses the frame itself, cancels the job. Job args hold no credential.

