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
| `systems/station/pion/packages/host_connects` | Repo-authored (Wave S3/S4a; reuses `clients/pion/packages/comma_tls` & `station_fs_ops`) | Pure-Pion Salix WebSocket connector, bounded worker pool, generation-fenced in-flight tracker, scope & `device_access` gate, and core filesystem methods (`stat`, `read`, `write`, `delete`, `list`, `glob`, `grep`, `device_access`) |
| `systems/station/pion/packages/station_sys` | `AFK-surf/monoid@2f9cce9a` (`pion/station-main/packages/station_sys`) | Cross-platform POSIX PGID + Windows Job Object child process manager, fs watch, signals, and OS primitives (`native/station_sys.c`, `.h`, `station_cow.h`) with zero `libstillfail_shell.a` dependency |
| `systems/station/pion/packages/agent_supervisor` | Repo-authored (Spine SP-3) + `agy.pion` ACP driver adapted from `AFK-surf/monoid@23b5d2bc` (`pion/station-host/host_sessions/src/acp{,_opening,_catalog,_runtimes}.pion`, `pion/station/packages/parse_acp/src/acp.pion`) | Controlled child process supervisor, bounded shutdown escalation (POSIX: close stdin -> SIGTERM group -> SIGKILL group; Windows: `TerminateJobObject`), and `claude` / `codex` / `agy` (Antigravity CLI ACP) driver launch & JSONL/JSON-RPC streaming protocol adapters |

## Dependency Wiring

In `systems/station/pion/pion.toml`:

- All foundation and spine packages are registered in both `members` (13 workspace members) and `default-members` (11 default members) so existing `station.yml` checks (`pionc2 check --locked`, `pionc2 check --locked --target amd64_win`, `pionc2 test --locked`) cover all default workspace packages while `pionc2 build --locked host_main` builds only `host_main`.
- Standard library packages `fs`, `ioerr`, `os`, `proc`, and `rand` use `{ std = true }` from the pinned `PION_SHA` compiler (avoiding `W_STD_DUPLICATE` / `W_DUPLICATE_PACKAGE`).
- External packages reuse Cue's pinned `AFK-surf/pion-packages` tags: `base64-v0.1.2`, `flate-v0.1.17`, `crypto-v0.8.8`, and `crypto_accel-v0.1.17`.
- `[native] allow_deps = ["crypto_accel"]` permits the native crypto acceleration dependency.

## Local Adaptations vs. `AFK-surf/monoid@ce3420a4`

Only minimal, transparent adaptations were applied beyond verbatim upstream copy:

1. **Static bundled SQLite 3.51.3 amalgamation (`sqlite_ffi/pion.toml`, `sql_db/pion.toml`, `sqlite_ffi/native/sqlite3_bundled.c`, `sqlite_ffi/native/sqlite3.c`, `sqlite_ffi/native/sqlite3.h`, `sqlite_ffi/native/verify_static_sqlite.sh`) and Windows test-only `host_shim` linking**:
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
2. **`station_fs_ops/src/write.pion`**:
   - Passed `nofollow` directly to `fs::OpenOptions` on all platforms (keeping `nonblock: nofollow && !is_win()`), matching locked `std/fs/fs.pion` which natively rejects Windows name surrogates under `O_NOFOLLOW`.
3. **`station_fs_ops/src/station_fs_ops_test.pion`**:
   - Added `dir_is_case_sensitive(w, dir)` probing temporary files `"a"` and `"A"` in the test directory before `readdir: sorted by bytes, kinds, disk order`. On case-sensitive filesystems (Linux, APFS Case-Sensitive), the test keeps the exact upstream `"b"` + `"B"` case-collision assertions unchanged. On case-insensitive volumes (default macOS APFS, Windows NTFS), it substitutes `"Z"` for `"B"` so `!is_win()` byte-order and `types` checks (on macOS) and the cross-platform `disk` (`>= 4` entries) and `meta` checks run without false filename collision.
   - Updated the `fs.put` directory-rejection assertion (`"a directory"`) from matching platform-dependent `"os error"` text (absent on Windows when `std/fs` returns `code = 0`) to asserting `run(...) is Err(_)`, verifying `dir` remains a directory, and verifying pre-existing file contents stay intact.
   - Added cross-platform `fs.put` `nofollow: true` coverage for regular files and (when symlink creation is permitted on Windows) Windows symlinks.
4. **`host_shim/native/host_shim_test.c`**:
   - Routed the 1 MiB allocation in `test_malloc_stats` through `volatile` function pointers (`g_test_malloc` / `g_test_free`) and volatile boundary reads/writes across `sth_malloc_stats` so optimizing compilers (notably Linux Clang 19 `-O2`) cannot dead-eliminate the allocation before `mallinfo2` observes it.
5. **`sqlite_ffi/native/station_sqlite_test.c`**:
   - Guarded POSIX/Darwin feature-test macros (`#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)` -> `#define _DARWIN_C_SOURCE`; `_POSIX_C_SOURCE 200809L` only on non-Apple POSIX), matching `station_sqlite.c` and `host_shim_test.c`, so Apple Clang under `-std=c11 -Wall -Wextra -Werror` exposes `mkdtemp` while Linux builds remain unchanged.
6. **`sql_db/src/file_stamp.pion` & `sql_db/src/sql_db_test.pion`**:
   - Extended `is_non_main_db` to recognize Cue's `station.db` alongside upstream `stillfail.db` (bare, POSIX, and Windows paths) with matching unit tests.
7. **`sql_db/AGENTS.md`**:
   - Replaced monoid-specific repository paths and package references with concise, Cue-scoped `sql_db` ownership, lock-ordering (including `SHARED_SCHEMA*` order), budget, and schema invariants (`sql_db/CLAUDE.md` remains `@AGENTS.md`).
8. **`station_sys` (Spine SP-3, from `AFK-surf/monoid@2f9cce9a94759dfc3587d2c7b0250cd2e023f16a`)**:
   - Updated `#include` paths in `native/station_sys.c` and `native/station_sys_test.c` from `../../../../station/packages/host_shim/native/...` to `../../host_shim/native/...`.
   - Wrapped `extern "C"` / raw `Ptr` calls in `src/station_sys.pion` and `src/station_sys_cow.pion` in `unsafe { ... }` blocks (and marked private pointer helpers `unsafe fn`) for `PION_SHA = 29dddcaada369e5e461a8fff0b8988a696a4c427`.
   - Added `[link.linux]`, `[link.macos]`, and `[link.windows]` in `station_sys/pion.toml` linking `native/station_sys.c` against platform system libraries only (zero `libstillfail_shell.a`), plus `[link.test.*]` linking `../host_shim/native/station_host.c` and `../host_shim/native/host_shell_test_stub.c` for standalone `pionc2 test`.
   - **Windows `cancel()` semantics**: On POSIX, `agent_supervisor` closes stdin, sends `SIGTERM` to the child process group (`-pgid`), waits up to `grace_ms` (default 5000 ms), then escalates to `SIGKILL` on `-pgid`. On Windows, `station_sys` assigns each `new_pgid` child to a Job Object and `cancel()` terminates the entire process tree immediately via `TerminateJobObject` with no separate `SIGTERM` grace period.
9. **`agent_supervisor/src/agy.pion` (KR3 Stage-0D-1, adapted from `AFK-surf/monoid@23b5d2bc9d8927dc2e229cc7159868c3426313c6`)**:
   - Ported and aligned Antigravity CLI ACP JSON-RPC 2.0 protocol semantics from `AFK-surf/monoid` (`pion/station-host/host_sessions/src/acp.pion`, `acp_opening.pion`, `acp_catalog.pion`, `acp_runtimes.pion`, `acp_agy_no_catalog_test.pion`, and `pion/station/packages/parse_acp/src/acp.pion`) and Cue's Node reference driver (`systems/station/src/agents/agy.ts`).
   - Adapted directly onto `agent_supervisor`'s `Supervisor` / `AgentSessionHandle` + `base_codec` JSON types (zero `js_json`/`live_wire` dependency): `agy acp --dangerously-skip-permissions --disable-telemetry`, 7-variable `SCRUBBED` env isolation, HTTP MCP `comma` server with Bearer token, `_meta.antigravity.systemPrompt.append`, `initialize` -> `session/new`|`session/load` -> `session/set_model` (with effort suffix resolution), `session/prompt` / `steer` (superseded prompt tracking) / `session/cancel`, `session/update` live event state machine (ignoring `session/load` historical replay), auto-approval of `session/request_permission` and `-32601` refusal of other server requests, `AgyNoCatalog` detection, and error classification.
10. **`host_connects` Claude machine OAuth & dual-lock refresh (`AFK-surf/monoid@23b5d2bc9d8927dc2e229cc7159868c3426313c6`)**:
   - `packages/host_connects/native/refresh_lock.c`: ported from `pion/station-host/host_sessions/native/refresh_lock.c` (open directory descriptor + `(dev, ino)` verification for Claude Code's `mkdir` refresh lock on POSIX and Windows; adds `_POSIX_C_SOURCE 200809L` / `_DARWIN_C_SOURCE` feature-test macros for strict `-std=c11`).
   - `packages/host_connects/src/claude_oauth.pion`: adapted from `pion/station-host/host_sessions/src/claude_oauth.pion` and `pion/station-host/host_upkeep/src/machine_logins.pion` (`read_claude_keychain` / `claude_keychain_text`), wired to `host_connects`'s existing `perform_http_request_impl_with_cancel`, `proc::start` (via locally authored `claude_run_cmd_capture`), and `AtomicInt` cancellation instead of `host_sessions`/`host_upkeep` packages.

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
