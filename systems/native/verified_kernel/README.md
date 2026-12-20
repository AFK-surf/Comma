# Salix verified kernel (pure Elixir)

`salix_verified_kernel` implements the Session event reducers, activity bookkeeping, Session queries, AgentLoop control (`lib/agent_loop.ex`, `lib/agent_loop/terminal_reply.ex`), the agent loop and session driver (`lib/session/loop.ex`, `lib/session/drive.ex`), and provider wire projection (`lib/provider.ex`, `lib/provider/*.ex`) in pure Elixir.

The Lean 4 runtime, C/NIF wrapper, proofs, and recursion/axiom auditors were removed in Wave 3B-2. The remaining CI/Dockerfile/toolchain shims (`lean-toolchain`, `scripts/install-toolchain.sh`, `scripts/check-proofs.sh`, `.github/`, `systems/Dockerfile`) are cleaned up in Wave 3B-3.

## Domains

- **Session domain** (`lib/session/*.ex`, `lib/session/query/*.ex`): pure-Elixir reducers, queries, storage/revision/fence/archive state machines, and `SalixVerifiedKernel.Session.Dispatch`. Session states stay immutable Erlang terms wrapped in opaque 4-tuple handles `{:verified_kernel, 1, :session_state | :session_revision, term()}`; `Session.release/1` is a no-op kept for lifecycle compatibility.
- **AgentLoop domain** (`lib/agent_loop.ex`, `lib/agent_loop/terminal_reply.ex`): control decisions (`dependency_step`, `completion_wake`, `terminal_owner`, `terminal_reply_admission`, `call_envelope`, `validate_tool_events`, `round_step`, `classify_turn_outcome`, `decide_wait_extension`).
- **Agent loop** (`lib/session/loop.ex`, `lib/session/drive.ex`): `loop_step` and `session_step`/`session_repair` over Session handles via `Session.query/3,4`.
- **Provider domain** (`lib/provider.ex`, `lib/provider/*.ex`): Anthropic Messages, OpenAI Chat, and Responses wire projection.
- **Independent file host**: `systems/kernel_agent` stores full snapshots on local files with ETag CAS (`session_read`, `session_fence`, `session_commit`).

## Build and test

Needs OTP 29 and Elixir 1.20 (CI: OTP 29.0.2, Elixir 1.20.1). No Lean toolchain, C compiler, or NIF build is required.

```sh
bash scripts/check-runtime.sh
```

`scripts/check-runtime.sh` runs `mix format --check-formatted`, `mix compile --warnings-as-errors`, and `mix test`.

## Activation latency reproduction

Opt-in (`activation_latency`), 500 ms budget on a synthetic ~4,000-message, 16 MB session; compare before and after on the same host only.

```sh
mix test test/activation_latency_test.exs --include activation_latency
mix test test/snapshot_encoding_test.exs --include activation_latency
# from systems/, against a disposable local PostgreSQL (never a shared database):
export SALIX_TEST_DB_PORT=55471 COMMA_TEST_DB_PORT=55471 BILLING_TEST_DB_PORT=55471 BRIDGE_TEST_DB_PORT=55471 ALERT_ROUTER_TEST_DB_PORT=55471
MIX_ENV=test mix ecto.create --quiet && MIX_ENV=test mix ecto.migrate --quiet
mix test apps/salix_agent/test/activation_latency_test.exs --include activation_latency
```

## Pure-data schema

Accepted by `SalixVerifiedKernel.Session.Schema.admissible?/2`: integers, floats, atoms, binaries, bitstrings, tuples, lists, and plain maps; struct tags are allowed only on the root `SalixAgent.InternalSession.State` and canonical `MapSet` records. Rejected: other structs, PIDs, ports, references, and functions. Nesting depth is not capped in pure Elixir, and `:erlang.binary_to_term(bytes, [:safe, :used])` accepts standard ETF including compressed terms (tag 80) while rejecting unknown atoms and trailing bytes.

## Interface

`SalixVerifiedKernel.invoke/3` takes `{:agent_loop, op, payload}` or `{:codec, :roundtrip, payload}` (identity pass-through in pure Elixir). `SalixVerifiedKernel.invoke_session*/3` dispatch directly over Elixir terms through `SalixVerifiedKernel.Session.Dispatch` without ETF encoding on the call boundary. Snapshot persistence (`load`, `admit`, `persist`) decodes ETF with `:erlang.binary_to_term(bytes, [:safe, :used])` after calling `SalixVerifiedKernel.ensure_atoms_loaded/0`, verifying `used == byte_size(bytes)`.
