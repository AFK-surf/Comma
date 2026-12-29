# Working in `systems/station/pion/packages/sql_db` (for agents)

Vendored from `AFK-surf/monoid` (see `../UPSTREAM.md` for pinned SHA and local adaptations). Keep upstream-compatible invariants intact:

- **Single-thread ownership**: No `Db` crosses a thread; each job/worker owns its handle. The sole exception is `BackupTemplate`, whose raw `:memory:` handle is shared and closed only under the `FRESH_SCHEMAS` lock.
- **Lock ordering**:
  - `BRIEF`'s lock (`reuse.pion`) is a leaf lock held only to insert/remove idle handles; never call `stq_open`/`stq_close`/`stq_let_go`/`stq_take_over`/`meter_close` or acquire `g_table_lock`, `g_closed_lock`, or `SHARED_SCHEMA*` while holding it, and never take `BRIEF` while holding any of those.
  - Never hold `g_table_lock` and `g_closed_lock` together, and never hold `g_table_lock` across a SQLite call.
  - Shared schema locks (`schema.pion`) must always be acquired in strict order: `SHARED_SCHEMA` -> `SHARED_SCHEMA_COLS` -> `SHARED_SCHEMA_SQL` -> `SHARED_SCHEMA_USED` -> `SHARED_SCHEMA_TICK` (skipping any subset is allowed; reversing is forbidden).
- **Brief connection reuse**: Short-lived connections opened via `Db::attach_brief` must identify themselves with `Db::conn_token` (never `Db::handle_id`, which conservatively marks `conn_has_untrusted_temp`). Connections with custom settings, temporary tables, or stop words must use `Db::attach`.
- **Budgeted execution (`meter.pion`)**: Run budgeted statements only through `Db::*_within`, never by arming `sqlite_ffi::Db::budget_arm` directly. Once a budget runs out, the connection fails new queries/writes (`preempted_error`) until the `*_within` call ends; callers must not treat a half-read snapshot as valid.
- **Schema & pragma helpers**: Query `sqlite_master` via `Db::has_schema`/`has_schemas`/`has_column`/`has_columns`/`sqlite_master_sql` (`schema.pion`) so cookie-validated caches stay consistent. Set connection pragmas (`cache_size`, `busy_timeout`, `query_only`, `journal_mode`, `synchronous`, etc.) via `Db::set_*` rather than raw `Db::exec`/`Db::run`, so table write-generation caches are not spuriously invalidated.
- **Meter privacy**: Statement metering fingerprints normalize literals and parameters to `?`; never record raw parameter values in meter entries.
