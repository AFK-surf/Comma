# Bridge For Teams

Command handling, manifest sync, and Triage admission are tested in `bridge_for_teams_core`, `salix_im`, and `tla/salix`. This page keeps product boundaries, admin procedures, and provider setup.

## Product boundary

BFT owns users, organizations, Projects (one Salix Group each), membership, setup, and navigation; Salix owns execution identity, Conversations, Participants, devices, and dispatch. Web and CLI share the product API; dashboard projections carry no runtime authority.

## Slack Task commands

`/newgpttask <text>` and `/newclaudetask <text>` submit `Create a task using a Codex|Claude worker. Task content: <text>` to the Group's Router. `POST /v1/im/slack/commands` verifies signature, App, and workspace, then one `conversations.info` check (channel membership or bot DM; 2.5 s total). Inaccessible or archived channels get private guidance. The trigger ID deduplicates.

### Admin-managed aliases

Salix Admin › Slack commands manages per-App aliases (name, description, usage hint, literal prefix, enabled). Templates never update Apps or cross tenants; rebinding resets aliases. Slack allows 50 commands per App.
- Saving merges and syncs the manifest, adds the commands scope when needed, never removes scopes, and adopts only commands pointing at this deployment's callback URL.
- Enter a configuration refresh token (never a bot token) in the write-only form; it is sealed per tenant and profile. If Slack consumed a rotated token that failed to persist, replace it.
- Outcomes: before update (nothing sent), known rejection, unknown or unverified (Slack may have applied it, including [internal and fatal errors](https://docs.slack.dev/reference/methods/apps.manifest.update/)). Reload and retry pending or failed attempts.
- Never edit the manifest concurrently in Slack: the Manifest API overwrites unconditionally. Duplicate names in a workspace route to the most recently installed App. Remove aliases and confirm sync before retiring a Connect; deletion does not uninstall the App.

## Group triage

Group triage serves Slack, Feishu, Lark, and Telegram through `SalixIM.GroupTriage` (`SalixIM.GroupTriage.Slack` for Slack, `SalixIM.GroupTriage.LarkSuite` for Feishu/Lark, `SalixIM.GroupTriage.Telegram` for Telegram). The older Slack-only triage engine, its Worker selection, and its `triage_follow_up` schedules are retired; see [DOMAIN_CONCEPTS.md](../architecture/DOMAIN_CONCEPTS.md) for the unified group-triage contract.

See [Conversation log consumption](../salix/conversation-owner-actor.md#conversation-log-consumption) for terminal Worker command escalation, retry, and recovery.

## Slack history and search

A historical channel projection never authorizes a current read after installation or membership changes; patrol suspends cursors whose authority the provider rejects and never rejoins channels. Onboarding progress shows the real durable stage, never "imported" for an accepted request. Status requests never scan all threads. See [Storage and search](../storage-search.md).

## Daily brief

`BridgeForTeams.DailyBrief` owns settings, members, aliases, and runs (`team_brief`/`personal_brief`).
Each org picks one Slack, Feishu, or Lark bot (`provider`, `connect_id`); members link per provider by email.
Briefs read public unshared Slack channels or internal public Feishu/Lark groups in the Salix mirror (up to 10 minutes ago), storing no message text.
Slack members may enable DMs (`DailyBrief.DirectMessages`, `SlackScopes.daily_brief_user/0`; revocation disables it; brief DMs read replies only, search adds shared-channel messages; Feishu/Lark read none).
Team briefs run daily per Swarm. Personal briefs read mentions, aliases (1-char non-ASCII aliases require non-letter boundaries), own messages/threads, bot notes naming the member, top-6 14-day channels (`DailyBrief.Focus`, ignoring short casual chatter in window auto-focus), and cross-team Jev recall scoped by `role`/`duty`/`exclusion` aliases (seeded from Slack `profile.title`, editable via `daily_brief.set_profile`).
Open items carry 7 days; done items stay closed 7 days; named and member PRs come from GitHub.
Personal briefs send workdays after `deliver_at` (manual sends keep schedule); team briefs post once at `team_post_at`. Connected `still.fail` stops appear in scheduled daily briefs and Swarm Monoid only, never real-time per-stop DMs.
A transient error or a lost Pod is retried that day after an hour; unwritable briefs skip. Retention prunes runs (≤ 90 days); admin shows counts/states/errors only.

## Feishu

Dashboard SSO and bot routing are separate setups ([Identity and security](../identity-security.md)). Each department bot connects to one Agent Swarm; selecting Feishu SSO replaces the org's other SSO provider. Never paste app secrets into support threads or screenshots.
External chats need the app's External Sharing; Lark still refuses history reads there (230027), so the bot uses its local index or reads as a member (`account`).
The org's `feishu` OAuth app uses the redirect URL the dialog shows and the scopes of `BridgeForTeams.FeishuScopes.sign_in_user_scopes/0`. Search tools (`feishu.search_docs`, `feishu.list_drive_files`, `feishu.search_meetings`, `feishu.get_meeting`, `feishu.get_note`) run as the app, then each signed-in account, unless `account` names one; a unified note's transcript is given only to a person.

## Runner and devices

The runner installs and maintains the Agent VMM Host and starts no Connectors; a Project's devices are the stations of its Group. Without a runner, add a Linux arm64 server or Apple-silicon Mac in Devices › Compute environments ([Compute and devices](../compute-devices.md)). Runner recovery uses only `bft-runner-service-executor` at its root-owned path, which accepts no label, plist, path, environment, or identity.

## Model settings

An Agent follows its role's platform model unless it has a choice. An empty allowed list allows every served model; models no account serves cannot be newly allowed. `allow_paid` runs on a subscription first, then a key; `pay_per_use_fallback` prefers pay-per-use where both serve. New Routers and Workers copy the org default. Only org tenant Profiles serve catalog models, except a [platform Router](../billing-models.md) (darksky@cue.surf, 2026-11-12).

## Operations

Diagnose product admission, then execution, then provider delivery, using the encrypted archive ([Observability](../observability.md), [Release operations](../release-operations.md)). Compute node: `bft compute-node status --json`; the Host's `agent-vmm` contract covers inspect, diagnose, logs, operations, VM actions, repair, update, and cleanup. Local VMM health proves no heartbeat, admission, or completed work.
VM start and stop use one stable request ID; an untyped transport failure is unknown, so retry only that ID; an interrupted result needs a VM inspection first. A daemon install returns `agent_vmm_administrator_update_required` and the runner never runs `sudo`. After update, recovery moves forward; the old binary is not a rollback target.
Group triage serves Slack, Feishu, Lark and Telegram unconditionally through `SalixIM.GroupTriage`.
