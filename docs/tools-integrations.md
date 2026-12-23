# Tools and integrations

Authorization, OAuth ownership, interruption, provider-error, and delivery behavior are covered by the owning `salix_agent`, `salix_im`, and `comma_web` tests. This page keeps the external contracts.

## Admission and disclosure

- A tool call takes a Tenant slot (default 8 per node, 64 across Tenants) or waits; past 32 waiters per Tenant or 256 per node it fails `dependency_saturated`.
- Secrets never enter catalogs, logs, clients, or redirects. Tools are discoverable via `mcp.list`, `im.provider_apis_list`, or `help`; no hidden tools.
- Built-in skills in `resources/salix-system-files/skills/` sit below stored user skills ([miniskills](architecture/DOMAIN_CONCEPTS.md#miniskill-activation)).

## Plugin and remote authorization boundaries

Check the installed connection and scope at execution; listings and stale status grant no access. Agents never put tokens in commands, files, or arguments: `compute.exec`, `process.start`, `env.exec`, and `web.http_request` take `credential_env` references, filled after authorization and redacted from `env.exec` results (sandbox: `comma exec --credential`).

### Comma plugin authorization

| Provider | Authorization |
| --- | --- |
| GitHub, Linear (`read`, `write`), Notion, Slack | Salix OAuth; Notion also MCP OAuth |
| PostHog, Stripe, Tencent Docs, flomo, Pixso | MCP OAuth |
| [Fastmail](architecture/FASTMAIL.md) | MCP token |
| Dropbox, Canva, HubSpot | Composio (not personal sources) |
| [X](architecture/DOMAIN_CONCEPTS.md#x-plugin-credentials) | Own credentials |
| Other hosted services | Keys |

Gmail and Calendar are required for Routine sources; Drive is optional. A confirmed Composio account is pinned by its receipt; reconnect keeps it until the new grant completes. Native reauthorization has a 2-minute callback deadline. Removal disconnects declared native credentials.

## Capability request recovery

`CapabilityRequests` owns status, expiry (default 120 s after creation), and the winning result. Late completions never replace a terminal result, and recovery never re-executes the tool.

### Request cards

Agent requests record their Comma Conversation (`surface_kind` `conversation`; `surface_ref` names that Conversation and the person's message served).
Web, desktop, Android, and iOS show cards under the Agent's reply to that message.
Pending requests without replies go on the newest turn. Finished requests appear only for loaded turns.
A per-Conversation index limits reads to that Conversation's requests.
`GET /v1/comma/groups/:g/conversations/:c/requests` lists every pending one, then the newest finished ones, at most 100. `/events` streams a snapshot and then each change. `POST …/:id/decline` declines one.
Unreadable storage fails the read.
Only members who may read the Conversation see its cards. The projection omits the tenant, Session, Agent, and tool call.
For `oauth_authorization`, only the verified OAuth callback ends one as connected: the flow that started it, or another flow that connected the same provider and alias. Any install of its plugin ends a `plugin_install`.
A decline stores the ending before the Agent is told; delivery replays it. Clients show a pending request past its deadline as expired.

### Runtime failure notification

At most one fixed-text notice per waiting person, without provider errors or credentials; committed attempts never resend. `force_recover` reports `command_recorded`, `processing_observed`, or `blocked`; none is a delivery guarantee.

## IM providers

Salix owns provider connections, normalized Messages, Participants, and dispatch; provider threads never replace Salix identity. Feishu defaults to Markdown (`format: "text"` for literal text); native mentions need provider IDs.
Slack, Feishu, and Lark sends may carry a [question card](architecture/DOMAIN_CONCEPTS.md#im-question-cards). See [Slack command receipts](architecture/DOMAIN_CONCEPTS.md#slack-command-source-receipts), [Linear](architecture/DOMAIN_CONCEPTS.md#linear-agent-installation), [Feishu cloud documents](architecture/DOMAIN_CONCEPTS.md#feishu-cloud-documents), [Triage](bridge-for-teams/design.md), [voice](messaging-voice.md), and [QQ, Lark, WeCom bots](../systems/README.md#qq-bot).
`feishu.search_messages` reads a ClickHouse mirror scoped to the connect's tenant and app; hits can be `stale` or `incomplete`. History reads with `compact: true` return at most 30 metadata rows per page.
Slack `get_channel_history` (newest first) and `get_thread_replies` (oldest first) with `compact: true` return at most 30 metadata rows per page: `ts`, `has_files`, and when present `thread_ts`, `user`, `bot_id`, `subtype`, `reply_count`, `edited_ts`, `stale`; `has_more`, `next_cursor` and `incomplete` stay. Mirror history and replies omit deleted messages and do not return deletion events.

## Agent browser use

[Browser settings, control, and recovery](storage-search.md#browser-run-settings-and-runtime-resources).

## HTTP JSON API requests

`web.http_request` sends one request to a public HTTP JSON API. It refuses loopback, private, link-local, and special addresses and pins the checked address. No redirects or retries; non-2xx is a result. `max_response_bytes` is 256..262144 (default 262144); a cut body returns `truncated: true`. [Outbound SSH](architecture/DOMAIN_CONCEPTS.md#outbound-ssh-session).

## Mini-app build tools and backends

Router-only `internal.apps.*` (`create`, `list`, `get`, `publish`, `update`, `rollback`, `disable`, `enable`, `delete`, `link.*`, `grants.set`, `secrets.*`, `install`, `uninstall`, `remix`, `report`) act for the current Workspace Router; guests never get them, and `create` is not idempotent. App URL: `<web origin>/#/apps/<workspace_id>/<app_id>/run`.
`internal.task.create` takes `mini_app {app_id}` only with `runs_on {kind: sandbox}` (refusals: `mini_app_requires_sandbox`, `mini_app_repo_mismatch`, `mini_app_not_found`, `mini_apps_unavailable`). The station offers `app_deploy` and `app_logs` (last 15 min, at most 200 lines) only to that Task's sessions ([tools](../systems/station/src/tools/apps.ts)).
Backends run in Cloudflare Workers for Platforms through the [dispatch Worker](../systems/cloudflare/miniapp-dispatch/README.md), which has no public route and answers `404` unless the `salix-vm-gateway` HMAC headers and replay guard verify. Limits: 50 ms CPU, 50 subrequests, 1 MiB request, 5 MiB response, https egress only to manifest hosts, 600 requests per app per minute per location.

## Source-bound replies and explicit completion

A standalone `im_api.internal.send_message` does not end the activation; never repeat a successful send. A reply inside `end_turn` (`outcome: "done"` or `"blocked"`) settles only after send success; a failed send leaves the turn open. Delivery is not exactly-once: an external success followed by a crash stays ambiguous and is never retried blindly.

### Ownership and failure

Every person's reply target, and a pending Slack Task card, fences the ACK until it has an outcome ([Activation sources](agent-runtime.md#activation-sources)). Private diagnostics stay model-only; users see only `public_summary`. Lasting failures return a stable `error_class` or `code`.

#### Reply routing and Task sources

`slack.leave_thread` blocks Router continuation and message sends for 30 days, including `end_turn.reply`.
Only a human @-mention restores participation before delivery. App replies, history, and outbound sends cannot cancel the leave.

A person can hand a Slack thread that the Router continues to another app. Their message that addresses only that app's user records a pending handoff.
That app's next post in the thread that does not @-mention the Router confirms it, whatever the post contains and whomever it addresses.
From that post on, for the rest of the Router's participation period (at most 30 days), unmentioned replies do not continue the Router and do not enter group triage. The Router can still send.
A person's own reply never confirms a handoff. A human @-mention of the Router, or a later reply by the Router, ends a pending handoff.
After the confirmation, only a later human @-mention restores participation. Another app's @-mention still reaches the Router and restores nothing.
On a triage-provisioned Slack connect, another workspace app's direct `@self` mention (top-level or in a thread the Router has not joined) also reaches the Router as ordinary `app_authored` input without command authority. It never claims `:legacy` or rewrites an existing ambient owner, neither starts nor restores thread participation, and stays ignored on a left thread.
Slack message times strictly order the pending address, the Router's replies, the confirmation, and the restoring @-mention. A late or repeated callback cannot undo a newer transition.
`slack.leave_thread` ends a pending handoff and keeps the newest Slack time recorded before it, such as the time of the goodbye reply. It sets no time of its own: a leave with no timed message before it has no such bound.
If the participation record cannot be read, a Router callback fails and Slack retries it. Group triage observation is best effort and stores nothing for that thread.

- `im_api.slack.reply_message` requires `channel`, `text`, and `thread_ts`. Use the source root (the message timestamp for a new channel message), never an unrelated thread.
- `im_api.slack.post_channel_message` starts an explicitly requested topic and rejects `thread_ts`. It cannot replace an unresolved reply destination.

`slack.post_message` stays product-only. Agent sends keep the renderer and provider access controls.

Task creation stores the selected trusted Slack/Feishu/Lark source in runtime-owned `source_refs.task_reply_source`.
As for cards, an answered person followed by a non-person source, or an `own_work` Task, selects none.
Conversation updates cannot replace or remove it. Every delivered Task message shows the model its coordinates.
It grants no execution authority. Workers report through Tasks. Scheduled delivery restrictions stay unchanged.
Tasks without it cannot infer a source from the current turn.

Existing Task execution grants retain their exact destination and installation.
The runtime maps historical Slack operation names in grants to reply or channel operations. New grants use current names.
