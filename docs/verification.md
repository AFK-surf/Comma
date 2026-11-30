# Verification

Proof sources, commands, queries, handover theorems: [kernel README](../systems/native/verified_kernel/README.md).

## Session reduction

Session proofs cover append-only transitions, terminal/blocked-ACK preservation, and handover under stated hypotheses.
See the [Session proof sources](../systems/native/verified_kernel/proofs/VerifiedKernelProofs/Session/).
S3 commits, codecs, and scheduling are outside these proofs. Keep their boundary regressions.

### Accepted work and durable confirmation

Accepted work is durable Session input, not Task completion or reply delivery.
Its identity and payload must stay queued, represented by a Session record, or retained in sealed storage.
A queue ACK confirms materialization. It does not discharge a business or reply obligation.
The proof does not use the dedupe ledger as a substitute for the work.

Delivery admits input records, birth metadata, `context` facts, and supported workspace operations.
Owner controls and unknown types fail closed before effects. `inputIdentitiesDistinct` checks every batch identity writer.
The host repairs UTF-8 before admission. Proofs use this canonical input.
Rejection returns `invalid_delivery_events` without reserving the source ID.
Full refinement is open in [#1799](https://github.com/AFK-surf/Comma/issues/1799).

Archive proofs connect published catalog entries, pending writes, and fenced CAS to physical input facts.
Semantic codecs ignore map order but keep field presence, list order, and scalar values.
Model snapshots and notification lists are proof-only projections, not runtime state or gates.
The theorem authorizes no arbitrary raw `queue_ack`/`queue_consume` events.

Proofs start with empty modern storage. Legacy/imported states need separate proofs.
The owner chose the Lean boundary. Elixir/Erlang, libraries, C, BEAM/FFI, codecs and storage remain assumptions.
Hypotheses cover arguments, identity, request/response pairing, storage facts and public reports.
Conditional proofs change no product guarantees or boundary tests.
They prove no provider rollback, exactly-once external effects, scheduling progress or Task completion.
See the [complete boundary](../systems/native/verified_kernel/README.md#lean-only-refinement).
Run the axiom audit, native tests, Session regressions and retained TLA+ suite.

## AgentLoop control

See [agent loop proofs](../systems/native/verified_kernel/README.md#agent-loop-proofs).

## Shared executable kernel boundary

C `invoke_etf/1` takes `{1, domain, 1, operation, payload}` and returns `{1, :ok, result}` or `{1, :error, domain, binary_code}`.
The kernel alone owns immutable Session state and decisions. The host passes facts through arguments and holds an opaque `SalixAgent.InternalSession` handle.
The Actor and storage CAS select the current committed revision.
State crosses as data only at `load`, `persist`, `open`, and `export`.
`open_envelope` takes only the named fields of a tool or runtime context.

Lean owns presentation, handover decisions, settlement, restart planning, wait timeouts, and activation retry deadlines.
Lean owns request encoding and attachment provenance, including the Anthropic Messages, OpenAI Chat, and Responses encoding, parsing, SSE state, and retry decisions.
The host owns timer delivery, process observations, external authority, durable commits, image reads, stored-result reads, credentials, and network I/O.
Site-proxy chat translation and media APIs are outside the agent-loop provider domain.
Query results do not prove commit success. Draft retirement follows committed results.

Except for the retry, materialization, command-confirmation, and loop properties, these definitions lack functional correctness proofs.
Lean checks termination of pure definitions. This proves no execution-time bound, termination of external calls, or Actor retry progress.
Most queries are not proved. An opaque handle alone does not establish a narrow semantic boundary.
NIF and local HTTP regressions cover partial JSON, Unicode splits, rejection, protocol replay, and stack safety.

The wire accepts pure ETF and supported State/MapSet envelopes. Reject other structs, PIDs, references, functions and compressed ETF. No custom fallback.
Host decoding, schema admission, C ownership, compilation and transport remain trusted/tested boundaries.

## What runtime tests still protect

Keep codec compatibility, malformed-wire rejection, C/ETF ownership, facade dispatch, and host authorization integration tests.
Keep handover properties.
Remove redundant tests only with executable proofs for their exact property and domain.
Do not accept `sorryAx` or native-evaluation shortcuts as proof evidence.
Do not replace runtime failure, concurrency, or provider tests with pure reduction proofs.
