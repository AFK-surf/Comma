# Vendored Pure-Pion Foundation Packages

These five foundation packages are vendored from `AFK-surf/monoid` for the Comma Station pure-Pion runtime migration (Wave S2a).

## Upstream Provenance

- **Repository**: `AFK-surf/monoid`
- **Commit SHA**: `ce3420a43c1b975fbaf02c1c25611b2db55774a3`
- **Verified Cue Pion compiler**: `PION_SHA = 29dddcaada369e5e461a8fff0b8988a696a4c427`

## Package Inventory

| Local Path | Upstream Path (`AFK-surf/monoid@ce3420a4`) | Purpose |
| --- | --- | --- |
| `systems/station/pion/packages/base_codec` | `pion/base/packages/base_codec` | Base64/Base64URL/hex/CRC-32 adapters, insertion-ordered JSON codec, media header probing |
| `systems/station/pion/packages/station_fs_ops` | `pion/station/packages/station_fs_ops` | Pure-Pion filesystem, text streaming, clone, and `proc.run` operations |
| `systems/station/pion/packages/host_shim` | `pion/station/packages/host_shim` | Cross-platform C11 POSIX/`_WIN32` host bridge (`native/station_host.c`) + Pion wrapper & C tests |
| `systems/station/pion/packages/sqlite_ffi` | `pion/station/packages/sqlite_ffi` + official SQLite 3.51.3 amalgamation | Direct `sqlite3_*` C11 FFI bridge (`native/station_sqlite.c`, `.h`) statically compiled with bundled SQLite 3.51.3 (`native/sqlite3_bundled.c`, `native/sqlite3.c`, `native/sqlite3.h`) + Pion wrapper & C tests |
| `systems/station/pion/packages/sql_db` | `pion/station/packages/sql_db` | High-level SQLite layer over `sqlite_ffi` and `base_codec` (prepared statement cache, transactions, budgets, write-generation tracking) |
| `systems/station/pion/packages/station_store` | Repo-authored (Wave S2b; aligned with `systems/station/src/store/`) | SQLite-backed station state, threads, messages, jobs, and profiles store over `sql_db` |
| `systems/station/pion/packages/host_connects` | Repo-authored (Wave S3/S4a; reuses `clients/pion/packages/comma_tls` & `station_fs_ops`) | Pure-Pion Salix WebSocket connector, bounded worker pool, generation-fenced in-flight tracker, scope & `device_access` gate, and core filesystem methods (`stat`, `read`, `write`, `delete`, `list`, `glob`, `grep`, `device_access`) |
| `systems/station/pion/packages/station_sys` | `AFK-surf/monoid@2f9cce9a` (`pion/station-main/packages/station_sys`) | Cross-platform POSIX PGID + Windows Job Object child process manager, fs watch, signals, and OS primitives (`native/station_sys.c`, `.h`, `station_cow.h`) with zero `libstillfail_shell.a` dependency |
| `systems/station/pion/packages/agent_supervisor` | Repo-authored (Spine SP-3; `agy.pion` ACP driver rewritten against Cue Node `systems/station/src/agents/agy.ts`, with specific steer-race/notice vectors aligned to `AFK-surf/monoid@6de1cfa9267`) | Controlled child process supervisor, bounded shutdown escalation (POSIX: close stdin -> SIGTERM group -> SIGKILL group; Windows: `TerminateJobObject`), Windows `.cmd` shim unwrapping, and `claude` / `codex` / `agy` (Antigravity CLI ACP) driver launch & JSONL/JSON-RPC streaming protocol adapters |
| `systems/station/pion/packages/station_tasks_core` | Repo-authored (Wave S5; aligned with `systems/station/src/tasks/` and `systems/station/src/accounts/local-admin.ts`) | Pure-Pion task arrival projections, local ember pages, proactive local CLI consent gate (`REQ-GOV-05`), and cross-platform `LocalAdmin` UDS/Named Pipe transport |
| `systems/station/pion/packages/station_cli` | Ported from `AFK-surf/monoid` (`pion/station-main/packages/station_cli`) & Cue `systems/station/src/cli.ts` | Station CLI subcommands (`enroll`, `status`, `id`, `channel`, `comma-client`, `computer-use`), Ed25519 key & cloud state persistence |
| `systems/station/pion/packages/station_mesh` | Repo-authored (KR3 Step B-2B/B-2C-1; links `clients/pion/packages/comma_mesh` server mode) | Pure-Pion `comma/mesh/1` server state machine, `DeviceMeshAdmissions`, and cross-workspace `comma_mesh` foundation wiring |

## Dependency Wiring

In `systems/station/pion/pion.toml`:

- All foundation and spine packages are registered in both `members` (16 workspace members) and `default-members` (14 default members) so existing `station.yml` checks (`pionc2 check --locked`, `pionc2 check --locked --target amd64_win`, `pionc2 test --locked`) cover all default workspace packages while `pionc2 build --locked host_main` builds only `host_main`.
- Standard library packages `fs`, `ioerr`, `os`, `proc`, and `rand` use `{ std = true }` from the pinned `PION_SHA` compiler (avoiding `W_STD_DUPLICATE` / `W_DUPLICATE_PACKAGE`).
- External packages reuse Cue's pinned `AFK-surf/pion-packages` tags: `base64-v0.1.3`, `flate-v0.1.18`, `zstd-v0.3.2`, `crypto-v0.8.12`, `crypto_accel-v0.1.21`, and `websocket-v0.3.3`.
- `[native] allow_deps = ["crypto_accel", "comma_tls", "netwatch", "tcp", "fs_ops", "udp"]` permits the native crypto acceleration, TLS, and `comma_mesh` OS-shim dependencies (`pion-native` `netwatch`/`tcp`/`fs_ops`/`udp`, reused via `clients/pion/packages/comma_mesh`; station workspace `udp` is unified onto `pion-native/udp` to avoid the `pion_udp_send`/`pion_udp_recv` C symbol collision between `std/udp` and `pion-native/udp`, while keeping `std/json` untouched).

## Local Adaptations by Package

Only minimal, transparent adaptations were applied beyond verbatim upstream copy:

### `sqlite_ffi`

- **Static bundled SQLite 3.51.3 amalgamation (`sqlite_ffi/pion.toml`, `sql_db/pion.toml`, `sqlite_ffi/native/sqlite3_bundled.c`, `sqlite_ffi/native/sqlite3.c`, `sqlite_ffi/native/sqlite3.h`, `sqlite_ffi/native/verify_static_sqlite.sh`) and Windows test-only `host_shim` linking**:
  - `sqlite_ffi` embeds the official unmodified SQLite **3.51.3** (`SQLITE_VERSION_NUMBER = 3051003`, `SQLITE_SOURCE_ID = 2026-03-13 10:38:09 737ae4a34738ffa0c3ff7f9bb18df914dd1cad163f28fd6b6e114a344fe6d618`) amalgamation directly into its transitive `[link]` C sources (`native/station_sqlite.c`, `native/sqlite3_bundled.c`), replacing the legacy 54-symbol Windows stub (`sqlite3_test_stub.c`, removed) and guaranteeing zero dynamic `libsqlite3` / `sqlite3.dll` linkage across Linux (`libs = ["m", "pthread"]`), macOS, and Windows (`libs = ["kernel32"]`).
  - Upstream SQLite provenance:
    - Official URL: `https://www.sqlite.org/2026/sqlite-amalgamation-3510300.zip`
    - Archive SHA-256: `acb1e6f5d832484bf6d32b681e858c38add8b2acdfd42ac5df24b8afb46552b4`
    - `sqlite3.c` SHA-256: `9512509b1bccb7461f79bea8aad6280ae4699e925fa4804381b71f59e7efb0c5`
    - `sqlite3.h` SHA-256: `19585c8b5230e9d4f223bf31b709ece7b6a0bb3faf00d8310625d8e58cda1b1d`
    - Matches the SQLite `3.51.3` version bundled by `AFK-surf/monoid`'s `libsqlite3-sys 0.37.0`.
  - `native/sqlite3_bundled.c` defines the uniform compile-time macro set (`SQLITE_CORE=1`, `SQLITE_THREADSAFE=1`, `SQLITE_DEFAULT_WAL_SYNCHRONOUS=1`, `SQLITE_DQS=0`, `SQLITE_OMIT_LOAD_EXTENSION=1`, `SQLITE_ENABLE_FTS5=1`, `SQLITE_ENABLE_JSON1=1`, `SQLITE_USE_URI=1`, `SQLITE_DEFAULT_FOREIGN_KEYS=1`, `SQLITE_ENABLE_API_ARMOR=1`, `SQLITE_ENABLE_COLUMN_METADATA=1`, `SQLITE_ENABLE_DBSTAT_VTAB=1`, `SQLITE_ENABLE_FTS3=1`, `SQLITE_ENABLE_FTS3_PARENTHESIS=1`, `SQLITE_ENABLE_MEMORY_MANAGEMENT=1`, `SQLITE_ENABLE_RTREE=1`, `SQLITE_ENABLE_STAT4=1`, `SQLITE_SOUNDEX=1`, plus `HAVE_LOCALTIME_R=1` / `HAVE_GMTIME_R=1` on non-Windows) and `#include "sqlite3.c"` so the upstream amalgamation files stay byte-for-byte auditable.
  - `host_shim/pion.toml` and `sql_db/pion.toml` retain `[link.test.windows]` only for `host_shim`'s `station_host.c` + `host_shell_test_stub.c` (`shell32`, `kernel32`); `sql_db` inherits `sqlite_ffi`'s transitive `[link]` automatically.
  - Run `bash packages/sqlite_ffi/native/verify_static_sqlite.sh` (add `--check-win-pe` on Linux with `x86_64-w64-mingw32-*`) from `systems/station/pion` to mechanically verify checksums, manifest hygiene, static `sqlite3_*` definitions, and zero dynamic `libsqlite3` / `sqlite3.dll` linkage.
- **`sqlite_ffi/native/station_sqlite_test.c`**:
  - Guarded POSIX/Darwin feature-test macros (`#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)` -> `#define _DARWIN_C_SOURCE`; `_POSIX_C_SOURCE 200809L` only on non-Apple POSIX), matching `station_sqlite.c` and `host_shim_test.c`, so Apple Clang under `-std=c11 -Wall -Wextra -Werror` exposes `mkdtemp` while Linux builds remain unchanged.

### `station_fs_ops`

- **`station_fs_ops/src/write.pion`**:
  - Passed `nofollow` directly to `fs::OpenOptions` on all platforms (keeping `nonblock: nofollow && !is_win()`), matching locked `std/fs/fs.pion` which natively rejects Windows name surrogates under `O_NOFOLLOW`.
- **`station_fs_ops/src/station_fs_ops_test.pion`**:
  - Added `dir_is_case_sensitive(w, dir)` probing temporary files `"a"` and `"A"` in the test directory before `readdir: sorted by bytes, kinds, disk order`. On case-sensitive filesystems (Linux, APFS Case-Sensitive), the test keeps the exact upstream `"b"` + `"B"` case-collision assertions unchanged. On case-insensitive volumes (default macOS APFS, Windows NTFS), it substitutes `"Z"` for `"B"` so `!is_win()` byte-order and `types` checks (on macOS) and the cross-platform `disk` (`>= 4` entries) and `meta` checks run without false filename collision.
  - Updated the `fs.put` directory-rejection assertion (`"a directory"`) from matching platform-dependent `"os error"` text (absent on Windows when `std/fs` returns `code = 0`) to asserting `run(...) is Err(_)`, verifying `dir` remains a directory, and verifying pre-existing file contents stay intact.
  - Added cross-platform `fs.put` `nofollow: true` coverage for regular files and (when symlink creation is permitted on Windows) Windows symlinks.

### `host_shim`

- **`host_shim/native/host_shim_test.c`**:
  - Routed the 1 MiB allocation in `test_malloc_stats` through `volatile` function pointers (`g_test_malloc` / `g_test_free`) and volatile boundary reads/writes across `sth_malloc_stats` so optimizing compilers (notably Linux Clang 19 `-O2`) cannot dead-eliminate the allocation before `mallinfo2` observes it.

### `sql_db`

- **`sql_db/src/file_stamp.pion` & `sql_db/src/sql_db_test.pion`**:
  - Extended `is_non_main_db` to recognize Cue's `station.db` alongside upstream `stillfail.db` (bare, POSIX, and Windows paths) with matching unit tests.
- **`sql_db/AGENTS.md`**:
  - Replaced monoid-specific repository paths and package references with concise, Cue-scoped `sql_db` ownership, lock-ordering (including `SHARED_SCHEMA*` order), budget, and schema invariants (`sql_db/CLAUDE.md` remains `@AGENTS.md`).

### `station_sys`

- **Spine SP-3 (`AFK-surf/monoid@2f9cce9a94759dfc3587d2c7b0250cd2e023f16a`)**:
  - Updated `#include` paths in `native/station_sys.c` and `native/station_sys_test.c` from `../../../../station/packages/host_shim/native/...` to `../../host_shim/native/...`.
  - Wrapped `extern "C"` / raw `Ptr` calls in `src/station_sys.pion` and `src/station_sys_cow.pion` in `unsafe { ... }` blocks (and marked private pointer helpers `unsafe fn`) for `PION_SHA = 29dddcaada369e5e461a8fff0b8988a696a4c427`.
  - Added `[link.linux]`, `[link.macos]`, and `[link.windows]` in `station_sys/pion.toml` linking `native/station_sys.c` against platform system libraries only (zero `libstillfail_shell.a`), plus `[link.test.*]` linking `../host_shim/native/station_host.c` and `../host_shim/native/host_shell_test_stub.c` for standalone `pionc2 test`.
  - **Windows `cancel()` semantics**: On POSIX, `agent_supervisor` closes stdin, sends `SIGTERM` to the child process group (`-pgid`), waits up to `grace_ms` (default 5000 ms), then escalates to `SIGKILL` on `-pgid`. On Windows, `station_sys` assigns each `new_pgid` child to a Job Object and `cancel()` terminates the entire process tree immediately via `TerminateJobObject` with no separate `SIGTERM` grace period.

### `agent_supervisor`

- **`agent_supervisor/src/agy.pion` (KR3 Stage-0D-1 `#9611` & Stage-0D-2)**:
  - The main ACP driver (`agy.pion`) was rewritten against Cue's Node reference driver (`systems/station/src/agents/agy.ts`) onto `agent_supervisor`'s `Supervisor` / `AgentSessionHandle` + `base_codec` JSON types (zero `js_json`/`live_wire` dependency): `agy acp --dangerously-skip-permissions --disable-telemetry`, 7-variable `SCRUBBED` env isolation, HTTP MCP `comma` server with Bearer token, `_meta.antigravity.systemPrompt.append`, `initialize` -> `session/new`|`session/load` -> `session/set_model` (with effort suffix resolution), `session/prompt` / `steer` (superseded prompt tracking) / `session/cancel`, `session/update` live event state machine (ignoring `session/load` historical replay), auto-approval of `session/request_permission` and `-32601` refusal of other server requests, `AgyNoCatalog` detection, and error classification.
  - Specific Stage-0D-2 steer-race and notice classification behaviors in `agy.pion` and `agy_steer_race_test.pion` are aligned with `AFK-surf/monoid@6de1cfa9267` (`pion/station/packages/parse_acp/src/agy_{steer_race,network_notice,bare_400}_test.pion`):
    - Out-of-order `session/prompt` `end_turn` reply promotion when superseded steer prompts remain in flight (and immediate clear on JSON-RPC error or abort).
    - UTF-8 VS16 (`\xef\xb8\x8f`) normalization and exact-line matching for `⚠ There was a network issue connecting to the server, please try again.` and bare `⚠ INVALID_ARGUMENT (code 400): Request contains an invalid argument.` notices in `agy_notice_failure`.
- **`agent_supervisor/src/win_unshim.pion`**:
  - Transparent Windows `.cmd` shim unwrapper aligned with Cue's `systems/station/native/runner/src/sys/windows.rs:573-600` and `systems/station/src/platform/windows.ts:105-135`, keeping `station_sys.c`'s fail-closed `.cmd`/`.bat` argument filter intact.
  - Note (#9632): intentionally did not adopt `AFK-surf/monoid@963fb98f06af` `pion/runner/packages/stillfail_runner/src/win_shim.pion` (160 lines including tests), because #9632 implemented a line-by-line npm cmd-shim allowlist with symlink rejection tailored for Cue desktop launch.

### `host_connects`

- **Claude machine OAuth & dual-lock refresh (`AFK-surf/monoid@23b5d2bc9d8927dc2e229cc7159868c3426313c6`)**:
  - `packages/host_connects/native/refresh_lock.c`: ported from `pion/station-host/host_sessions/native/refresh_lock.c` (open directory descriptor + `(dev, ino)` verification for Claude Code's `mkdir` refresh lock on POSIX and Windows; adds `_POSIX_C_SOURCE 200809L` / `_DARWIN_C_SOURCE` feature-test macros for strict `-std=c11`).
  - `packages/host_connects/src/claude_oauth.pion`: adapted from `pion/station-host/host_sessions/src/claude_oauth.pion` and `pion/station-host/host_upkeep/src/machine_logins.pion` (`read_claude_keychain` / `claude_keychain_text`), wired to `host_connects`'s existing `perform_http_request_impl_with_cancel`, `proc::start` (via locally authored `claude_run_cmd_capture`), and `AtomicInt` cancellation instead of `host_sessions`/`host_upkeep` packages.
- **Borrowed Subscription Lending & Ownership (`host_connects/src/share_lend.pion`)**:
  - Adapted ownership semantics from `AFK-surf/monoid` (`pion/station-host/host_sessions/src/borrow.pion`, lines 7-40, 114-158, 315-366) and Cue Node (`systems/station/src/share/index.ts`, `systems/station/src/agents/codex.ts:460-522`, `systems/station/src/connector/connector.ts`):
    - **Off-thread RPC + main-loop consumption (`monoid` `borrow.pion`)**: `share.lend` RPCs run off `pump_agents` without holding long locks; the lent credential is validated (re-reading `config.json`, checking monotonic `profile_gen`, pending revocation flag, and `SHARE_LENT_KEPT_MS = 60_000` staleness) and consumed atomically on the `pump_agents` main loop thread right at `AgentSessionHandle::open()`.
    - **Per-profile Codex startup serialization (`codex.ts:460-522`)**: borrowed Codex launches sharing the same `profile_id` are serialized on `pump_agents` across `auth.json` write through `AgentSessionHandle::open()` and `SessionReady`, preventing concurrent sessions from overwriting each other's `auth.json` and misattributing 401 `Auth` rejections.
    - **Symmetric file ownership (`share/index.ts`)**: both lent Codex `auth.json` writes and `station.profiles` revocation cleanup resolve paths exclusively through `borrowed_codex_auth_path(data_dir, profile_doc)`.
- **Background Jobs MCP Tools (`host_connects/src/task_jobs.pion`, `host_connects/src/agents_door.pion`, `station_store/src/jobs.pion`) (`AFK-surf/monoid@1bdc949028faa8676ba0971e9923d93b2622963c`)**:
  - Ported bounded 64 KiB UTF-8-safe `O_NOFOLLOW` log tailing (`read_single_log_tail_ro_with`, `decode_utf8_tail_bytes`, `rust_lines`), `job_named_of`, Windows UTF-8 env injection (`with_windows_utf8_env`), and notify validation (`notify_said`) from `AFK-surf/monoid@1bdc949028faa8676ba0971e9923d93b2622963c` (`pion/station-host/host_sessions/src/jobs.pion`, `pion/station-main/packages/station_jobs/src/{jobs.pion,jobs_endpoints.pion}`), aligned with Cue Node (`systems/station/src/tools/jobs.ts`, `systems/station/src/jobs/jobs.ts`, `systems/station/src/read/jobs.ts`).
  - Local adaptations: persisted all job and notice state exclusively in `station.db` (`jobs` and `job_notices` tables via `station_store/src/jobs.pion`, with atomic cap/port checks and `via="station"` wakeup delivery on the single `TaskEngine` owner thread through `TasksRuntimeCmd`); wired directly onto `AgentsDoor` (`agents_door.pion`) and `TaskJobsManager` (`proc::start` with `keep_tree_on_close: !is_win` / `kill_group_on_reap: is_win` + `find_git_shell_in_env` + `kill_child_tree_force`, post-ownership startup reconciliation with POSIX `still_ours_posix` PID start-time verification, and peer/session cancellation cleanup) with zero `station_jobs`/`admit`/`sched_core` package duplication.
  - Deferred items (not yet implemented in Step B-1): automatic crash restart backoff for port services and `/preview` tunnel `link` generation (service `link` currently returns `null`); cross-restart background job survival/re-adoption on Windows (Windows currently terminates active job process trees cleanly on station shutdown to prevent orphaned port holders); job environment inherits host `os::environ` matching Cue Node `process.env` rather than monoid's `clean_env`.

## Deferred S2b / S3 Alignment Items

Kept verbatim in Wave S2a to avoid changing upstream runtime semantics before business wiring:

- `host_shim/native/station_host.c` (`sth_build_info`) and `host_shim/src/host_shim.pion` (`build_info`) still emit the upstream `"stillfail-pion "` identifier prefix (tested in `host_shim_test.c`).
- `host_shim/native/runner_program_win.h` (unused by `station_host.c` in S2a) still checks the upstream runner prefix rather than Cue's `comma-runner`.
- `host_shim/native/job_memory_fence.h` retains upstream diagnostic prefixes.

## C Shim Verification Commands

Run from `systems/station/pion`:

```sh
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

# O2 strict compile & run (test with both cc/gcc and clang)
cc -std=c11 -O2 -Wall -Wextra -Werror -DNDEBUG -DSTQ_OWNER_CHECK \
  packages/sqlite_ffi/native/station_sqlite.c \
  packages/sqlite_ffi/native/station_sqlite_test.c \
  -lpthread -o "$OUT/station_sqlite_test" && "$OUT/station_sqlite_test"

cc -std=c11 -O2 -Wall -Wextra -Werror \
  packages/host_shim/native/station_host.c \
  packages/host_shim/native/host_shim_test.c \
  -lpthread -o "$OUT/host_shim_test" && "$OUT/host_shim_test"

# station_sys C11 suite (Linux: -lpthread -ldl -lm; macOS: -framework CoreServices -lpthread -lm)
cc -std=c11 -O2 -Wall -Wextra -Werror \
  packages/host_shim/native/station_host.c \
  packages/station_sys/native/station_sys.c \
  packages/station_sys/native/station_sys_test.c \
  -lpthread -ldl -lm -o "$OUT/station_sys_test" && "$OUT/station_sys_test"

cc -std=c11 -O2 -Wall -Wextra -Werror -c \
  packages/sqlite_ffi/native/tmpdir_guard_test.c -o "$OUT/tmpdir_guard_test.o"

# ASan + UBSan
cc -std=c11 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined -fno-omit-frame-pointer -DSTQ_OWNER_CHECK \
  packages/sqlite_ffi/native/station_sqlite.c \
  packages/sqlite_ffi/native/station_sqlite_test.c \
  -lpthread -o "$OUT/station_sqlite_test_asan" && "$OUT/station_sqlite_test_asan"

cc -std=c11 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined -fno-omit-frame-pointer \
  packages/host_shim/native/station_host.c \
  packages/host_shim/native/host_shim_test.c \
  -lpthread -o "$OUT/host_shim_test_asan" && "$OUT/host_shim_test_asan"
```

### Local account settings

`host_connects/src/local_accounts.pion` implements the local account routes in
`systems/station/src/accounts/index.ts` (localAccounts, localSetSource, localSignIn,
localStopSignIn, saveLocalModel and takeUpMachine). The local admin server checks
the bearer token before it calls the handler. The handler shares the connector
configuration lock, machine profiles and login manager. It notifies connected
instances after a change. The response reports only whether an endpoint has a key.

### `station_mesh`

Repo-authored pure-Pion `comma/mesh/1` server state machine and `DeviceMeshAdmissions` (KR3 Step B-2B & Layer 1).
This slice wires `clients/pion/packages/comma_mesh` as a workspace dependency of `station_mesh`, unifies station `udp`
onto `pion-native/udp` (`lan_gateway.pion` migrated) to avoid `std/udp` vs `pion-native/udp` C symbol collisions while
keeping station `std/json` intact and making zero edits under `clients/pion/`, and closes the `#9646` P2 follow-ups.
The runtime server transport adapter and Salix relay wiring land in follow-up slices. Aligned with:

- `AFK-surf/Cue`: `systems/station/src/mesh/{credential.ts, device-mesh.ts, comma.ts, salix-relay.ts, gone.ts}`,
  `systems/station/src/connector/connector.ts`, `clients/packages/mesh/src/{wire.ts, server.ts}`, and
  `clients/pion/packages/comma_mesh/src/{wire.pion, driver.pion, mesh.pion}`.
- `AFK-surf/monoid@1bdc949028faa8676ba0971e9923d93b2622963c`: `pion/station-host/host_mesh/src/credential_issued.pion`
  (referenced for credential-issuance semantics; station transport reuses `clients/pion/packages/comma_mesh` directly
  rather than vendoring monoid's host mesh runtime).
