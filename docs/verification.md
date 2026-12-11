# Verification

Proof sources, commands, and boundaries: [kernel README](../systems/native/verified_kernel/README.md). `sorryAx` and native-evaluation shortcuts are not proof evidence.

## Session reduction

### Accepted work and durable confirmation

Accepted work is durable Session input, not Task completion or reply delivery. A queue ACK confirms materialization only; the dedupe ledger never substitutes for the work. Provider rollback, exactly-once effects, scheduling progress, and S3 commits are outside the proofs: keep their runtime regressions. [Complete boundary](../systems/native/verified_kernel/README.md#lean-only-refinement).

## Shared executable kernel boundary

`invoke_etf/1` accepts `{1, domain, 1, operation, payload}` of pure ETF and supported State/MapSet envelopes; it rejects other structs, PIDs, references, functions, and compressed ETF. The host owns process facts, timers, authorization, credentials, durable commits, and I/O.

Keep codec, malformed-wire, C/ETF ownership, dispatch, authorization, concurrency, and provider runtime tests. Remove a test only when an executable proof covers its exact property and domain.
