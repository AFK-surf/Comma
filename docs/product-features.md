# Product feature map

User-visible behavior is tested in `clients/e2e`, `clients/packages/app`, and the owning server apps. This page keeps cross-client contracts and limits.

## Chat and Tasks

Conversation and Task facts live on the server; drafts, suggestions, previews, and Task cards are client projections. A stale preview or send result never affects another Conversation or account. Durable rules: [Conversations](salix/conversation-owner-actor.md), [Tasks](salix/tasks-background-execution.md).
Full chat offers at most four follow-ups of ≤ 12 graphemes (longer ones are dropped); Tab accepts the placeholder without sending.

## Files and navigation

- Attachments stream at any size; playback and downloads use [media URLs](identity-security.md#attachment-media-urls). Text previews read the first 256 KB.
- Preview annotations live in window sessionStorage: 100 notes, 4,000 characters each; a send above 16,000 characters becomes a text file.
- Paths grant no disclosure or provider access. Drive lookups stay bounded.
- Drive System Files show the Router's `/memory`, `/imports`, `/Comma`, skills, and instructions; only `memory.write` paths and the instructions are editable. Instructions set `router_system_prompt` (also Settings › General › System prompt); clearing is refused while the shared `system_prompt` would take over.

## Models and settings

Router and Worker selectors are independent; a new Workspace has no Worker. The Router name is 1–40 characters. Creating a custom model selects nothing. A provider failure leaves manual entry and an error, never a silent funded fallback ([Billing and models](billing-models.md)).

Agent `web.search` defaults to Exa in all environments.
Set `SALIX_WEB_SEARCH_PROVIDER=vertex_grounding` for Google Search through Vertex AI or `exa` for Exa.
Use `provider` to select `"google"` or `"exa"` for one search.
Only Exa accepts `type`, `include_text` and `max_age_hours`.
Each request uses one provider. Proactive watches, Proactive research and iMessage group replies use Exa.
Mini Apps use Exa and reject other providers before they send the query.

## Collaboration products

Comma Workspaces and BFT Projects apply their own membership and product access checks.
A hidden menu is not authorization.
Group triage watches admin-selected Slack, Feishu, Lark, and Telegram chats through `SalixIM.GroupTriage` and decides whether to stay silent, investigate, or wake the Router.
Personal meeting preparation separates shared public research from each recipient's private context.
The BFT daily brief sets no token budget: one model call writes the team brief each day, and one writes each member's; each run records its tokens.
The team brief is written from the human messages since the last one in the bot's public channels, and the brief before it: the bottom line, then at most three things the team must know today, each with state and owner. An admin picks the public channel it is posted to (none: not posted) and the time, 10:20 by default, on workdays where most members are; it names people only where it matters, and only if the organization shows names (pings 3 people at most).
Each member's brief is written from their messages since their last brief and their main channels' talk, the team brief, and their last brief: the main line in one sentence, a section per topic, then what needs them, what moved, related work, and what to skip.
A thread that continued comes with its first message as context.
A link in it is a cited message or a URL from the messages; other links are removed, and keys and tokens of known formats keep only their prefix.
Briefs read the bot's public channels; a member may let their own brief read their direct messages with a read-only Slack grant (never stored).
In Slack, a member can ask the Swarm's bot to move or refocus their own brief, and an owner or admin the team brief (`daily_brief.*`, the requester from the signed message).
Briefs go out on workdays: Monday to Friday, without the days off and with the make-up workdays an admin sets; the first brief after days off covers them, up to 12 days back. A brief the model cannot write is not sent; a passing failure is tried again in about an hour.
See [Bridge For Teams](bridge-for-teams/design.md) and [Meetings](meetings-calendar.md).

## Mini-apps

The Router calls `internal.apps.create`; the [owner](../systems/apps/comma_core/lib/comma/mini_apps.ex) creates a private `comma-app-<slug>` repository from `AFK-surf/comma-app-template` (mirrored from `resources/mini-app-template` on `main`). Without GitHub: `github_not_connected`. Builds run as sandbox Coding Tasks under the Workspace sandbox limit; `app_deploy` creates a preview Version ([tools](tools-integrations.md#mini-app-build-tools-and-backends)).
Publish merges the card's Version and sets it live; a different PR head is refused ("Deploy the latest changes first"). Rollback changes only the live Version.
- Visibility: `private`, `workspace`, or `link` (`https://app.comma.surf/a/<token>`). Guests reach only their link app's routes and cannot list, create, install, or remix.
- Grants per call: `tasks.create`, `files.pick`, `links.open`, `camera`, `clipboard.read`; no grant: `chat.draft`, `clipboard.write`, `screen.wake`, `fullscreen`, `share`, `haptics` ([devices](../resources/mini-app-template/README.md#device-capabilities)). Acting as the user needs a click in Comma's UI.
- `comma.ai.decide` ([contract](../resources/mini-app-template/README.md#decision-model)): 1–8 questions, 12 KiB. `comma.web.search`: 1–2,000 characters, ≤ 5 results of ≤ 1,200 characters, 15 s. Errors `rate_limited`, `unavailable`; guests get `signup_required`.
- Storage: `device` 1 MiB (32 KiB per value), `user` 10 MiB, `app` 100 MiB; values ≤ 1 MiB. Bundle ≤ 25 MiB and 2,000 files (`index.html` ≤ 8 MiB); backend ≤ 3 MiB compressed.
- Billing: hosting is free (owner decision, 2026-10-24); `ai.chat` and `ai.decide` bill the viewer's Workspace. An owner billing refusal pauses the whole app (`app_paused`) without deleting anything.
- Takedown: audited `disable_mini_app` stops reads and backends at once. Reports log `mini_app_report`.

## Inbound API

`POST /v1/agent-groups/{group_id}/router/post-message` with one of that Group's inbound API keys posts one message (`provider=api`) and returns a queue receipt, no reply channel. Keys come from the Comma app, Salix dashboard, tenant runtime API, or the Router's `inbound_api` tools (not BFT); plaintext is shown once. A key acts with its creator's authority; Router-minted keys hold no membership. Owner: `Salix.App.RouterInbox`. [Voice keys](messaging-voice.md#voice-agent-api-keys) are separate.

## Routine generation

### Ownership and execution

Publication rechecks account access and locks the profile and run. It checks
terminal state, the original deadline, generation, source revision, and the
collected link evidence. Late or superseded results cannot replace snapshots.
Settlement clears source evidence but retains generation counts.
See [Routine job queues](observability.md#routine-job-queues).

A provider error fails the run and keeps its valid snapshot. Invalid content is not repaired.
Crashes can retry unfinished work within its deadline. Calls and billing are not exactly-once.

Workspace ownership and membership authorize reads and publication.
Rechecks reject queued work after revocation with `workspace_unavailable`.

### Capacity and terminal outcomes

Source collection can use at most 32 calls per node. Dependency admission also applies.
Source discovery stays on `comma_external`. No model wait holds a database transaction.
Reads load one member projection and enqueue source and schedule reconciliation with five-minute uniqueness per worker and profile.
Member snapshots check consent and OAuth bindings before display, without probing revocation.
Account consent follows [Comma plugin authorization](tools-integrations.md#comma-plugin-authorization).
Empty member candidates skip model configuration and execution.

See [member source reads](architecture/DOMAIN_CONCEPTS.md#6-files-and-proactive-work) for member candidate sources and per-provider bounds.

### Data cutover and recovery

Release migration `comma-20260912000001` requires `exclusive` mode. No mixed-version generation path exists.
It preserves profiles, source selections, OAuth connections, snapshots, runs, schedule IDs,
occurrence anchors, renderer identities, and journals. It deletes no product data.
The reconciliation worker converts only the exact schedule its profile owns. An ownership mismatch fails without change.
Old renderer Agents are archived through their lifecycle owner. Their identity and session journals remain.
An unresolved reconciliation is a release verification failure, not permission for unlimited retries.

After the migration commits, repair forward from approved mainline artifacts.
Do not run an old Agent writer against converted schedules or restore older application code.
See the [rollout checklist](release-operations.md).

### Verification

Real OAuth authorization, model latency, and Electron protocol callbacks require
separate environment checks. Local fixtures do not establish production success.
Evaluate semantic quality on real accounts.
Do not record source content, access tokens, or model keys in test reports.

## Create a Shell workload

`shell.default`: public Internet (private and metadata addresses blocked), 2048 PIDs, 16 GiB disk, non-root user with read-only root; install packages under `/workspace`. Forms accept no arbitrary image or command. A disconnected enrolled Host returns `node_offline`. Existing Workloads keep their spec on reconnect.

## Compute Node settings and initialization

**Devices** lists local Compute and Workspace Workloads. One short-lived ticket authorizes a Registration; Salix creates one Shell per Registration on first connection and never recreates it on reads.
- Data is erased only by explicit confirmed clearing, never by failures, version mismatch, or unreadable state. **Force wipe & reinstall** is offered after a rejected or unknown reset; Main isolates damaged `comma.json` as `comma.unreadable.json`.
- Only exact Host disposal receipts prove **Deleted**; missing rows, 403, and 404 do not. Unknown work never replays as new work.
- Seven days without authenticated Host contact rejects the credential; current permission plus original-root proof recovers the same Registration. BFT keeps one live Host per Project. [Authorization](architecture/DOMAIN_CONCEPTS.md#7-devices-and-compute).
