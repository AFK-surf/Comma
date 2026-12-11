// REQ-GOV-05: a proactive Task runs a local CLI (Claude Code, Codex, Cursor, DeepSeek Harness, Antigravity) on this
// computer only when the person at it allowed that runtime here and confirmed this one launch. Salix asks for it with
// `start.proactive_local_cli` (task.invite); this station starts nothing for it unless its own records say the same:
//
// - the person's switch for (user, workspace, device, runtime) is on here (off until set; the desktop app sets it
//   through the local admin interface, accounts/local-admin.ts, when the person turns it on in Settings);
// - the desktop app recorded the person's confirmation of this launch here (a new one-time `action_generation`, with
//   its binding and when it ends), on this device, for this user, runtime and directory. The confirmation comes from
//   the confirmation dialog's Run, or from the choice the person remembered on this computer (the runtime and
//   directory of their last Run, or set in Settings; kept per user, workspace and device, and used only while that
//   runtime's switch is on and the directory resolves to the same place). Every launch still records and uses its
//   own one-time generation. Remembering the choice is the owner's decision (zanwei, 2026-12-11), narrowing "a dialog
//   before every launch" to "a dialog until a choice is remembered, and whenever it changes or no longer holds";
// - the generation was not used by another Task, station, user, runtime or directory. Its use is kept (by generation:
//   which peer, Task and binding) in the same SQLite transaction that makes the Session, so the same invite asked
//   again while that Session is here is admitted again, and nothing else is; a launch whose Session was never made
//   used nothing and is checked anew.
//
// Threat: a server-side or relayed invite (a compromised dispatch, a replayed invite, another account of a shared Mac)
// starting a process under the person's local CLI login and subscription. Independent authority: what the person did
// on this computer (switch, confirmation), recorded by the desktop app through the local admin interface, which only a
// process that can read the station's data directory can reach. Owner: this module, read before `invitedInner` writes
// or spawns anything, and used inside the transaction that makes the Session. Fail-closed result: the invite is refused with `local_cli_consent_required` (a permanent refusal,
// kept by invite id), and no Session, thread or process is made.
import { realpathSync, statSync } from "node:fs";
import type { DatabaseSync } from "node:sqlite";
import { liveClock, wall } from "../ops/fibers.ts";

type Json = any;

export const LOCAL_CLI_RUNTIMES = ["claude", "codex", "cursor", "dsh", "agy"] as const;
export type LocalCliRuntime = (typeof LOCAL_CLI_RUNTIMES)[number];
/// The four runtimes older desktop builds accept in their closed Zod enum.
export const LEGACY_LOCAL_CLI_RUNTIMES = new Set<LocalCliRuntime>(["claude", "codex", "cursor", "dsh"]);

/// Projects a scope's state for an older desktop build that does not send `x-comma-open-runtimes: 1`.
export function projectLocalCliStateForLegacyClient(state: LocalCliState): LocalCliState {
  return {
    preferences: state.preferences.filter((each) => LEGACY_LOCAL_CLI_RUNTIMES.has(each.runtime)),
    choice: state.choice && LEGACY_LOCAL_CLI_RUNTIMES.has(state.choice.runtime) ? state.choice : null,
    revision: state.revision,
  };
}
/// What every refusal of this gate starts with (the host shows the person why the local launch did not start).
export const LOCAL_CLI_CONSENT_REQUIRED = "local_cli_consent_required";
/// The longest a recorded confirmation may stay usable, whatever the server said: a launch is confirmed for now.
export const MAX_CONFIRMATION_MS = 15 * 60 * 1000;
const MAX_FIELD = 512;
const MAX_DIR = 4096;

/// `start.proactive_local_cli` as Salix sends it.
export type ProactiveLocalCliStart = {
  user_id: string;
  workspace_id: string;
  device_id: string;
  runtime: LocalCliRuntime;
  target_dir: string;
  action_generation: string;
};

/// The binding a confirmation is for (the server's `local-cli-confirm` answer).
export type LocalCliBinding = Omit<ProactiveLocalCliStart, "action_generation">;

/// A request this interface refuses: its HTTP status and code.
export class LocalCliRefusal extends Error {
  readonly status: number;
  readonly code: string;
  constructor(status: number, code: string, message: string) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

const refuse = (why: string): never => {
  throw new Error(`${LOCAL_CLI_CONSENT_REQUIRED}: ${why}`);
};

const field = (value: Json, key: string, max = MAX_FIELD): string | null => {
  const v = value !== null && typeof value === "object" ? value[key] : undefined;
  return typeof v === "string" && v !== "" && v.length <= max && v.trim() === v ? v : null;
};

const runtimeOf = (value: unknown): LocalCliRuntime | null =>
  typeof value === "string" && (LOCAL_CLI_RUNTIMES as readonly string[]).includes(value) ? (value as LocalCliRuntime) : null;

/// The binding in `value`, every field present and well formed; null otherwise.
export function bindingOf(value: Json): LocalCliBinding | null {
  const user_id = field(value, "user_id");
  const workspace_id = field(value, "workspace_id");
  const device_id = field(value, "device_id");
  const runtime = runtimeOf(value?.runtime);
  const target_dir = field(value, "target_dir", MAX_DIR);
  if (!user_id || !workspace_id || !device_id || !runtime || !target_dir) return null;
  return { user_id, workspace_id, device_id, runtime, target_dir };
}

/// A directory's real path (links and `..` resolved), or null when it is no directory now.
export function realDirectory(path: string): string | null {
  if (!path.startsWith("/") && !/^[A-Za-z]:[\\/]/.test(path)) return null;
  try {
    const real = realpathSync.native(path);
    return statSync(real).isDirectory() ? real : null;
  } catch {
    return null;
  }
}

/// Whether `start` asks for a proactive local launch at all (and so must pass this gate).
export function asksForLocalCli(start: Json): boolean {
  return start?.proactive === true || (start !== null && typeof start === "object" && "proactive_local_cli" in start);
}

export function ensureLocalCliTables(db: DatabaseSync): void {
  db.exec(`
    -- The person's switch for a local CLI runtime, per account, workspace and device (off when absent).
    CREATE TABLE IF NOT EXISTS proactive_local_cli_preferences (
      user_id TEXT NOT NULL,
      workspace_id TEXT NOT NULL,
      device_id TEXT NOT NULL,
      runtime TEXT NOT NULL,
      enabled INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (user_id, workspace_id, device_id, runtime)
    );
    -- Launches the person confirmed on this computer: the one-time generation, its binding (the directory as its real
    -- path) and when it ends.
    CREATE TABLE IF NOT EXISTS proactive_local_cli_confirmations (
      action_generation TEXT PRIMARY KEY,
      user_id TEXT NOT NULL,
      workspace_id TEXT NOT NULL,
      device_id TEXT NOT NULL,
      runtime TEXT NOT NULL,
      target_dir TEXT NOT NULL,
      expires_at INTEGER NOT NULL,
      recorded_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS proactive_local_cli_confirmations_expiry ON proactive_local_cli_confirmations (expires_at);
    -- The person's remembered choice for a local launch (the runtime and directory, as its real path), one per account,
    -- workspace and device: launches with it need no dialog while it still holds. Cleared from Settings.
    CREATE TABLE IF NOT EXISTS proactive_local_cli_choices (
      user_id TEXT NOT NULL,
      workspace_id TEXT NOT NULL,
      device_id TEXT NOT NULL,
      runtime TEXT NOT NULL,
      target_dir TEXT NOT NULL,
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (user_id, workspace_id, device_id)
    );
    -- The use of a generation: which peer's Task it started, with which binding, and the Session it made. Kept, so
    -- it is never used for another, and the same invite asked again is answered with that Session alone.
    -- Each scope's revision: one more with every successful grant (a choice remembered, a switch turned on) or revoke
    -- (a choice forgotten, a switch turned off), whatever it changed. A grant names the revision it was made against.
    CREATE TABLE IF NOT EXISTS proactive_local_cli_revisions (
      user_id TEXT NOT NULL,
      workspace_id TEXT NOT NULL,
      device_id TEXT NOT NULL,
      revision INTEGER NOT NULL,
      PRIMARY KEY (user_id, workspace_id, device_id)
    );
    CREATE TABLE IF NOT EXISTS proactive_local_cli_consumed (
      action_generation TEXT PRIMARY KEY,
      peer TEXT NOT NULL,
      task TEXT NOT NULL,
      user_id TEXT NOT NULL,
      workspace_id TEXT NOT NULL,
      device_id TEXT NOT NULL,
      runtime TEXT NOT NULL,
      target_dir TEXT NOT NULL,
      session_id TEXT NOT NULL DEFAULT '',
      consumed_at INTEGER NOT NULL
    );
  `);
  const columns = db.prepare("PRAGMA table_info(proactive_local_cli_consumed)").all() as { name: string }[];
  if (!columns.some((column) => column.name === "session_id"))
    db.exec("ALTER TABLE proactive_local_cli_consumed ADD COLUMN session_id TEXT NOT NULL DEFAULT ''");
}

/// What the gate admits: the runtime and the directory (its real path) the Session runs in, and the generation and
/// binding it uses; or, for this very launch asked again, the Session it made (`replaySessionId`), which is the whole
/// answer: no other Session is made for it.
export type LocalCliAdmission = {
  runtime: LocalCliRuntime;
  cwd: string;
  generation: string;
  binding: LocalCliBinding;
  replaySessionId: string | null;
};

export type LocalCliChoice = { runtime: LocalCliRuntime; target_dir: string };

/// Whose account a launch of a runtime runs on here: a profile the Workspace lent this station (`workspace`, its
/// quota), this computer's own sign-in of the CLI (`local_cli`, the person's), a model server set up on this computer
/// (`local_model`), or one of several (`mixed`: the pool picks among them per Session, sessions/accounts.ts).
export type LocalCliAccountSource = "workspace" | "local_cli" | "local_model" | "mixed";

/// Whether a launch of a runtime could run here now, and on whose account (null when it could not).
export type LocalCliRunnable = { available: boolean; account_source: LocalCliAccountSource | null };

/// What a look at whether a runtime could run here is for, which decides what a sign-in read asynchronously
/// (`AsyncSignIn`) counts as there: what the person is shown (`show`), or the decision to record a run without a
/// dialog (`record`, with whether this request's own read of it ended within the request's wait: `readInTime`).
export type LocalCliRunnableUse = { purpose: "show" } | { purpose: "record"; readInTime: boolean };
export const SHOW_RUNNABLE: LocalCliRunnableUse = { purpose: "show" };

/// A switch, with whether its runtime could run here now and on whose account (`localCliRunsHere`): what the person's
/// dialog greys out and says.
export type LocalCliPreference = { runtime: LocalCliRuntime; enabled: boolean; updated_at_ms: number } & LocalCliRunnable;

/// What a launch of `runtime` could run on here, from the profiles its Workspace's Sessions may run on here: the
/// account path every Task of that Workspace takes (`hub.accounts.candidates(runtime, host)`, accounts/sources.ts
/// `eligible` for its desktop connection: the profiles the Workspace lent, and this computer's own profiles it enabled
/// there). The CLI must be installed here whatever the account; this computer's own sign-in counts only while it is
/// signed in. For DeepSeek Harness both are read now (`dsh` on the PATH; `DEEPSEEK_API_KEY` or `~/.dsh`,
/// agents/dsh.ts `dshSignedIn`); for Antigravity, `agy` on the PATH, and its sign-in as `AsyncSignIn.signedIn` counts
/// it for `use` (it lives in the OS keyring, read asynchronously); Claude Code, Codex and Cursor count as they are
/// (asking their CLI is too slow for this read; Settings shows their sign-in). It says what the dialog offers, and
/// whether the remembered choice holds (so whether a run without a dialog is recorded); the gate's authority is the
/// person's switch and confirmation, and a launch nothing here can run is refused when its Session is made.
export function localCliRunsHere(
  profiles: readonly { id?: unknown; credential?: unknown; share?: unknown }[],
  runtime: LocalCliRuntime,
  here: { installed(runtime: LocalCliRuntime): boolean; signedIn(runtime: LocalCliRuntime, use: LocalCliRunnableUse): boolean },
  use: LocalCliRunnableUse,
): LocalCliRunnable {
  if (!here.installed(runtime)) return { available: false, account_source: null };
  const sources = new Set<Exclude<LocalCliAccountSource, "mixed">>();
  for (const p of profiles) {
    const lent = p.share !== null && typeof p.share === "object" && (p.share as { borrowed?: unknown }).borrowed === true;
    if (lent) sources.add("workspace");
    else if (p.credential === "machine") {
      if (here.signedIn(runtime, use)) sources.add("local_cli");
    } else sources.add("local_model");
  }
  if (sources.size === 0) return { available: false, account_source: null };
  return { available: true, account_source: sources.size > 1 ? "mixed" : [...sources][0]! };
}

/// How long a sign-in read asynchronously counts, for the synchronous checks of the requests after it.
export const ASYNC_SIGN_IN_FRESH_MS = 30_000;
/// How long a local admin request waits for that read: well within the 3 s the desktop app gives the whole request.
export const ASYNC_SIGN_IN_WAIT_MS = 1_000;

/// A runtime's sign-in that can only be read asynchronously (Antigravity's, in its sign-in file or the OS keyring), for
/// the synchronous checks of a local admin request (`localCliRunsHere`, inside the transaction that records a run
/// without a dialog). It is read again before each request but a revoke (`LocalCliConsent.refreshRunnable`), one read
/// at a time: a request that comes while a read is under way waits for that one. Each request has its own deadline,
/// `ASYNC_SIGN_IN_WAIT_MS` after it asked on the monotonic clock: it waits no longer than that (`wait`, called off once
/// the read ends), and `refresh` says whether the read it waited for ended strictly before that deadline (a read that
/// held up the event loop past it does not, whenever its result is seen). A read that ends late still replaces the last
/// one. What a read counts as is decided here alone (`signedIn`): shown to the person, the last read while it is no
/// more than `ASYNC_SIGN_IN_FRESH_MS` old; for recording a run without a dialog, only a read that ended within this
/// request's own deadline, so with none Antigravity is not signed in for that decision (`confirmation_required`), never
/// let through on an older read. Never read, or unreadable, it is not signed in.
export class AsyncSignIn {
  private last: { signedIn: boolean; at: number } | null = null;
  /// The read under way, resolved with when it ended on the monotonic clock.
  private reading: Promise<number> | null = null;
  private readonly read: () => Promise<boolean>;
  private readonly now: () => number;
  private readonly wait: (ms: number, done: () => void) => () => void;
  private readonly monotonicNow: () => number;
  /// `now`: the time a read is kept at, for its freshness. `wait`: calls `done` once `ms` have passed, unless called off
  /// first (the function returned). `monotonicNow`: milliseconds on a clock that only goes forward, for the deadlines.
  constructor(
    read: () => Promise<boolean>,
    now: () => number,
    wait: (ms: number, done: () => void) => () => void = wall.after,
    monotonicNow: () => number = () => Number(liveClock.monotonicTimeNanosUnsafe() / 1_000_000n),
  ) {
    this.read = read;
    this.now = now;
    this.wait = wait;
    this.monotonicNow = monotonicNow;
  }
  /// Reads the sign-in again, or joins the read under way: true when that read ended strictly before this call's own
  /// deadline.
  refresh(): Promise<boolean> {
    const deadline = this.monotonicNow() + ASYNC_SIGN_IN_WAIT_MS;
    // Begun on a later tick, so that a read that throws or blocks at once is begun after this call's deadline is set.
    const reading = (this.reading ??= Promise.resolve()
      .then(() => this.read())
      .catch(() => false)
      .then((signedIn) => {
        const endedAt = this.monotonicNow();
        this.last = { signedIn, at: this.now() };
        return endedAt;
      })
      .finally(() => {
        this.reading = null;
      }));
    return new Promise<boolean>((resolve) => {
      const stop = this.wait(ASYNC_SIGN_IN_WAIT_MS, () => resolve(false));
      void reading.then((endedAt) => {
        stop();
        resolve(endedAt < deadline);
      });
    });
  }
  signedIn(use: LocalCliRunnableUse): boolean {
    if (use.purpose === "record" && !use.readInTime) return false;
    return this.last !== null && this.last.signedIn && this.now() - this.last.at <= ASYNC_SIGN_IN_FRESH_MS;
  }
}

/// At most this many confirmations are kept; the oldest ended ones go first.
const MAX_CONFIRMATIONS = 256;

/// One account's records on one device of one workspace: the persistent scope of the switches and the choice.
export type LocalCliScope = { user_id: string; workspace_id: string; device_id: string };

/// Everything the desktop app shows of a scope, as this station holds it now, with its revision: every answer carries it.
export type LocalCliState = { preferences: LocalCliPreference[]; choice: LocalCliChoice | null; revision: number };

export class LocalCliConsent {
  private readonly db: DatabaseSync;
  private readonly now: () => number;
  private readonly realDir: (path: string) => string | null;
  private readonly runsHere: (workspace_id: string, runtime: LocalCliRuntime, use: LocalCliRunnableUse) => LocalCliRunnable;
  private readonly refresh: () => Promise<boolean>;

  /// `runsHere`: whether a launch of a runtime for a Workspace could run here now, and on whose account, for `use`
  /// (`localCliRunsHere`); every one, on no account named, where nothing says (the task.invite gate's own instance,
  /// which answers no view). `refresh`: reads again what `runsHere` reads asynchronously, true when it ended in time.
  constructor(
    db: DatabaseSync,
    now: () => number,
    realDir: (path: string) => string | null = realDirectory,
    runsHere: (workspace_id: string, runtime: LocalCliRuntime, use: LocalCliRunnableUse) => LocalCliRunnable = () => ({
      available: true,
      account_source: null,
    }),
    refresh: () => Promise<boolean> = async () => false,
  ) {
    this.db = db;
    this.now = now;
    this.realDir = realDir;
    this.runsHere = runsHere;
    this.refresh = refresh;
    ensureLocalCliTables(db);
  }

  /// Reads again what `runsHere` can only read asynchronously (a sign-in in the OS keyring): before each local admin
  /// request but a revoke (`AsyncSignIn`, at most `ASYNC_SIGN_IN_WAIT_MS`). True when this request's read ended within
  /// that wait: what the request hands on to `recordConfirmation`.
  refreshRunnable(): Promise<boolean> {
    return this.refresh();
  }

  /// Everything the desktop app shows of a scope, as held now: every runtime this station knows.
  state(scope: LocalCliScope): LocalCliState {
    return {
      preferences: this.preferences(scope.user_id, scope.workspace_id, scope.device_id),
      choice: this.choice(scope.user_id, scope.workspace_id, scope.device_id),
      revision: this.revision(scope),
    };
  }

  /// The scope's revision: one more with every successful grant or revoke (0 before any).
  revision(scope: LocalCliScope): number {
    const row = this.db
      .prepare("SELECT revision FROM proactive_local_cli_revisions WHERE user_id = ? AND workspace_id = ? AND device_id = ?")
      .get(scope.user_id, scope.workspace_id, scope.device_id) as { revision: number } | undefined;
    return row?.revision ?? 0;
  }

  private bump(scope: LocalCliScope): void {
    this.db
      .prepare(
        `INSERT INTO proactive_local_cli_revisions (user_id, workspace_id, device_id, revision) VALUES (?, ?, ?, 1)
         ON CONFLICT (user_id, workspace_id, device_id) DO UPDATE SET revision = revision + 1`,
      )
      .run(scope.user_id, scope.workspace_id, scope.device_id);
  }

  /// REQ-GOV-05's grant check. Threat: a grant the desktop app sent and gave up on (no answer in time) reaching this
  /// station after a revoke, say a Save landing after the Forget that followed it, or a switch's "on" after its "off",
  /// which would quietly bring back what the person withdrew. Authority for the expected value: this station's own
  /// revision of the scope (`revision`), which every successful grant or revoke moves; a grant names the revision the
  /// app held when the person made it. Checked here, in the transaction that would write it. Fail-closed result: a grant
  /// made against another revision is refused (`stale_write`) and nothing of it is kept; the app shows what this
  /// station holds, and the person grants again if they still want to. A revoke is never refused for its revision: a
  /// late one only withdraws more. So once a revoke succeeded, only a grant the person made after seeing it restores
  /// what it withdrew, across restarts of either side.
  private grantable(scope: LocalCliScope, input: Json): void {
    const revision = input?.revision;
    if (typeof revision !== "number" || !Number.isSafeInteger(revision) || revision < 0)
      throw new LocalCliRefusal(400, "bad_request", "a grant names the revision it was made against");
    if (revision !== this.revision(scope)) throw new LocalCliRefusal(409, "stale_write", "the scope changed since this grant was made");
  }

  /// `work` in one IMMEDIATE transaction: all of it, or none.
  private transaction<T>(work: () => T): T {
    this.db.exec("BEGIN IMMEDIATE");
    try {
      const done = work();
      this.db.exec("COMMIT");
      return done;
    } catch (e) {
      try {
        this.db.exec("ROLLBACK");
      } catch {}
      throw e;
    }
  }

  /// The choice remembered for this account, workspace and device, while it holds: its runtime's switch is on, its
  /// runtime could run here, and its directory still resolves to the same place. Null otherwise (the dialog asks
  /// again).
  choice(user_id: string, workspace_id: string, device_id: string): LocalCliChoice | null {
    const held = this.storedChoice(user_id, workspace_id, device_id, SHOW_RUNNABLE);
    if (!held || this.realDir(held.target_dir) !== held.target_dir) return null;
    return held;
  }

  /// The choice remembered, while its runtime's switch is on and its runtime could run here (for `use`): what is
  /// stored, with no look at the file system (its directory is the caller's to resolve).
  private storedChoice(user_id: string, workspace_id: string, device_id: string, use: LocalCliRunnableUse): LocalCliChoice | null {
    const row = this.db
      .prepare("SELECT runtime, target_dir FROM proactive_local_cli_choices WHERE user_id = ? AND workspace_id = ? AND device_id = ?")
      .get(user_id, workspace_id, device_id) as { runtime: string; target_dir: string } | undefined;
    const runtime = runtimeOf(row?.runtime);
    if (!row || !runtime) return null;
    if (!this.enabled({ user_id, workspace_id, device_id, runtime, target_dir: row.target_dir })) return null;
    if (!this.runsHere(workspace_id, runtime, use).available) return null;
    return { runtime, target_dir: row.target_dir };
  }

  /// Remembers the person's choice (their Run in the dialog, or Settings), a grant: the directory as its real path.
  setChoice(input: Json): LocalCliChoice {
    const user_id = field(input, "user_id");
    const workspace_id = field(input, "workspace_id");
    const device_id = field(input, "device_id");
    const runtime = runtimeOf(input?.runtime);
    const target_dir = field(input, "target_dir", MAX_DIR);
    if (!user_id || !workspace_id || !device_id || !runtime || !target_dir)
      throw new LocalCliRefusal(400, "bad_request", "user_id, workspace_id, device_id, runtime and target_dir are required");
    const scope = { user_id, workspace_id, device_id };
    return this.transaction(() => {
      this.grantable(scope, input);
      const dir = this.realDir(target_dir);
      if (dir === null) throw new LocalCliRefusal(409, "target_dir_missing", "the working directory is not a directory");
      this.db
        .prepare(
          `INSERT INTO proactive_local_cli_choices (user_id, workspace_id, device_id, runtime, target_dir, updated_at)
             VALUES (?, ?, ?, ?, ?, ?)
           ON CONFLICT (user_id, workspace_id, device_id) DO UPDATE SET runtime = excluded.runtime, target_dir = excluded.target_dir, updated_at = excluded.updated_at`,
        )
        .run(user_id, workspace_id, device_id, runtime, dir, this.now());
      this.bump(scope);
      return { runtime, target_dir: dir };
    });
  }

  /// Forgets the choice, a revoke: every launch asks again. Never refused for its revision; it moves the revision even
  /// when nothing was remembered.
  clearChoice(user_id: string, workspace_id: string, device_id: string): void {
    this.transaction(() => {
      this.db.prepare("DELETE FROM proactive_local_cli_choices WHERE user_id = ? AND workspace_id = ? AND device_id = ?").run(user_id, workspace_id, device_id);
      this.bump({ user_id, workspace_id, device_id });
    });
  }

  /// The person's switches for this account, workspace and device; a runtime never set is off.
  preferences(user_id: string, workspace_id: string, device_id: string): LocalCliPreference[] {
    const rows = this.db
      .prepare("SELECT runtime, enabled, updated_at FROM proactive_local_cli_preferences WHERE user_id = ? AND workspace_id = ? AND device_id = ?")
      .all(user_id, workspace_id, device_id) as { runtime: string; enabled: number; updated_at: number }[];
    return LOCAL_CLI_RUNTIMES.map((runtime) => {
      const row = rows.find((r) => r.runtime === runtime);
      return { runtime, enabled: row?.enabled === 1, updated_at_ms: row?.updated_at ?? 0, ...this.runsHere(workspace_id, runtime, SHOW_RUNNABLE) };
    });
  }

  /// Turns a switch on (a grant: it names its revision) or off (a revoke: never refused for its revision; it ends every
  /// confirmation not used yet under it). Either moves the revision, even when the switch already was so.
  setPreference(input: Json): LocalCliPreference {
    const user_id = field(input, "user_id");
    const workspace_id = field(input, "workspace_id");
    const device_id = field(input, "device_id");
    const runtime = runtimeOf(input?.runtime);
    if (!user_id || !workspace_id || !device_id || !runtime || typeof input?.enabled !== "boolean")
      throw new LocalCliRefusal(400, "bad_request", "user_id, workspace_id, device_id, runtime and enabled are required");
    const scope = { user_id, workspace_id, device_id };
    const enabled: boolean = input.enabled;
    const at = this.now();
    this.transaction(() => {
      if (enabled) this.grantable(scope, input);
      this.db
        .prepare(
          `INSERT INTO proactive_local_cli_preferences (user_id, workspace_id, device_id, runtime, enabled, updated_at)
             VALUES (?, ?, ?, ?, ?, ?)
           ON CONFLICT (user_id, workspace_id, device_id, runtime) DO UPDATE SET enabled = excluded.enabled, updated_at = excluded.updated_at`,
        )
        .run(user_id, workspace_id, device_id, runtime, enabled ? 1 : 0, at);
      if (!enabled)
        this.db
          .prepare("DELETE FROM proactive_local_cli_confirmations WHERE user_id = ? AND workspace_id = ? AND device_id = ? AND runtime = ?")
          .run(user_id, workspace_id, device_id, runtime);
      this.bump(scope);
    });
    return { runtime, enabled, updated_at_ms: at, ...this.runsHere(workspace_id, runtime, SHOW_RUNNABLE) };
  }

  /// Records the person's confirmation of one launch (local admin interface): `{ action_generation, expires_at_ms,
  /// binding, remembered? }`. Refused while the switch is off, for a directory that is not one now, for a time already
  /// past, and for a generation already recorded with another binding. `remembered`: a launch with no dialog, with the
  /// choice the person remembered; it is recorded only if that same choice holds here now (its switch on, its runtime
  /// able to run here, its directory there), read first in this same transaction: otherwise, whatever no longer holds,
  /// `confirmation_required`, and the dialog asks. This is the run-without-asking decision: the desktop app's copy
  /// only says whether to try. What a sign-in read asynchronously counts as in it is this request's own read alone:
  /// `readInTime`, what `refreshRunnable` said for this request (`AsyncSignIn.signedIn`). A confirmation names no
  /// revision: its generation is used once, and a late one is used by no one.
  recordConfirmation(input: Json, readInTime: boolean): { ok: true } {
    const generation = field(input, "action_generation", 256);
    const binding = bindingOf(input?.binding);
    const expires = input?.expires_at_ms;
    if (!generation || !binding || typeof expires !== "number" || !Number.isSafeInteger(expires))
      throw new LocalCliRefusal(400, "bad_request", "action_generation, expires_at_ms and a whole binding are required");
    const use: LocalCliRunnableUse = { purpose: "record", readInTime };
    return this.transaction(() => this.recordConfirmationNow(generation, binding, expires, input?.remembered === true, use));
  }

  /// The directory is resolved once, here, and that one answer is what the remembered choice is compared with and what is
  /// recorded: a directory that stops resolving meanwhile cannot turn a run without a dialog into another refusal.
  private recordConfirmationNow(generation: string, binding: LocalCliBinding, expires: number, remembered: boolean, use: LocalCliRunnableUse): { ok: true } {
    const dir = this.realDir(binding.target_dir);
    if (remembered) {
      const held = this.storedChoice(binding.user_id, binding.workspace_id, binding.device_id, use);
      if (dir === null || !held || held.runtime !== binding.runtime || held.target_dir !== dir)
        throw new LocalCliRefusal(409, "confirmation_required", "the remembered choice does not hold as this one now");
    }
    const now = this.now();
    if (expires <= now) throw new LocalCliRefusal(409, "expired", "the confirmation has already ended");
    if (!this.enabled(binding)) throw new LocalCliRefusal(409, "local_cli_preference_disabled", "the runtime is not allowed on this computer");
    if (dir === null) throw new LocalCliRefusal(409, "target_dir_missing", "the working directory is not a directory");
    const until = Math.min(expires, now + MAX_CONFIRMATION_MS);
    if (this.db.prepare("SELECT 1 FROM proactive_local_cli_consumed WHERE action_generation = ?").get(generation))
      throw new LocalCliRefusal(409, "generation_used", "the generation already started a launch");
    const known = this.confirmation(generation);
    if (known) {
      if (!sameBinding(known, { ...binding, target_dir: dir })) throw new LocalCliRefusal(409, "generation_conflict", "the generation is recorded for another launch");
      return { ok: true };
    }
    this.db
      .prepare(
        `INSERT INTO proactive_local_cli_confirmations
           (action_generation, user_id, workspace_id, device_id, runtime, target_dir, expires_at, recorded_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
      )
      .run(generation, binding.user_id, binding.workspace_id, binding.device_id, binding.runtime, dir, until, now);
    this.prune(now);
    return { ok: true };
  }

  /// Checks a task.invite's `start` from `peer` for Task `task` before anything is written or started, reading only:
  /// null when it asks for no local launch; what may start, or the Session this very launch already made
  /// (`replaySessionId`); it throws the refusal. A used generation answers only the same peer, Task and binding, and
  /// only with the Session it made while that Session is still in the Task's thread here (`threadSessions`); with it
  /// gone the generation is spent, and a new launch needs a new confirmation (and the switch on).
  prepare(peer: string, task: string, start: Json, threadSessions: readonly string[]): LocalCliAdmission | null {
    if (!asksForLocalCli(start)) return null;
    const gate = start?.proactive_local_cli;
    if (gate === null || typeof gate !== "object" || Array.isArray(gate)) return refuse("the launch was not confirmed");
    const generation = field(gate, "action_generation", 256);
    if (!generation) return refuse("no action generation");
    const binding = bindingOf(gate);
    if (!binding) return refuse("the launch binding is incomplete");
    const asked = typeof start?.runtime === "string" && start.runtime !== "" ? start.runtime : binding.runtime;
    if (asked !== binding.runtime) return refuse("the runtime differs from the confirmed one");
    const dir = this.realDir(binding.target_dir);
    if (dir === null) return refuse("the working directory is not a directory");
    if (typeof start?.cwd === "string" && start.cwd !== "" && this.realDir(start.cwd) !== dir) return refuse("the working directory differs from the confirmed one");
    const bound = { ...binding, target_dir: dir };
    const admission = { runtime: binding.runtime, cwd: dir, generation, binding: bound };

    const used = this.consumed(generation);
    if (used) {
      // The same invite asked again while the Session it made is here: that Session. Anything else is a reuse.
      if (used.peer !== peer || used.task !== task || !sameBinding(used, bound)) return refuse("the action generation was used for another launch");
      if (used.session_id !== "" && threadSessions.includes(used.session_id)) return { ...admission, replaySessionId: used.session_id };
      return refuse("the action generation was used, and its Session is gone: confirm the launch again");
    }
    if (!this.enabled(binding)) return refuse("the runtime is not allowed on this computer");
    const confirmed = this.confirmation(generation);
    if (!confirmed) return refuse("the launch was not confirmed on this computer");
    if (!sameBinding(confirmed, bound)) return refuse("the launch differs from the confirmed one");
    if (confirmed.expires_at <= this.now()) return refuse("the confirmation has ended");
    return { ...admission, replaySessionId: null };
  }

  /// Uses the generation of a prepared launch: called inside the SQLite transaction that makes its Session
  /// (Store.openTaskSessionAtomic), so the generation is used exactly when the Session exists, and both or neither
  /// stay. Checked once more there: a generation another launch used in between refuses (and rolls the Session back).
  commit(peer: string, task: string, admission: LocalCliAdmission, sessionId: string): void {
    if (admission.replaySessionId !== null) return;
    // Used in between (another invite of the same launch, say): never twice.
    if (this.consumed(admission.generation)) refuse("the action generation was used for another launch");
    const confirmed = this.confirmation(admission.generation);
    if (!confirmed || !sameBinding(confirmed, admission.binding) || confirmed.expires_at <= this.now()) refuse("the launch was not confirmed on this computer");
    const b = admission.binding;
    this.db
      .prepare(
        `INSERT INTO proactive_local_cli_consumed
           (action_generation, peer, task, user_id, workspace_id, device_id, runtime, target_dir, session_id, consumed_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      )
      .run(admission.generation, peer, task, b.user_id, b.workspace_id, b.device_id, b.runtime, b.target_dir, sessionId, this.now());
    this.db.prepare("DELETE FROM proactive_local_cli_confirmations WHERE action_generation = ?").run(admission.generation);
  }

  /// `commit` in a transaction of its own: for a launch admitted onto a Session that was already here.
  commitAlone(peer: string, task: string, admission: LocalCliAdmission, sessionId: string): void {
    if (admission.replaySessionId !== null) return;
    this.db.exec("BEGIN IMMEDIATE");
    try {
      this.commit(peer, task, admission, sessionId);
      this.db.exec("COMMIT");
    } catch (e) {
      try {
        this.db.exec("ROLLBACK");
      } catch {}
      throw e;
    }
  }

  private consumed(generation: string) {
    return this.db.prepare("SELECT * FROM proactive_local_cli_consumed WHERE action_generation = ?").get(generation) as
      | (LocalCliBinding & { peer: string; task: string; session_id: string })
      | undefined;
  }

  private enabled(b: LocalCliBinding): boolean {
    const row = this.db
      .prepare("SELECT enabled FROM proactive_local_cli_preferences WHERE user_id = ? AND workspace_id = ? AND device_id = ? AND runtime = ?")
      .get(b.user_id, b.workspace_id, b.device_id, b.runtime) as { enabled: number } | undefined;
    return row?.enabled === 1;
  }

  private confirmation(generation: string) {
    return this.db.prepare("SELECT * FROM proactive_local_cli_confirmations WHERE action_generation = ?").get(generation) as
      | (LocalCliBinding & { expires_at: number })
      | undefined;
  }

  private prune(now: number) {
    this.db.prepare("DELETE FROM proactive_local_cli_confirmations WHERE expires_at <= ?").run(now);
    this.db
      .prepare(
        `DELETE FROM proactive_local_cli_confirmations WHERE action_generation IN (
           SELECT action_generation FROM proactive_local_cli_confirmations ORDER BY recorded_at DESC LIMIT -1 OFFSET ?)`,
      )
      .run(MAX_CONFIRMATIONS);
  }
}

function sameBinding(a: LocalCliBinding, b: LocalCliBinding): boolean {
  return (
    a.user_id === b.user_id &&
    a.workspace_id === b.workspace_id &&
    a.device_id === b.device_id &&
    a.runtime === b.runtime &&
    a.target_dir === b.target_dir
  );
}
