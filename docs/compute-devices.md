# Compute and devices

Dispatch fences, reconnect, and recovery are tested in `salix_agent`, `salix_store`, `systems/connector`, and the VMM gateway. This page keeps ownership, operator entry points, and user-visible limits.

## Ownership

Products own setup and member access; Salix owns devices, runtimes, and dispatch. Machine credentials are Group-scoped. VMM Host and user Device disk disposal needs owner approval.

## Execution environments

Tasks run on a Station on user or Group hardware (a computer or VMM Station) or a managed [sandbox](#coding-sandboxes). Durable data lives in Salix, VFS, Drive, and pushed branches; a sandbox disk is a cache. Cloudflare Cloud VMs retire by owner decision.

## Identity

`connector_id` identifies an installation, `connector_run_id` a run, `environment_id` the command target, `device_runtime_id` a runtime; BFT `runner_id` is enrollment only. Aliases never select targets. External Sessions are retired and read-only ([Retired Sessions](architecture/DOMAIN_CONCEPTS.md#retired-sessions)).

## Installation and Runner

First Station registration expires after 15 minutes; revocation persists. The requesting member owns the Device (`owner_user_id`). Manager loss or upgrade never stops independent workloads. Desktop stations read Workspace profiles via `station_profiles` and skip local CLI login scans; managed workloads never read local logins. [Station](architecture/DOMAIN_CONCEPTS.md#station).

## Compute and VMM

A ready Group VM archives after `idle_archive_ms` (5 minutes) idle. Storage-headroom failures pause preparation; freeing space does not retry by itself. Discovery reports observed state, not current availability. Cleanup and renewal: [settings](product-features.md#compute-node-settings-and-initialization).

### Linux Compute Host installation

Copy the command from Settings > Devices or BFT Project Compute. Needs Linux arm64, sudo, systemd, and KVM. The Host saves its credential before one claim consumes the 15-minute ticket; a lost reply repeats the same claim.

## Automatic Station placement

Order: [agent runtime](agent-runtime.md#where-a-task-runs). Physical logins need owner opt-in. Choosing one of several computers needs the person's word; ask when uncertain.

## Cloud VM data policy

Cloudflare Group VM disks are disposable; bounded recovery failure resets the exact VM without approval and blocks no release (also [systems/AGENTS.md](../systems/AGENTS.md#cloud-vm-data-policy)). Never replay unknown effects or restore old pending work after reset; use Workload owner operations, never direct database edits.
What survives a wake is the archived `/workspace` tree: the station data `/workspace/.comma/station`, home `/workspace/.salix/sprite-home` (`/home/sprite`), `HOME` `/home/sprite/.local/share/salix/connector-home`, and `pip install --user` or `npm install --global --prefix /home/sprite/.local`. Excluded: live database files, `run/`, caches (`.cache`, `.npm/_cacache`, `.codex/tmp`), links out of `/workspace`, and anything outside it (e.g. `/usr/local`). A VM with no archive starts empty and keeps `container_loss`.

## Coding sandboxes

`runs_on {kind: sandbox}` uses a managed L4ES machine ([contract](architecture/DOMAIN_CONCEPTS.md#coding-sandboxes); owner `SalixWeb.CodingSandboxes`). A writable member's Tasks share one machine per Group; collaboration Tasks, Tasks with `account_id`, and a second Task on the same branch are isolated. Coding Tasks add `repo {owner, name, base_ref?, branch?}`.
- Limit: `SALIX_L4ES_MAX_SANDBOXES` or the Workspace override (default 5) live Workloads.
- Idle: 3 minutes in review, 2 hours active. Failures post a `sandbox_notice` without waking the Router. Idle shutdown keeps Git work on disk.
- Keepalive: `internal.task.keepalive` leases 1–30 days. Managers grant in Task details; org owners and admins release in Settings or with `bft org sandboxes list|release` and `bft swarms tasks keepalive status|set|release`.
- GitHub: L4ES holds the token; a coding Task gets write access only to its repository and branch.
- Suspension stops runs and keeps disks; retirement deletes disks. Billing: [sandbox starts](billing-models.md#sandbox-starts). Tools: [station tool calls](agent-runtime.md#tool-calls-from-a-tasks-station).
- L4ES may evict stopped disks: member sandboxes mount 20 GiB JuiceFS at `/persist` (keep SQLite local, copy snapshots). `SALIX_L4ES_PERSIST_BYPASS=true` uses a separate sandbox; `SALIX_L4ES_PERSIST_VOLUMES_ENABLED=false` without a volume service.

API: `/v1/comma/workspaces/:id/coding`. Deployment: [L4ES sandboxes](../systems/DEPLOYMENT.md#l4es-sandboxes).

## Managed runtime credential binding

Codex and Claude OAuth, and Claude or pi API keys, bind to a Device runtime or Workload.
- BFT: `GET/PUT/DELETE /dashboard/orgs/:org/projects/:project/workloads/:id/managed-auth` (devices: `devices/:device_id/runtimes/:runtime_id`); reads need project access, writes org admin and project write; `no-store`.
- Salix: tenant-key `/v1/runtime/groups/:group_id/environments/:id/runtimes/:device_runtime_id/managed-auth`; no Group or Connector-token access.
Keys never enter auth files, public views, argv, durable queues, or logs. Delivery is HPKE (P-256, HKDF-SHA256, AES-128-GCM) bound to tenant, Workload, generation, and epoch; it protects relays, not a compromised runtime. Deletion waits for the exact revoked-revision ACK.

## Host reconnect and Runtime recovery

Registration and RuntimeInstance epochs fence routes and execution. Unknown outcomes keep their target and accepted input and never replay. Missing or contradictory inventory fails closed. VMM migrations preserve identity, credentials, volumes, and receipts ([cutover rules](../systems/connector/README.md)).

## Mac apps on a member's Mac

The `mac-apps` plugin binds MCP `mac` to one member's Mac ([plugin](architecture/DOMAIN_CONCEPTS.md#mac-apps-plugin)); each app starts off. No device port, URL, or token reaches Salix.
- A `client:` binding runs only when the turn's requester owns the device; a Worker counts as that person only for the first command of a Task the person's message created. `mcp_manager` cannot create such bindings, and only Comma's own definition may use `comma-client`.
- Missing permission returns `permission_required` and never prompts. Comma never reads Messages history (it would need Full Disk Access shared with every station command).
- Offline returns `device_offline`; nothing queues or replays; a timed-out write has an unknown outcome. Recurring event changes need `occurrence_start`.
