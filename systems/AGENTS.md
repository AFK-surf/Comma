# Systems agent instructions

These rules apply to `systems/`, releases, rollouts, migrations, and providers. The root `AGENTS.md` also applies.

Never expand the determinism baseline or clock rule exemptions.

## Salix

For Salix conversations, participants, messages, or delivery, use [`../docs/README.md`](../docs/README.md) to find the contract.
Mutate only through `ConversationServer -> ConversationActor`.
Participant mutation is separate from message append. Participants are delivery targets, not senders.
Never persist the in-memory `participant_count` aggregate.

For a modeled protocol, follow [`../tla/AGENTS.md`](../tla/AGENTS.md). Salix properties and code mapping: [`../tla/salix/README.md`](../tla/salix/README.md).

## Release convergence and migrations

Rollouts and provider migrations may interrupt service between phases. Preserve central product facts and persistent user data (Group disks: [Cloud VM data policy](#cloud-vm-data-policy)).
After cutover, restore service within the documented release or provider budget, or return a bounded, actionable error for a failed dependency.
Do not add a rolling-window reader, dual write, fallback, adapter, shadow state, or extra rollout only for intermediate availability.
Transform durable facts once, rebuild only owner-approved disposable state, or fail closed until the completed release reconciles the path.

Graceful rolling updates are the default. Staging scale-to-zero or deployment-wide shutdown requires a human issue comment under the [policy](../docs/release-operations.md#rollout-policy-and-human-shutdown-approval).
The issue title and body must say `HUMAN APPROVAL REQUIRED - AGENTS MUST NOT APPROVE`.
Agents must never approve, impersonate a human approver, or bypass this through direct cluster commands. Mixed-version unavailability alone is no reason for shutdown.

An incompatible schema cutover may use the existing `exclusive` release mode only with that human approval.
The changed release contract must name the surviving durable facts, the exact disposable scope,
the post-cutover convergence condition and budget, and whether recovery is pre-cutover rollback or post-cutover forward repair.
Do not add compatibility state only to make an old binary a post-cutover rollback target.
Backups and restore evidence are required only for durable data the cutover can alter, not for an owner-approved rebuild of disposable projections.

Resolve destructive scope with a bounded read before execution. Never infer that a cache, VM disk, workload volume, credential store, or projection is disposable. The owning product decision must name it.
Preserve unrelated data, use only approved mainline artifacts, and report required re-enrollment or reauthentication in the convergence result.

## Database indexes and migrations

`Comma.ReleaseMigrationLint` checks new migrations in `release_manifest_v2_test.exs`.
Before retrying a concurrent index build, drop any invalid index of the same name.
Keep predicates indexable. Production PostgreSQL 17 has 2 vCPUs and builds GIN indexes without parallel workers.
Compare production row counts and fan-out with an `EXPLAIN (ANALYZE, BUFFERS)` run at that scale.
Follow [release operations](../docs/release-operations.md#long-running-concurrent-index-steps) for recovery.
Waive a rule only with `# migration-lint:allow(<rule>): <reason>` in the migration file.

## Cloud VM data policy

Cloudflare Group VMs are volatile Agent execution environments. Their disks, local repositories, dependencies, harness state, native history, credentials, and output not yet in Salix are disposable.
Archive and restore are best effort: restore from available archives through the existing bounded recovery path. If it fails, reset the exact VM and rebuild or reinstall local state. Do not add a local-file preservation gate or repeat failed recovery to delay a reset.
Their loss needs no further human approval and does not block a release.
A destructive reset must not restore old pending execution as current work. Report any required login or interrupted work.
Salix-owned Sessions, Messages, accepted queues, credentials, and execution records keep their own storage and ownership rules.
A discarded VM does not prove that an input was never sent or that an external side effect failed.
Fence old commands and confirm the exact target stopped before you replace it.
This policy does not apply to user Devices or persistent Agent VMM Hosts.

## Runtime, providers, and tests

- Separate manager connectivity, command authority, and child process lifetime.
  Manager loss, upgrade, or an older version alone does not authorize stopping independent children or invalidating their durable identity.
  Reject unsupported operations locally. Keep explicit revocation and stale-target fencing, without turning them into unrelated health gates.
- Bound requests, pages, concurrency, and recovery work, not total workload or appliance count. Existing constants and TLA bounds are not product capacity decisions.
  Appliance resource budgets are shared, not per-appliance CPU/memory reservations or fixed percentage partitions.
- A file-descriptor identity check may protect one operation from path replacement. Do not promote inode, ctime, transport epoch,
  or executable version to durable business identity without a concrete failure, owner, and behavior-changing consumer.
- Billing catalogs use stable product-owned plan/package keys and provider lookup keys. Provider ids such as Stripe `price_*`/`cus_*` are synchronized mappings, not product identity.
- Never sync providers from migrations. Migrations may seed local catalogs. Explicit release/ops tasks converge external objects with dry-run, retries, and drift failure.
- Remove property tests fully covered by Lean only after you identify the executable theorem and confirm the same property and input domain.
  An abstract or similarly named theorem is insufficient. Keep codec, FFI, host-fact resolution, compaction, transport, and other runtime tests outside that proof boundary.

## Agent event archive

Attempt encrypted archival at each owning I/O seam, even when the archive is disabled: inbound delivery, provider request and response, tool dispatch and settlement, and visible reply.
Never add a path that discards an item without consuming its `seq`.
Pass provider identity explicitly so tenant purge and completeness queries can identify the session.
Seal payloads before queuing. Keep header fields bounded and credential-free.
Archiving never raises, exits, blocks the loop, or changes a business result. Test identity, settlement, and failure behavior through the owning seam.
Reserve a sequence position before a producer may die. Only gaps between landed items are detectable; never claim the archive reports every drop. See [archive behavior](../docs/observability.md#encrypted-agent-event-archive).

## Platform telemetry

Telemetry holds aggregate facts with no content. It does not replace the archive, and a metric never carries archive content.
Follow [`apps/systems_observability/GUIDE.md`](apps/systems_observability/GUIDE.md) and the shared bounds in [`../docs/observability.md`](../docs/observability.md).

Metric labels and trace attributes must be finite and normalized.
Never include tenant, org, user, agent, session, request, trace, or VM identifiers. Never include raw paths, URLs, queries, commands,
prompts, completions, tool arguments or results, secrets, or exception text.
Keep `workload`, `component`, and `surface` as independent facts.
