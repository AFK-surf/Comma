# Verification

Kernel sources, commands, and boundaries: [kernel README](../systems/native/verified_kernel/README.md).

## Session reduction

### Accepted work and durable confirmation

Accepted work is durable Session input, not Task completion or reply delivery. A queue ACK confirms materialization only; the dedupe ledger never substitutes for the work. Provider rollback, exactly-once effects, scheduling progress, and S3 commits are outside the pure-Elixir kernel: keep their runtime regressions.

## Shared executable kernel boundary

`SalixVerifiedKernel.invoke/3` accepts `{:agent_loop, op, payload}` or `{:codec, :roundtrip, payload}`; `SalixVerifiedKernel.invoke_session*/3` dispatch directly over Elixir terms. Snapshot persistence (`load`, `admit`, `persist`) decodes ETF with `:erlang.binary_to_term(bytes, [:safe, :used])` after calling `SalixVerifiedKernel.ensure_atoms_loaded/0`, enforcing [pure-data schema rules](../systems/native/verified_kernel/README.md#pure-data-schema). The host owns process facts, timers, authorization, credentials, durable commits, and I/O.

Keep codec, malformed-wire, dispatch, authorization, concurrency, and provider runtime tests.
