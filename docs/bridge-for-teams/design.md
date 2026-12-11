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

## Triage collaboration

Triage batches input for its Worker (`VerifiedKernel.Proactive` checks recipient route, intake, double-freshness commit, and 3-attempt stale completion). The Worker owns research, context suggestions, and participation; `station_task.list` (`agent_private` read) lets it defer (`already_handled`) to active same-thread `still.fail` sessions or track blocked ones without leaking private chat text.
Use Router-authorized reads for other channels and linked threads before any decision, including silence.
A reply, preview, or promise does not prove correctness or resolution; correct consequential errors with reliable evidence and stay silent when a complete answer needs no addition.
Check useful next actions without auditing every exchange or duplicating owned investigations. Unaddressed messages default to silence unless verified workspace facts warrant a reply.
For silence, the Worker records `already_handled`, `no_useful_addition`, or `insufficient_evidence` as its `reason_code`; an unread material source is `insufficient_evidence`, and code records assessments without automatic retries.

After investigation, a help request for unresolved work must include an explicit `agent_owned` follow-up through `internal.triage.complete`.
Set and cite `follow_up_ref` to update an active follow-up. Identity, interval, and Schedule stay unchanged.
Reuse needs the same project, target, generation, and current source evidence. Invalid reuse creates nothing. Citations cannot merge goals.
Rechecks reuse their receipt's entry. Only independent goals use `follow_up_action=create`, with completion evidence and interval.
Recheck active incidents after one hour, later for access or human availability. No new evidence means no repeated public request.
Only source-confirmed completion or cancellation resolves a follow-up. An open issue alone does not authorize reminders.
`TriageProductRuntime.supersede_follow_ups/3` accepts operator-selected duplicates and current snapshots of at most 20 entries in one Project, Agent, and target.
It keeps payloads, the selected Schedule, and admitted work. Other entries become `superseded`, not resolved. Their old wakes admit no work.
Router stays silent. Do not restore Worker-return/Router-polish.

Group `triage_worker` owns Worker selection for intake and configuration.
Triage administrators with project-management permission select an available ordinary Worker in the same Swarm. That Worker can also do other tasks.
Empty selection pauses intake. Intake cannot create or replace Workers. Existing assignments keep their Worker.
Only Triage configures assignment. Agents shows the `Used by Triage` badge and links to Triage on archive confirmation.
Each change audits first (actor, request, previous Worker, revision), then confirms; stale forms fail instead of overwriting.
Selection freezes with input; accepted assignments and Tasks keep their Worker. Archived or unavailable Workers stop new intake (`triage_worker_unavailable`) with no automatic fallback.
Configuration filters at most 20 Agents per page and reads at most two runtime statuses (manual pagination, no polling).
Archiving the selected Worker requires current-revision confirmation, stops new intake, leaves existing Tasks running, and follows the ordinary Agent archive contract.
Ordinary intake runs a calibrated Stage-1 gate (`SalixIM.Ports.TriageIntakeGate`, `comma.triage-intake-gate.v1`) via `SalixAgent.Decide` (Jev, `settlement: "record"`): high-confidence ambient chatter settles as silence (no Task, no CMFT Router wake, no external write); anything actionable, below threshold, or unconfigured fails open to Worker assignment (`comma.triage-worker-assignment.v1`, or CMFT Router handoff on CMFT `full` swarms), which sends no reply or reaction and keeps no context.

Task creation rechecks current project, Router, Worker, and source authority.
The decision and Task target is the newest batch message in the source.
It skips a newer batch message only if the mirror marks it deleted. If all are deleted, the run is `skipped_source_deleted`.
Otherwise intake stops with `triage_source_target_unavailable`: no Worker, model request, or replacement target.
The event cutoff stays fixed. Freshness keeps timestamp and version for all frozen messages, including uncited ones.
For newly materialized ordinary domain-assigned intake, new messages do not stop Task creation. The Worker reads the current target thread before it decides.
Historical decisions, scheduled effects, and public results stop on unseen non-self messages after the cutoff.
Edits or deletions of frozen messages, incomplete reads, and authority changes stop intake and public effects.
Owner decision: receipts and the reader rewrite `Bearer <value>` in text and filenames to `[Bearer-credential withheld]` before hashing.
Spans with another credential, memory, and other credentials reject. ClickHouse rows and old receipts keep raw text.
Unmarked immutable obligations keep the strict cutoff and their stored source authority.

See [Conversation log consumption](../salix/conversation-owner-actor.md#conversation-log-consumption) for terminal Worker command escalation, retry, and recovery.

Batch details read at most two Tasks and 20 committed Messages each, with current administrator and project access checks.
Manual refresh replaces previews even on failure. Previews show the latest submitted Worker decision and silence classification.
Task metadata supplies unconfirmed-delivery warnings. Successful completion removes them.
Submission or completion proves neither source resolution nor public delivery.
New-input suppression does not prove replacement work. Verify the later Task's source reads and result separately.

Pre-Worker batch tests do not prove answer quality, delivery, continuation, duplicate ingress, restart, stale results, or provider failure.
Owner decision: drain releases pre-transport runs ([see](../../tla/salix/README.md)).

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
Slack group triage is off by default. Run `SalixIM.Release.slack_group_triage/3` on a serving node via `bin/comma rpc` + `IO.inspect(..., limit: :infinity)` (see `@doc`).
