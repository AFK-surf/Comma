# Lean verified kernel

Session event reducers, activity bookkeeping, AgentLoop control, provider wire projection, and the VT100 terminal live in Lean; Elixir calls them through one ETF NIF and runs processes, effects, storage, and the Actor loop. Theorem statements live in `proofs/`; this page keeps how to check them and what they do not prove.

## Source layout

```sh
lake build VerifiedKernel.Native   # runtime entry point
lake build                         # all proof and runtime modules
scripts/check.sh                   # proofs, axiom audit, native tests, shared-library checks
scripts/check-proofs.sh            # CI: complete proof target + axiom audit (never skipped on cache hit)
```

`scripts/audit-axioms.lean` admits only `propext`, `Classical.choice`, and `Quot.sound` in every `runtime/` and `proofs/` declaration, so `sorry`, `native_decide`, and `axiom` fail. It does not replay declarations through the kernel or check `@[extern]`/`@[implemented_by]` code against definitions.

### AgentLoop domain

`call_envelope` and `completion_wake` have runtime tests, not proofs. Dependency identities are binary ETF encodings of BEAM references accepted only at this boundary.

### Agent loop

`loop_step` (`runtime/VerifiedKernel/Session/Loop.lean`) maps `(session, machine, event)` to `(machine', [effect])`; the host runs effects and never selects a branch. A step emits at most one `commit`, preceded only by `notify`; the host commits before releasing later effects. Out-of-order events fail with `loop_order`, rejected tool turns with `round_order`, and host-built events of type `queue_ack`, `queue_consume`, `archive_advance`, or `session_stamp` with `invalid_host_event`.

### Agent loop proofs

`proofs/VerifiedKernelProofs/Loop/` proves no false completion, durable-intent-before-dispatch with at-most-once dispatch, bounded waits and activation chains, and that loop commits refine `NativeProductRun`. They are conditional on:

- H1: the host applies a commit to the state the step read and runs later effects only after it succeeds; the host returns the loop machine unchanged.
- H2: host answers match their requests (`LoopHost` queries have runtime tests, no theorem); `Justified.host` trusts host-built ACKs and ledger resolutions.
- H3: on model failure the ACK watermark `id_snapshot - 1` is the request's view.
- H4: speculative dispatch only for read-only calls.

The bound on model requests per credit is false on the host model. Nothing here shows that the Elixir host implements the model, that effects run exactly once, or that the loop progresses. The lost-call commit is outside property A.

### Provider domain

`Provider.Dispatch`, `Provider.Stream`, and `Provider.Complete` own the Anthropic Messages, OpenAI Chat, and Responses wire projection; Elixir keeps credentials, HTTP, compression, callbacks, cancellation, and timers. Proved: no transport retry after stream data or budget exhaustion; request-prefix stability for closed histories (`RequestPrefix`, `RequestPrefix.EndToEnd`, `Events`). Call ids over 64 bytes are sent as a digest; stored history keeps originals. The prefix theorem covers the body before UTF-8 scrubbing and JSON encoding, not the provider cache.

### Handover and prompt cache

`Session.HandoverPolicy.trigger` is pure with theorems (fencing, no handover loop, Session override, cost monotonicity); `Session.WorkHandover` keeps work across a handover. That the runtime writes `handover` only when `trigger` answers, and the decoding of host facts, have runtime tests only. TTLs, prices, thresholds, and caps are inputs (`CacheFacts`), never proof constants. No proof establishes provider compliance, callback delivery, network progress, or a runtime bound.

### Session archive domain

Archive proofs assume the `seq > archived_through` input from `PGCodec.archive_window` and stated codec and storage behavior; they do not prove PostgreSQL refinement or RAM cold-context restoration. Transaction tests and the TLA model cover publication with deletion.

### Session batch and revision domains

One pending writer; accepted aliases are captured after each reducer, never reconstructed. PostgreSQL keeps historical dedupe membership; a cache miss never authorizes new input.

### Independent file host

`systems/kernel_agent` stores full snapshots on local files with ETag CAS (`session_read`, `session_fence`, `session_commit`); it is an active host boundary, not a Salix fallback.

### Command driver domain

An unknown commit reuses the frozen input and never reruns the builder, reducer, workspace, or tool; a conflicting revision rejects the candidate. These local results do not establish SQL durability.

### Lean-only refinement

| Property | Retained kernel proof | Storage implementation evidence |
| --- | --- | --- |
| Accepted input and earlier work survive reducers | `WorkInput`, `WorkPendingInput`, `WorkNonRetiring`, `WorkKernelHistory` | Store stale-materialization and reload tests |
| Pending writes keep the baseline and exact reducer history | `WorkPendingRevision.history_refines`, `WorkRevision` | Resident write and frozen-commit tests |
| Queue consumption materializes before retirement | `WorkPendingMaterialize`, `WorkMaterialize*` | Exact queue removal and accepted-input record tests |
| Dedupe identities retain their kernel scope | `WorkLedger*`, `WorkIdentity*`, `WorkFork*`, `WorkPhysicalHistory` | Historical alias retry and complete-batch admission tests |
| Archive objects back the published reducer event | `WorkArchiveObjects`, `WorkArchiveCommit`, `WorkArchiveByteStore` | Exact source-key reads, missing segments, and hot-residue tests |
| File snapshot scope and exact CAS confirmation | `WorkStorageAddress`, `WorkReadRevision`, `WorkRevisionFence`, `WorkDriverConfirmation` | kernel_agent duplicate, kill/restart, and tool recovery tests |
| Owner fencing and atomic SQL mutation | Outside the Lean kernel | `RpcDeliver.PgSpec`, `SessionEpochFence`, and real PostgreSQL tests |
| Unknown commit retains its original continuation | Driver capture and continuation laws | Real lost-COMMIT-reply transport test |

Lean proofs cover finite successful kernel executions under stated codec, storage, FFI, and host-observation assumptions. Neither a TLA model nor a theorem proves SQL conformance, rollback, provider compliance, delivery progress, or exactly-once effects. Open Actor-to-product composition: [issue #1799](https://github.com/AFK-surf/Comma/issues/1799).

## Build and test

Needs Linux or macOS, the pinned Lean toolchain, OTP 29, Elixir 1.20 (CI: OTP 29.0.2, Elixir 1.20.1), CMake 3.24+, C/C++20, Python 3, pkg-config, libuv, and OpenSSL headers. Run one package build at a time.

```sh
xcode-select --install && brew install cmake pkg-config libuv openssl@3 elixir python   # macOS
bash scripts/install-toolchain.sh lean-toolchain
export PATH="${ELAN_HOME:-$HOME/.elan}/bin:$PATH"
bash scripts/check.sh
bash scripts/check-runtime.sh   # Linux runtime-only, then:
docker build -t verified-kernel-runtime -f test/runtime.Dockerfile . && docker run --rm verified-kernel-runtime
SALIX_TEST_DB=salix_lean_kernel_test mix test apps/salix_agent/test/session_kernel*_test.exs   # from systems/
```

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

## Round kernel profile

```sh
ROUND_KERNEL_PROFILE_MESSAGES=1000 ROUND_KERNEL_PROFILE_INPUTS=5 \
mix test apps/salix_agent/test/round_kernel_profile_test.exs --include activation_latency
```

Compare medians of several runs on one host.

## Interface

`SalixVerifiedKernel.Native.invoke_etf/1` takes `{1, domain, 1, operation, payload}` and returns `{1, :ok, result}` or `{1, :error, domain, binary_code}`. `session/2` takes a resident state reference (or `nil`) and returns `{reference | nil, response}`. State crosses as data only in `open` and `export`; calls on one lineage are serialized, different lineages run in parallel on dirty schedulers. New domains add Lean dispatch cases only: never domain decisions, field access, or callbacks in C.

### Terminal emulator

`runtime/VerifiedKernel/Terminal.lean` backs `ssh.screen` through `SalixVerifiedKernel.Terminal` (`terminal_new/2`, `terminal_feed/2`, `terminal_resize/3`, `terminal_snapshot/1`, `terminal_app_cursor/1`). Proofs show the fast paths equal the byte state machine, not that it implements VT100 (`apps/salix_agent/test/ssh_terminal_test.exs` tests that).

## Session surface

Handles are immutable; the Actor and storage CAS select the committed revision, and an old handle cannot establish commit authority. Lifecycle: `new`, `open`, `load`, `admit`, `persist`, `prepare_write`, `fork`, `export` (tests and tools only); commands `step`, `resume`; queries `query`, `get` (most queries are unproved). Queries read `llm_failure_activation_cap`, `runaway_unsettled_round_cap`, `repeated_tool_result_cap`, `input_round_cap` from `:salix_agent`.

`provider_request_input_text` reads one input's text by source ID from the request snapshot. It omits acknowledged, compacted, and passive inputs.

### Profiling the resident kernel

```sh
cc -O2 -c profile/sha256.c -I"$(lean --print-prefix)/include" -o profile/sha256.o
lake build profile && .lake/build/bin/profile path/to/snapshot.etf
lake env lean --run scripts/bench-tool-history.lean
```

## Pure-data schema

Accepted: integers, finite floats, atoms, binaries, bitstrings, tuples, lists, maps; struct tags only on the root State and canonical MapSet records. Rejected: other structs, PIDs, ports, references, functions, compressed ETF. Nesting limits: 64 levels in, 72 out. This is an internal BEAM-generated interface, not an untrusted deserializer. Unsupported operations raise `ArgumentError` (`invalid Session data:`).

## Observations and continuation data

The host answers clock and configuration ahead of each call (`{:ok_for, key, value}`, never consumed). A resident state is schema-checked once at `open`/`load`. Tokens are private to one synchronous call, never persisted; never resume a reducer token against a newer state.

## Proofs and trust

Reducer theorems refer to the runtime dispatch functions; the transcript is append-only except `archive_advance`, which removes exactly a prefix with sorted `seq`. Trusted: Lean's compiler, runtime and native standard library, the C wrapper, OpenSSL SHA-256, and BEAM. Codec behavior, snapshot projection, C ownership, and compiled execution need runtime tests. Nothing proves storage durability, scheduling, external effects, or task success.

## Native stack safety

Dirty CPU schedulers get 8 MiB stacks (`+sssdcpu 1024` in `systems/rel/vm.args.eex`); termination proofs give no stack bound, so use loops or accumulators. JSON parsing admits 64 levels. The compiled recursion check:

```sh
lake build VerifiedKernel.Native
python3 scripts/audit-recursion.py
python3 scripts/test-audit-recursion.py
```

It reads Lean 4.33.1 final IR; every recursive component needs a fixed bound and decreasing rank, with no exemption list (exit 0 pass, 1 unproved, 2 could not run). A compiler upgrade must update the IR reader first. It bounds explicit Lean calls only, not stack bytes, heap, or C externs; also run `test/native_stack_test.exs` with the default scheduler stack.

## Static runtime

The NIF statically links Lean `libInit.a`, `libStd.a`, runtime, allocator, and libuv and exports only `nif_init` (`verified_kernel.so`); OpenSSL `libcrypto` stays dynamic. Upgrade by restarting the node: no unloading or hot replacement. Dirty scheduling does not isolate native crashes. License notices: `priv/licenses`.
