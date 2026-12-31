# Storage and search

Archival, sealing, import, and scheduling mechanics are owned and tested in `salix_im`, `salix_agent` (`SessionHistory`), and `salix_store`. This page keeps ownership, operator entry points, and external contracts.

## Durable facts and projections

- PostgreSQL owns Agent, Session, Conversation, Message, Participant, and provider receipt facts; S3 holds immutable attachments and sealed history bodies.
- Search and history indexes are rebuildable projections. Control metadata, credentials, billing grants, and execution state are never disposable because another store mirrors them. Rebuilds follow [release fences](release-operations.md).
- Interactive paths read bounded indexed pages and never rebuild a full history.

## Conversation bodies

The Conversation owner alone archives Message bodies. An S3 failure keeps hot bodies; archival never limits Message size. No automatic cleanup is promised for uncataloged objects left by an older owner.

## Internal Session history

The retained S3 Session prefix is `agents/{agent_id}/internal_runtime/sessions/{Crypto.hex(session_id)}/`.
`Crypto.hex` is the existing hash-addressing function, not a direct hexadecimal encoding of the Session ID.

Ordinary Session commits update PostgreSQL inputs, control, records, source progress, and due state in one transaction.
They do not write a hot S3 snapshot. Imported history retains its published segment locations and supported encoding.
Frozen JSONL ranges retain their original object key, byte offset, and length in the same PostgreSQL directory as ETF segments.
Readers use the recorded encoding. Import does not rewrite or convert these history bodies.
A reload captures control, inputs, hot records, context, and directory pages in one short REPEATABLE READ transaction.
S3 downloads follow that transaction and use its captured locations. They do not reconstruct a key from the current Session identity.
The reader restores cold records needed above `compacted_seq` and retained terminal-call references.
It restores named message fields through a fixed schema. Free metadata keys stay strings, and identity values keep their stored types.
PG record payloads use trusted ETF decoding, like Session snapshots. Kernel deltas supply these payloads through the owner encoder.
Record reads preserve ETF values and distinct atom and binary keys, even when the current VM has not loaded an older atom.
Control, context, queue inputs, and dedupe identities retain their existing safe decoding.
Archive shaping still converts map keys to strings recursively. Same-name atom and binary keys can merge there.
`compacted_seq` controls logical context release. `archived_through` identifies published body locations and does not remove uncompacted runtime context.
History pages merge each record once, even when the runtime context contains records from an archive.
Do not add writes to the old JSONL archive.
Use OTP zstd. Cross-OTP byte equality is not a durable protocol guarantee.

On the Agent's ring Pod, history search indexes canonical records in PostgreSQL, then transfers complete records to ClickHouse.
A bounded HTTP read must confirm the exact cold documents before hot document deletion.
Table-name substitution preserves literal document content.

Failed confirmation preserves hot documents. The `checked_at` field delays retries five seconds across Pods, including direct hints.
Canonical indexing and body archival continue independently. Oversized records remain hot without reporting a storage failure.
A record of more than 128 parts at the cold frontier stays hot, with every later record. `parked_cold_through` records that frontier, and discovery skips the Session until new records arrive.

New materialized user and runtime messages keep `accepted_input`: `{queue_id, kind, dedupe_key, payload}` from the canonical queue item.
This immutable value keeps the full accepted payload, including attachment, origin, billing, and reply-obligation metadata.
It is part of the Session record, not a separate ledger or authority for billing or reply state.
Flat message fields stay consumer projections. Model, handover, and public history views omit `accepted_input`, so it cannot bypass disclosure or attachment policy.
The sealing byte bound counts these bytes. Older records lack this value and cannot recover discarded metadata.

### Sealing and recovery

Deploy the reader that restores uncompacted cold context to all serving nodes before deploying this producer.
Record commits raise the archive target to committed `last_seq`. Logical handover remains independent.
The Agent's ring Pod discovers 256 pending records or a tail idle for 30 seconds, using `last_activity_at`.
Each discovery page returns at most 128 control rows and advances past rows that are still waiting.
An admitted hint also inspects at most 256 payload lengths against the existing 16 MiB segment line.
Continuous input drains through bounded visits, and idle tails close without a model call.
New cuts stop at 256 records or the first byte-line crossing, including an oversized record.
A matching landed segment retains its original boundary.

S3 create or adoption finishes outside the PostgreSQL transaction.
Publication locks the Agent and Session, then commits the directory, archive watermark, and cut's body deletion together.
It increments the SQL revision while preserving business storage identity, control, runtime epoch, accepted inputs, dedupe facts, and source progress.
An owner write with the same base storage identity lands above the watermark and reloads.
It clears a reached target and preserves a newer pending target. Later appends do not invalidate an immutable captured prefix.
An S3 failure or rejected SQL transaction keeps the cut unpublished and its PG bodies available.
An unknown commit result settles the same captured publication through its directory entries.

After the reader and producer rollouts complete, an operator can run `SalixAgent.SessionHistory.ArchiveEviction.run()` through release eval.
`run(agent_id: id)` limits an initial pass to one Agent. The runner starts database and object transports without Session Actors.
It scans PG metadata in keyset pages with four concurrent archive visits.
Revision-one materialized Sessions admit immediate transfer. Existing pending targets authorize continuation after a restart.
The pass raises missing or partial targets to committed `last_seq`. A later-revision Session transfers only its previously pending prefix immediately.
The normal worker receives its newly queued tail. A business change after capture returns the item to normal processing.
The pass also removes old, already-published duplicate bodies through the existing directory.
New publications need no separate cleanup phase. Per-item failures retain pending work while other Sessions continue.

A missing segment, bad encoding, noncontiguous sequence, or mismatched catalog returns `{:archive_incomplete, detail}`.
Transport failure returns `:archive_unreadable`.
Do not return an empty page or `:not_found` for unreadable committed history.
Page request counts are bounded, but transferred bytes depend on the selected segment sizes.

## Comma Task search

- `GET /v1/comma/groups/:group_id/conversations/search?q=...&limit=...` searches the exact authorized Group's Tasks (`agent_task` kinds only).
- `GET .../conversations/:conversation_id/search?q=...` lists one Task's matching Messages (`id`, `seq`) by `seq`.
- A one-codepoint query matches titles only. Unavailable or unsealed generations fail closed; queries never scan canonical S3. Freshness depends on worker capacity.

## Message-search publication

Visibility is checked after ranking and before any content returns. A query ranks at most 200 Messages, then per page:

1. Read canonical FINAL keys, write IDs, and deletion state.
2. Check current publication, source and file epochs, and no pending writes.
3. Recheck tenant, Group, installation, workspace, and channel relationship.
4. Read snippets only for the authorized page.

Only immutable keys belong in PREWHERE before FINAL; never filter tombstones early. Before rolling back to a writer without frozen `source_write_id`, stop new-search results.

### Slack search tools and index scheduling

- `im_api.slack.search`: deterministic keyword search over the local Slack message mirror (`query`, optional `count` or `limit` alias 1–50 default 30, `cursor`, `sort` `"timestamp"` only, `sort_dir` `"asc"`/`"desc"`). Conflicting `count` and `limit` values, unknown parameters, and unsupported modifiers fail with actionable errors; literal text containing `:` must be wrapped in double quotes.
- `im_api.slack.message_search` (default `mode="hybrid"`) and `im_api.slack.semantic_search` (default `mode="semantic"`): group-scoped relevance search over retained messages and processed media (`query`, optional `mode`, `count` or `limit` alias 1–20 default 10, `channel`, `workspace`, `sender`, `kind`, `oldest`, `latest`; paginate with `cursor` alone).
- Oban jobs in `slack_semantic.oban_jobs` survive releases. Live work dispatches before historical work; retries wait at most 5 minutes.

### Mail Task associations

`source_refs.comma_mail` stores connection, thread, message, and URL. One thread may have several Tasks; ambiguous lookups stay unknown, and no identity is inferred across reconnects.

## Browser Run settings and runtime resources

Saved browser storage belongs to `(tenant_id, group_id)` and is shared by its Router and Worker Tasks: signing in grants those Tasks account access, and Comma says so. Storage is AES-GCM sealed under a key derived from `compute_workload_credential_secret`; preserve that secret with the database (missing keys fail closed). Provider tokens, IDs, and CDP URLs never reach Comma.

To clear: **Clear shared logins** then **Clear and close** in an open browser, or **Settings > General > Shared browser logins**. Errors: `browser_storage_not_saved`, `browser_storage_partially_saved` (committed batches survive).

Agent actions: `navigate`, `click`, `fill`, `press`, `scroll`, `select`, `wait`, `dialog`; each returns a receipt (URL, title, snapshot). `browser.actions` runs up to 20 steps and stops at the first failure. A target must match exactly one visible element. `diff: true` returns a line diff of the snapshot.
`browser.request_control` pauses agent mutations. A user takeover holds a 10-second input lease renewed every 2 s; other viewers are read-only, and disconnect never resumes the agent. Input queues hold 32 commands. Tests: [Browser Run](testing.md#browser-run).
