#!/usr/bin/env python3
"""Bidirectional Node <-> Pion parity harness for Wave S2b `station_store`.

Verifies against real temporary SQLite files and real `.jsonl.zst` archives:
  1. Node writes -> Pion opens & reads without mutating schema `shape(path)`, reads
     identical sessions/threads/entries/deliveries/reads, and decompresses Node's zstd archive.
  2. Pion writes -> Node opens & reads, `shape(path)` matches a fresh Node DB line-for-line,
     reads identical rows, and Node decompresses Pion's zstd archive byte-for-byte.
  3. Version refusal (`user_version=11` and `13`) and legacy v12 in-place column upgrade
     (all 11 `add_*_columns` + `task_arrival_slots`/`task_arrival_counts` rebuild).
  4. Negative / fault-injection checks (corrupt zstd payload, invalid entry kind, shape diff).

Supports `--no-node` for CI runners without the Node store tree checked out (e.g. Windows sparse checkout).
"""

from __future__ import annotations

import argparse
import difflib
import json
import os
import random
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[4]
STATION_DIR = REPO_ROOT / "systems" / "station"

# Exact expected canonical schema object counts for `--no-node` sanity checks.
EXPECTED_USER_VERSION = 12
REQUIRED_TABLES = {
    "sessions",
    "threads",
    "thread_sessions",
    "entries",
    "deliveries",
    "reads",
    "turns",
    "jobs",
    "task_sessions",
    "tasks_elsewhere",
    "task_arrivals",
    "task_arrival_slots",
    "task_arrival_counts",
    "task_session_slots",
    "task_slot_deliveries",
    "task_session_claims",
    "task_revoked_claims",
    "entry_ts_index",
    "task_index",
    "stats_index",
}

NODE_HELPER_JS = r"""
import { registerHooks } from "node:module";
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { zstdDecompressSync } from "node:zlib";

const storeDir = process.env.S2B_STORE_DIR;
if (!storeDir) throw new Error("missing S2B_STORE_DIR");

registerHooks({
  resolve(specifier, ctx, next) {
    if (specifier === "../ops/fibers.ts" && ctx.parentURL?.endsWith("/store/store.ts")) {
      return {
        shortCircuit: true,
        url: "data:text/javascript,export const liveClock = { currentTimeMillisUnsafe: () => 0 };",
      };
    }
    return next(specifier, ctx);
  },
});

const storeMod = await import(pathToFileURL(`${storeDir}/store.ts`).href);
const archMod = await import(pathToFileURL(`${storeDir}/archive.ts`).href);
const schemaMod = await import(pathToFileURL(`${storeDir}/schema.ts`).href);
const { Store, MANUAL } = storeMod;
const { readArchive, writeCompressed, archiveText, entryJson, archivedEntry, readArchiveBackwards } = archMod;
const { arrivalTargetSlots } = schemaMod;

const inputText = readFileSync(0, "utf8");
let nowMs = 1700000000000;
const clock = { currentTimeMillisUnsafe: () => nowMs };
const stores = new Map();

function ok(extra = {}) {
  return JSON.stringify({ ok: true, ...extra });
}
function fail(err) {
  const msg = err instanceof Error ? err.message : String(err);
  return JSON.stringify({ ok: false, message: msg });
}

for (const rawLine of inputText.split("\n")) {
  const line = rawLine.endsWith("\r") ? rawLine.slice(0, -1) : rawLine;
  if (!line.trim()) continue;
  let cmd;
  try {
    cmd = JSON.parse(line);
  } catch (e) {
    console.log(fail(e));
    continue;
  }
  try {
    const op = cmd.op;
    const handle = typeof cmd.handle === "string" && cmd.handle.length > 0 ? cmd.handle : "default";
    let store = stores.get(handle) ?? null;
    if (op === "set_now") {
      nowMs = cmd.now_ms;
      console.log(ok({ nowMs }));
    } else if (op === "open") {
      if (store) { store.close(); stores.delete(handle); }
      if (typeof cmd.now_ms === "number") nowMs = cmd.now_ms;
      store = Store.open(cmd.path, cmd.archive_dir ?? null, clock);
      stores.set(handle, store);
      console.log(ok({ archiveDir: store.archiveDir() }));
    } else if (op === "close") {
      if (store) { store.close(); stores.delete(handle); }
      console.log(ok());
    } else if (op === "write_archive") {
      const entries = cmd.entries.map((e) => archivedEntry(e));
      const jsonl = archiveText(entries);
      writeCompressed(cmd.path, jsonl);
      console.log(ok({ jsonl }));
    } else if (op === "read_archive") {
      const entries = readArchive(cmd.path);
      const rawJsonl = zstdDecompressSync(readFileSync(cmd.path)).toString("utf8");
      console.log(ok({
        entries: entries.map((e) => entryJson(e)),
        jsonl: archiveText(entries),
        rawJsonl,
      }));
    } else if (op === "read_archive_backwards") {
      const page = readArchiveBackwards(cmd.path, cmd.before_n, cmd.max_decode);
      console.log(ok({
        entries: page.entries.map((e) => entryJson(e)),
        decoded: page.decoded,
        exhausted: page.exhausted,
        scannedMinN: page.scannedMinN,
      }));
    } else if (op === "path_exists") {
      const { existsSync } = await import("node:fs");
      console.log(ok({ exists: existsSync(cmd.path) }));
    } else if (op === "arrival_target_slots") {
      console.log(ok({ slots: arrivalTargetSlots(cmd.message) }));
    } else if (!store) {
      console.log(fail("store is not open"));
    } else if (op === "insert_session") {
      store.insertSession(cmd);
      console.log(ok());
    } else if (op === "get_session") {
      console.log(ok({ session: store.getSession(cmd.key) }));
    } else if (op === "session_by_token") {
      console.log(ok({ session: store.sessionByToken(cmd.token) }));
    } else if (op === "list_sessions") {
      console.log(ok({ sessions: store.listSessions() }));
    } else if (op === "set_session_profile") {
      store.setSessionProfile(cmd.key, cmd.profile, !!cmd.pinned);
      console.log(ok());
    } else if (op === "set_session_model") {
      store.setSessionModel(cmd.key, cmd.model ?? null, cmd.effort ?? null);
      console.log(ok());
    } else if (op === "set_session_fast") {
      store.setSessionFast(cmd.key, cmd.fast ?? null);
      console.log(ok());
    } else if (op === "set_title") {
      store.setTitle(cmd.key, cmd.title ?? null);
      console.log(ok());
    } else if (op === "set_running") {
      store.setRunning(cmd.key, !!cmd.running);
      console.log(ok());
    } else if (op === "set_archived") {
      store.setArchived(cmd.key, !!cmd.archived, cmd.by ?? MANUAL);
      console.log(ok());
    } else if (op === "open_thread") {
      const t = store.openThreadOf(
        cmd.surface, cmd.channel, cmd.threadTs, cmd.title ?? null, cmd.createdBy ?? null, cmd.home ?? null,
      );
      console.log(ok({ thread: t }));
    } else if (op === "get_thread") {
      console.log(ok({ thread: store.getThread(cmd.id) }));
    } else if (op === "list_threads") {
      const rows = store.db.prepare("SELECT * FROM threads ORDER BY id").all();
      const threads = rows.map((r) => store.getThread(r.id));
      console.log(ok({ threads }));
    } else if (op === "join_thread") {
      console.log(ok({ joined: store.joinThread(cmd.thread, cmd.session, cmd.connect) }));
    } else if (op === "leave_thread") {
      console.log(ok({ left: store.leaveThread(cmd.thread, cmd.session) }));
    } else if (op === "thread_sessions") {
      console.log(ok({ memberships: store.threadSessions(cmd.thread) }));
    } else if (op === "set_thread_hidden") {
      store.setThreadHidden(cmd.thread, !!cmd.hidden, cmd.by ?? MANUAL);
      console.log(ok());
    } else if (op === "is_thread_archived") {
      console.log(ok({ archived: store.isThreadArchived(cmd.thread) }));
    } else if (op === "insert_message") {
      const [n, fresh] = store.insertMessage(cmd);
      console.log(ok({ n, fresh }));
    } else if (op === "edit_message") {
      const tid = store.editMessage(cmd.surface, cmd.channel, cmd.threadTs, cmd.ts, cmd.text);
      console.log(ok({ thread: tid }));
    } else if (op === "entries_after") {
      const rows = store.entriesAfter(cmd.thread, cmd.n ?? 0);
      console.log(ok({ entries: rows.map((e) => entryJson(e)) }));
    } else if (op === "messages_before") {
      console.log(ok({ messages: store.messagesBefore(cmd.thread, cmd.n ?? null, cmd.limit ?? 100) }));
    } else if (op === "last_message") {
      console.log(ok({ message: store.lastMessage(cmd.thread) }));
    } else if (op === "entry_n_by_ts") {
      console.log(ok({ n: store.entryNByTs(cmd.thread, cmd.ts) }));
    } else if (op === "deliver") {
      console.log(ok({ added: store.deliver(cmd.thread, cmd.n, cmd.sessions) }));
    } else if (op === "pending_messages") {
      console.log(ok({ pending: store.pendingMessages(cmd.session) }));
    } else if (op === "mark_delivered") {
      store.markDelivered(cmd.session, cmd.messages);
      console.log(ok());
    } else if (op === "mark_undelivered") {
      store.markUndelivered(cmd.session, cmd.messages);
      console.log(ok());
    } else if (op === "read_position") {
      console.log(ok({ n: store.readPosition(cmd.viewer, cmd.thread) }));
    } else if (op === "set_read") {
      console.log(ok({ n: store.setRead(cmd.viewer, cmd.thread, cmd.n) }));
    } else {
      console.log(fail(`unknown op: ${op}`));
    }
  } catch (e) {
    console.log(fail(e));
  }
}
for (const s of stores.values()) {
  try { s.close(); } catch {}
}
"""


def run_probe(probe_bin: str, commands: list[dict[str, Any]]) -> list[dict[str, Any]]:
    payload = "\n".join(json.dumps(c, separators=(",", ":")) for c in commands) + "\n"
    env = dict(os.environ)
    proc = subprocess.run(
        [probe_bin],
        input=payload,
        text=True,
        encoding="utf-8",
        capture_output=True,
        env=env,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"store_s2b_probe exited {proc.returncode}:\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
        )
    lines = [l for l in proc.stdout.splitlines() if l.strip()]
    if len(lines) != len(commands):
        raise RuntimeError(
            f"store_s2b_probe returned {len(lines)} lines for {len(commands)} commands:\n{proc.stdout}\n{proc.stderr}"
        )
    return [json.loads(l) for l in lines]


def run_node(commands: list[dict[str, Any]]) -> list[dict[str, Any]]:
    payload = "\n".join(json.dumps(c, separators=(",", ":")) for c in commands) + "\n"
    env = dict(os.environ)
    env["S2B_STORE_DIR"] = str(STATION_DIR / "src" / "store")
    proc = subprocess.run(
        ["node", "--input-type=module", "-e", NODE_HELPER_JS],
        input=payload,
        text=True,
        encoding="utf-8",
        capture_output=True,
        env=env,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"node helper exited {proc.returncode}:\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
        )
    lines = [l for l in proc.stdout.splitlines() if l.strip()]
    if len(lines) != len(commands):
        raise RuntimeError(
            f"node helper returned {len(lines)} lines for {len(commands)} commands:\n{proc.stdout}\n{proc.stderr}"
        )
    return [json.loads(l) for l in lines]


def db_shape(db_path: Path) -> list[str]:
    """Exact schema shape matching `store-compat.test.ts:shape` (without exclusions)."""
    conn = sqlite3.connect(f"{db_path.resolve().as_uri()}?mode=ro&immutable=1", uri=True)
    try:
        out: list[str] = []
        rows = conn.execute(
            "SELECT type, name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name"
        ).fetchall()
        for typ, name, sql in rows:
            out.append(f"{typ} {name}: {sql}")
            if typ == "table":
                cols = conn.execute(
                    f'SELECT name, type, "notnull", dflt_value, pk FROM pragma_table_info(\'{name}\')'
                ).fetchall()
                for cname, ctype, notnull, dflt, pk in cols:
                    dflt_str = "null" if dflt is None else str(dflt)
                    out.append(f"  {name}.{cname} {ctype} {notnull} {dflt_str} {pk}")
        ver = conn.execute("PRAGMA user_version").fetchone()[0]
        out.append(f"user_version {ver}")
        return out
    finally:
        conn.close()


def assert_shape_equal(label: str, left: list[str], right: list[str]) -> None:
    if left != right:
        diff = "\n".join(difflib.unified_diff(left, right, fromfile="expected", tofile="actual", lineterm=""))
        raise AssertionError(f"{label}: schema shape mismatch:\n{diff}")


def assert_eq(label: str, actual: Any, expected: Any) -> None:
    if actual != expected:
        raise AssertionError(
            f"{label}: mismatch\n  expected: {json.dumps(expected, ensure_ascii=False, sort_keys=True)}\n"
            f"  actual:   {json.dumps(actual, ensure_ascii=False, sort_keys=True)}"
        )


def build_scenario(seed: int) -> dict[str, Any]:
    rng = random.Random(seed)
    base_ms = 1735000000000 + rng.randint(0, 10000) * 1000
    tok1 = f"tok-{rng.randint(100000, 999999)}"
    tok2 = f"tok-{rng.randint(100000, 999999)}"
    return {
        "base_ms": base_ms,
        "s1": {
            "key": "sess-alpha",
            "connect": "ember",
            "scope": "thread",
            "title": "Alpha Session",
            "createdBy": "lin@example.com",
            "runtime": "claude",
            "profile": "default",
            "profilePinned": False,
            "model": "claude-sonnet-4-6",
            "effort": "high",
            "fast": True,
            "workspace": "/tmp/ws-alpha",
            "cwd": "/tmp/ws-alpha",
            "runtimeSessionId": "rt-alpha-1",
            "token": tok1,
            "createdAt": base_ms,
            "lastActiveAt": base_ms,
            "host": "salix:host-a",
        },
        "s2": {
            "key": "sess-beta",
            "connect": "slack-c1",
            "scope": "all",
            "title": None,
            "createdBy": "kai@example.com",
            "runtime": "codex",
            "profile": "pro",
            "profilePinned": True,
            "model": "gpt-6",
            "effort": "medium",
            "fast": False,
            "workspace": "/tmp/ws-beta",
            "cwd": None,
            "runtimeSessionId": None,
            "token": tok2,
            "createdAt": base_ms + 500,
            "lastActiveAt": base_ms + 500,
            "host": None,
        },
    }


def write_commands(db_path: Path, arch_dir: Path, sc: dict[str, Any]) -> list[dict[str, Any]]:
    t0 = sc["base_ms"]
    return [
        {"op": "open", "path": str(db_path), "archive_dir": str(arch_dir), "now_ms": t0},
        {"op": "insert_session", **sc["s1"]},
        {"op": "insert_session", **sc["s2"]},
        {"op": "set_now", "now_ms": t0 + 1000},
        {"op": "set_session_profile", "key": "sess-alpha", "profile": "work", "pinned": True},
        {"op": "set_session_model", "key": "sess-alpha", "model": "claude-opus-4-6", "effort": "max"},
        {"op": "set_session_fast", "key": "sess-alpha", "fast": False},
        {"op": "set_title", "key": "sess-alpha", "title": "Alpha Renamed"},
        {"op": "set_running", "key": "sess-alpha", "running": True},
        # Thread 1: home thread for sess-alpha (will be archived)
        {
            "op": "open_thread",
            "surface": "ember",
            "channel": "CHAT",
            "threadTs": "100.001",
            "title": "Archived Chat",
            "createdBy": "lin@example.com",
            "home": "sess-alpha",
        },
        {"op": "join_thread", "thread": 1, "session": "sess-alpha", "connect": "ember"},
        # Thread 2: hot thread for sess-beta (stays hot in SQLite)
        {
            "op": "open_thread",
            "surface": "slack:T1",
            "channel": "C99",
            "threadTs": "200.002",
            "title": "Live Slack Thread",
            "createdBy": "kai@example.com",
            "home": None,
        },
        {"op": "join_thread", "thread": 2, "session": "sess-beta", "connect": "slack-c1"},
        {"op": "set_now", "now_ms": t0 + 2000},
        # Entry 1 on thread 1: rich person message with attachments, quotes, CJK & emoji
        {
            "op": "insert_message",
            "thread": 1,
            "ts": "m1.ts",
            "authorKind": "person",
            "author": "lin@example.com",
            "text": "Hello 世界 🚀 \"quotes\" & line\nbreak",
            "attachments": [
                {
                    "name": "shot.png",
                    "path": "/tmp/shot.png",
                    "size": 4096,
                    "width": 1280,
                    "height": 720,
                    "thumbhash": "th-xyz",
                }
            ],
            "quotes": [
                {
                    "author": "kai@example.com",
                    "text": "earlier line",
                    "comment": "check this",
                    "ts": "m0.ts",
                    "role": "person",
                }
            ],
            "client": "desktop",
        },
        # Duplicate ts idempotency
        {
            "op": "insert_message",
            "thread": 1,
            "ts": "m1.ts",
            "authorKind": "person",
            "author": "lin@example.com",
            "text": "duplicate ignored",
        },
        {"op": "set_now", "now_ms": t0 + 3000},
        # Entry 2 on thread 1: agent message with options -> card mirroring, milestones, slots, agentIdentity
        {
            "op": "insert_message",
            "thread": 1,
            "ts": "m2.ts",
            "authorKind": "agent",
            "author": "sess-alpha",
            "text": "Pick a plan",
            "declared": "need_help",
            "client": "web",
            "profile": "work",
            "options": [{"label": "Ship it", "recommended": True}, {"label": "Hold", "action": "close"}],
            "milestones": ["Built core", "Verified parity"],
            "deliverToSlots": ["lead", "worker"],
            "visibleToSlots": ["lead", "qa"],
        },
        {"op": "set_now", "now_ms": t0 + 4000},
        # Entry 3 on thread 1: edit of entry 1
        {
            "op": "edit_message",
            "surface": "ember",
            "channel": "CHAT",
            "threadTs": "100.001",
            "ts": "m1.ts",
            "text": "Hello 世界 🚀 edited",
        },
        {"op": "set_now", "now_ms": t0 + 5000},
        # Entry 4 on thread 1: milestone-only entry (kind = "milestone", text = null)
        {
            "op": "insert_message",
            "thread": 1,
            "ts": "m4.ts",
            "authorKind": "agent",
            "author": "sess-alpha",
            "text": "",
            "milestones": ["Milestone only entry"],
            "visibleToSlots": [],
        },
        # Entry 1 on thread 2: hot message + edit + delivery + read
        {"op": "set_now", "now_ms": t0 + 6000},
        {
            "op": "insert_message",
            "thread": 2,
            "ts": "s1.ts",
            "authorKind": "person",
            "author": "U123",
            "text": "hot message one",
            "card": {"type": "options", "options": [{"label": "Ack"}]},
        },
        {"op": "set_now", "now_ms": t0 + 7000},
        {
            "op": "edit_message",
            "surface": "slack:T1",
            "channel": "C99",
            "threadTs": "200.002",
            "ts": "s1.ts",
            "text": "hot message one revised",
        },
        {"op": "deliver", "thread": 2, "n": 1, "sessions": ["sess-beta"]},
        {"op": "deliver", "thread": 2, "n": 1, "sessions": ["sess-beta"]},
        {"op": "mark_delivered", "session": "sess-beta", "messages": [[2, 1]]},
        {"op": "mark_undelivered", "session": "sess-beta", "messages": [[2, 1]]},
        {"op": "set_read", "viewer": "lin@example.com", "thread": 1, "n": 3},
        {"op": "set_read", "viewer": "lin@example.com", "thread": 1, "n": 1},
        {"op": "set_read", "viewer": "kai@example.com", "thread": 2, "n": 2},
        # Archive sess-alpha -> archives thread 1 to `<arch_dir>/threads/1.jsonl.zst`!
        {"op": "set_now", "now_ms": t0 + 8000},
        {"op": "set_archived", "key": "sess-alpha", "archived": True, "by": "manual"},
        {"op": "close"},
    ]


def read_commands(db_path: Path, arch_dir: Path, token: str) -> list[dict[str, Any]]:
    return [
        {"op": "open", "path": str(db_path), "archive_dir": str(arch_dir), "now_ms": 1735000099000},
        {"op": "list_sessions"},
        {"op": "get_session", "key": "sess-alpha"},
        {"op": "session_by_token", "token": token},
        {"op": "list_threads"},
        {"op": "thread_sessions", "thread": 1},
        {"op": "thread_sessions", "thread": 2},
        {"op": "is_thread_archived", "thread": 1},
        {"op": "is_thread_archived", "thread": 2},
        {"op": "entries_after", "thread": 1, "n": 0},
        {"op": "messages_before", "thread": 1, "n": None, "limit": 10},
        {"op": "last_message", "thread": 1},
        {"op": "entry_n_by_ts", "thread": 1, "ts": "m2.ts"},
        {"op": "entries_after", "thread": 2, "n": 0},
        {"op": "messages_before", "thread": 2, "n": None, "limit": 10},
        {"op": "last_message", "thread": 2},
        {"op": "entry_n_by_ts", "thread": 2, "ts": "s1.ts"},
        {"op": "pending_messages", "session": "sess-beta"},
        {"op": "read_position", "viewer": "lin@example.com", "thread": 1},
        {"op": "read_position", "viewer": "kai@example.com", "thread": 2},
        {"op": "read_position", "viewer": "nobody@example.com", "thread": 2},
        {"op": "read_archive", "path": str(arch_dir / "threads" / "1.jsonl.zst")},
        {"op": "read_archive_backwards", "path": str(arch_dir / "threads" / "1.jsonl.zst"), "before_n": 3, "max_decode": 10},
        {"op": "read_archive_backwards", "path": str(arch_dir / "threads" / "1.jsonl.zst"), "before_n": 9007199254740991, "max_decode": 1},
        {"op": "close"},
    ]


def seed_legacy_v12_db(path: Path) -> None:
    """Create a legacy v12 DB missing post-v12 columns added by all 11 `add_*_columns`."""
    conn = sqlite3.connect(str(path))
    try:
        conn.executescript(
            """
            CREATE TABLE sessions (
              key TEXT PRIMARY KEY, connect TEXT NOT NULL, scope TEXT NOT NULL, title TEXT,
              created_by TEXT, runtime TEXT NOT NULL, profile TEXT NOT NULL,
              profile_pinned INTEGER NOT NULL DEFAULT 0, model TEXT, effort TEXT,
              runtime_session_id TEXT, workspace TEXT NOT NULL, token TEXT NOT NULL UNIQUE,
              running INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL,
              last_active_at INTEGER NOT NULL, archived_at INTEGER
            );
            CREATE TABLE threads (
              id INTEGER PRIMARY KEY AUTOINCREMENT, surface TEXT NOT NULL, channel TEXT NOT NULL,
              thread_ts TEXT NOT NULL, title TEXT, created_by TEXT, created_at INTEGER NOT NULL,
              archived_at INTEGER, UNIQUE (surface, channel, thread_ts)
            );
            CREATE TABLE thread_sessions (
              thread INTEGER NOT NULL, session TEXT NOT NULL, connect TEXT NOT NULL,
              joined_at INTEGER NOT NULL, PRIMARY KEY (thread, session)
            );
            CREATE TABLE entries (
              thread INTEGER NOT NULL, n INTEGER NOT NULL, kind TEXT NOT NULL, target INTEGER,
              ts TEXT, author_kind TEXT NOT NULL, author TEXT NOT NULL, text TEXT,
              attachments TEXT, quotes TEXT, declared TEXT, at INTEGER NOT NULL,
              PRIMARY KEY (thread, n)
            );
            CREATE VIEW merged AS
              SELECT thread, n, ts, author_kind, author, text, attachments, quotes, declared,
                at AS created_at, NULL AS edited_at FROM entries WHERE kind = 'message';
            CREATE TABLE turns (
              id TEXT PRIMARY KEY, session_key TEXT NOT NULL, kind TEXT NOT NULL,
              started_at INTEGER NOT NULL, ended_at INTEGER, outcome TEXT, detail TEXT, declared TEXT
            );
            CREATE TABLE jobs (
              id TEXT PRIMARY KEY, session_key TEXT NOT NULL, name TEXT NOT NULL,
              command TEXT NOT NULL, cwd TEXT NOT NULL, port INTEGER, token TEXT NOT NULL UNIQUE,
              state TEXT NOT NULL, pgid INTEGER, exit_code INTEGER, started_at INTEGER NOT NULL,
              ended_at INTEGER, restarts INTEGER NOT NULL DEFAULT 0, log TEXT NOT NULL
            );
            CREATE TABLE runtime_sessions (
              session_key TEXT NOT NULL, id TEXT NOT NULL, profile TEXT, at INTEGER NOT NULL,
              PRIMARY KEY (session_key, id)
            );
            CREATE TABLE task_sessions (
              thread INTEGER NOT NULL, station TEXT NOT NULL, session TEXT NOT NULL,
              joined_at INTEGER NOT NULL, PRIMARY KEY (thread, station, session)
            );
            CREATE TABLE tasks_elsewhere (
              thread INTEGER PRIMARY KEY, station TEXT NOT NULL, task TEXT NOT NULL,
              fetched INTEGER NOT NULL DEFAULT 0, UNIQUE (station, task)
            );
            CREATE TABLE task_index (
              thread INTEGER PRIMARY KEY, rev INTEGER NOT NULL, json TEXT NOT NULL,
              removed INTEGER NOT NULL DEFAULT 0, marked TEXT
            );
            CREATE TABLE task_session_slots (
              thread INTEGER NOT NULL, slot TEXT NOT NULL, session TEXT NOT NULL,
              is_primary INTEGER NOT NULL DEFAULT 0, answered INTEGER NOT NULL DEFAULT 0,
              PRIMARY KEY (thread, slot)
            );
            CREATE TABLE task_slot_deliveries (
              thread INTEGER NOT NULL, seq INTEGER NOT NULL, slot TEXT NOT NULL,
              delivered_at INTEGER NOT NULL, PRIMARY KEY (thread, seq, slot)
            );
            CREATE TABLE task_arrivals (
              thread INTEGER NOT NULL, seq INTEGER NOT NULL, message TEXT NOT NULL,
              PRIMARY KEY (thread, seq)
            );

            INSERT INTO sessions (key, connect, scope, runtime, profile, workspace, token, created_at, last_active_at, archived_at)
              VALUES ('s-legacy', 'ember', 'thread', 'claude', 'default', '/tmp/legacy', 'tok-legacy', 100, 100, 250);
            INSERT INTO threads (id, surface, channel, thread_ts, created_at)
              VALUES (1, 'ember', 'CHAT', 'legacy.1', 100);
            INSERT INTO thread_sessions (thread, session, connect, joined_at)
              VALUES (1, 's-legacy', 'ember', 100);
            INSERT INTO task_session_slots (thread, slot, session, is_primary, answered)
              VALUES (1, 'lead', 's-legacy', 1, 2);
            INSERT INTO task_session_slots (thread, slot, session, is_primary, answered)
              VALUES (1, 'worker', 's-worker', 0, 0);
            INSERT INTO task_slot_deliveries (thread, seq, slot, delivered_at)
              VALUES (1, 3, 'worker', 200);
            INSERT INTO task_arrivals (thread, seq, message)
              VALUES (1, 1, '{"text":"broadcast answered by lead"}');
            INSERT INTO task_arrivals (thread, seq, message)
              VALUES (1, 2, '{"deliver_to_slots":["lead","worker"]}');
            INSERT INTO task_arrivals (thread, seq, message)
              VALUES (1, 3, '{"deliver_to_slots":["lead","worker"],"visible_to_slots":["worker","lead"]}');
            INSERT INTO task_arrivals (thread, seq, message)
              VALUES (1, 4, '{"deliver_to_slots":["lead","worker"],"visible_to_slots":["lead"]}');
            INSERT INTO threads (id, surface, channel, thread_ts, created_at)
              VALUES (2, 'ember', 'CHAT', 'legacy.2', 120);
            INSERT INTO tasks_elsewhere (thread, station, task, fetched)
              VALUES (2, 'remote-1', 't-remote', 0);
            INSERT INTO task_arrivals (thread, seq, message)
              VALUES (2, 1, '{"visible_to_slots":["solo"]}');
            PRAGMA user_version = 12;
            """
        )
        conn.commit()
    finally:
        conn.close()


def dump_migration_state(path: Path) -> dict[str, Any]:
    conn = sqlite3.connect(f"{path.resolve().as_uri()}?mode=ro&immutable=1", uri=True)
    try:
        return {
            "sessions": conn.execute("SELECT key, archived_by FROM sessions ORDER BY key").fetchall(),
            "threads": conn.execute(
                "SELECT id, home, hidden_at, hidden_by, ts_indexed FROM threads ORDER BY id"
            ).fetchall(),
            "task_session_slots": conn.execute(
                "SELECT thread, slot, session, claim_committed FROM task_session_slots ORDER BY thread, slot"
            ).fetchall(),
            "task_slot_deliveries": conn.execute(
                "SELECT thread, seq, slot, session, delivered_at FROM task_slot_deliveries ORDER BY thread, seq, slot, session"
            ).fetchall(),
            "task_arrival_slots": conn.execute(
                "SELECT thread, seq, slot FROM task_arrival_slots ORDER BY thread, seq, slot"
            ).fetchall(),
            "task_arrival_counts": conn.execute(
                "SELECT thread, slot, pending_count FROM task_arrival_counts ORDER BY thread, slot"
            ).fetchall(),
        }
    finally:
        conn.close()


def seed_bad_version_db(path: Path, version: int) -> None:
    conn = sqlite3.connect(str(path))
    try:
        conn.executescript(f"CREATE TABLE sessions (key TEXT PRIMARY KEY); PRAGMA user_version = {version};")
        conn.commit()
    finally:
        conn.close()


def _run_dual_memory_isolation_check(
    probe_bin: str, root: Path, base_ms: int, with_node: bool
) -> None:
    """Verify two simultaneous `:memory:` stores use exclusive archive dirs, never cross-contaminate,
    clean up only their own temp dirs on close, and preserve caller-supplied archive dirs."""
    runners: list[tuple[str, Any]] = [("pion", lambda cmds: run_probe(probe_bin, cmds))]
    if with_node:
        runners.append(("node", run_node))

    for label, runner in runners:
        explicit_dir = root / f"caller-mem-archive-{label}"
        explicit_dir.mkdir(parents=True, exist_ok=True)
        cmds = [
            {"op": "open", "handle": "a", "path": ":memory:", "now_ms": base_ms},
            {"op": "open", "handle": "b", "path": ":memory:", "now_ms": base_ms},
            {
                "op": "insert_session",
                "handle": "a",
                "key": "sa",
                "connect": "ember",
                "scope": "thread",
                "title": "A",
                "createdBy": "lin@example.com",
                "runtime": "claude",
                "profile": "default",
                "profilePinned": False,
                "workspace": "/tmp/ws-a",
                "token": f"tok-mem-a-{label}",
                "createdAt": base_ms,
                "lastActiveAt": base_ms,
            },
            {
                "op": "insert_session",
                "handle": "b",
                "key": "sb",
                "connect": "ember",
                "scope": "thread",
                "title": "B",
                "createdBy": "lin@example.com",
                "runtime": "claude",
                "profile": "default",
                "profilePinned": False,
                "workspace": "/tmp/ws-b",
                "token": f"tok-mem-b-{label}",
                "createdAt": base_ms,
                "lastActiveAt": base_ms,
            },
            {
                "op": "open_thread",
                "handle": "a",
                "surface": "ember",
                "channel": "CHAT",
                "threadTs": "mem.a",
                "home": "sa",
            },
            {
                "op": "open_thread",
                "handle": "b",
                "surface": "ember",
                "channel": "CHAT",
                "threadTs": "mem.b",
                "home": "sb",
            },
            {"op": "join_thread", "handle": "a", "thread": 1, "session": "sa", "connect": "ember"},
            {"op": "join_thread", "handle": "b", "thread": 1, "session": "sb", "connect": "ember"},
            {
                "op": "insert_message",
                "handle": "a",
                "thread": 1,
                "ts": "ma.1",
                "authorKind": "person",
                "author": "lin@example.com",
                "text": "alpha",
            },
            {
                "op": "insert_message",
                "handle": "b",
                "thread": 1,
                "ts": "mb.1",
                "authorKind": "person",
                "author": "lin@example.com",
                "text": "beta",
            },
            {"op": "set_archived", "handle": "a", "key": "sa", "archived": True, "by": "manual"},
            {"op": "set_archived", "handle": "b", "key": "sb", "archived": True, "by": "manual"},
            {"op": "entries_after", "handle": "a", "thread": 1, "n": 0},
            {"op": "entries_after", "handle": "b", "thread": 1, "n": 0},
            {"op": "close", "handle": "a"},
            {"op": "entries_after", "handle": "b", "thread": 1, "n": 0},
            {"op": "close", "handle": "b"},
            {"op": "open", "handle": "c", "path": ":memory:", "archive_dir": str(explicit_dir), "now_ms": base_ms},
            {"op": "close", "handle": "c"},
        ]
        res = runner(cmds)
        for idx, item in enumerate(res):
            assert item["ok"], f"dual :memory: ({label}) cmd #{idx} failed: {item}"
        dir_a = Path(res[0]["archiveDir"])
        dir_b = Path(res[1]["archiveDir"])
        assert dir_a != dir_b, f"{label}: two :memory: stores shared archive dir {dir_a}"
        assert_eq(f"{label}: store A archived text", res[12]["entries"][0]["text"], "alpha")
        assert_eq(f"{label}: store B archived text", res[13]["entries"][0]["text"], "beta")
        assert_eq(f"{label}: store B still reads beta after A closed", res[15]["entries"][0]["text"], "beta")
        assert not dir_a.exists(), f"{label}: store A temp archive dir leaked after close: {dir_a}"
        assert not dir_b.exists(), f"{label}: store B temp archive dir leaked after close: {dir_b}"
        assert explicit_dir.is_dir(), f"{label}: caller-provided archive dir was deleted on close: {explicit_dir}"


def run_suite(probe_bin: str, seed: int, no_node: bool) -> dict[str, Any]:
    suite_t0 = time.monotonic()
    sc = build_scenario(seed)
    results: dict[str, Any] = {
        "seed": seed,
        "no_node": no_node,
        "checks": {},
        "check_durations_ms": {},
        "errors": [],
    }

    def run_check(name: str, fn: Any) -> None:
        t0 = time.monotonic()
        try:
            fn()
            results["checks"][name] = "ok"
        except Exception as exc:
            results["checks"][name] = "failed"
            results["errors"].append({"check": name, "error": str(exc)})
        finally:
            results["check_durations_ms"][name] = round((time.monotonic() - t0) * 1000.0, 1)

    with tempfile.TemporaryDirectory(prefix="s2b-parity-") as tmp:
        root = Path(tmp)

        if not no_node:
            # Baseline fresh Node DB shape (computed once for Suites A, B, and D).
            fresh_node_shape: list[str] | None = None
            fresh_node_err: str | None = None
            try:
                fresh_node_db = root / "fresh-node" / "station.db"
                r_fresh = run_node([
                    {"op": "open", "path": str(fresh_node_db), "now_ms": sc["base_ms"]},
                    {"op": "close"},
                ])
                assert all(x["ok"] for x in r_fresh), f"fresh node open failed: {r_fresh}"
                fresh_node_shape = db_shape(fresh_node_db)
            except Exception as exc:
                fresh_node_err = f"fresh Node baseline failed: {exc}"

            pion_db = root / "pion-writes" / "station.db"

            # ── Suite A: Node writes -> Pion opens & reads ──
            def check_node_to_pion() -> None:
                if fresh_node_err is not None or fresh_node_shape is None:
                    raise AssertionError(fresh_node_err or "missing fresh Node baseline")
                node_db = root / "node-writes" / "station.db"
                node_arch = root / "node-writes" / "archive"
                nw = run_node(write_commands(node_db, node_arch, sc))
                assert all(x["ok"] for x in nw), f"Node write scenario failed: {nw}"
                before_shape = db_shape(node_db)
                assert_shape_equal("Node write DB vs fresh Node DB", fresh_node_shape, before_shape)

                node_reads = run_node(read_commands(node_db, node_arch, sc["s1"]["token"]))
                pion_reads = run_probe(probe_bin, read_commands(node_db, node_arch, sc["s1"]["token"]))
                after_shape = db_shape(node_db)
                assert_shape_equal("Pion opening Node DB must not mutate shape", before_shape, after_shape)

                for idx, (nr, pr) in enumerate(zip(node_reads, pion_reads)):
                    assert nr["ok"] and pr["ok"], f"Suite A cmd #{idx} failed: node={nr} pion={pr}"
                    nr_cmp = {k: v for k, v in nr.items() if k != "rawJsonl"}
                    assert_eq(f"Suite A cmd #{idx}", pr, nr_cmp)
                assert_eq("Suite A raw zstd JSONL byte-for-byte", pion_reads[21]["jsonl"], node_reads[21]["rawJsonl"])
                assert_eq("Suite A MAX_SAFE_INTEGER reverse decoded count", pion_reads[23]["decoded"], 1)

            # ── Suite B: Pion writes -> Node opens & reads ──
            def check_pion_to_node() -> None:
                if fresh_node_err is not None or fresh_node_shape is None:
                    raise AssertionError(fresh_node_err or "missing fresh Node baseline")
                pion_arch = root / "pion-writes" / "archive"
                pw = run_probe(probe_bin, write_commands(pion_db, pion_arch, sc))
                assert all(x["ok"] for x in pw), f"Pion write scenario failed: {pw}"
                pion_shape = db_shape(pion_db)
                assert_shape_equal("Pion fresh DB shape vs Node fresh DB shape", fresh_node_shape, pion_shape)

                pion_zst = pion_arch / "threads" / "1.jsonl.zst"
                zst_bytes = pion_zst.read_bytes()
                assert zst_bytes[:4] == b"\x28\xb5\x2f\xfd", f"expected zstd magic, got {zst_bytes[:4]!r}"

                pion_self_reads = run_probe(probe_bin, read_commands(pion_db, pion_arch, sc["s1"]["token"]))
                node_on_pion_reads = run_node(read_commands(pion_db, pion_arch, sc["s1"]["token"]))
                after_node_open_shape = db_shape(pion_db)
                assert_shape_equal("Node opening Pion DB must not mutate shape", pion_shape, after_node_open_shape)

                for idx, (pr, nr) in enumerate(zip(pion_self_reads, node_on_pion_reads)):
                    assert pr["ok"] and nr["ok"], f"Suite B cmd #{idx} failed: pion={pr} node={nr}"
                    nr_cmp = {k: v for k, v in nr.items() if k != "rawJsonl"}
                    assert_eq(f"Suite B cmd #{idx}", pr, nr_cmp)
                assert_eq(
                    "Suite B raw zstd JSONL byte-for-byte",
                    pion_self_reads[21]["jsonl"],
                    node_on_pion_reads[21]["rawJsonl"],
                )
                assert_eq("Suite B MAX_SAFE_INTEGER reverse decoded count", pion_self_reads[23]["decoded"], 1)

            # ── Suite C: Version refusal (11, 13) + legacy v12 migration + arrivalTargetSlots ──
            def check_version_and_migration() -> None:
                for bad_ver in (11, 13):
                    bp_node = root / f"bad-node-v{bad_ver}.db"
                    bp_pion = root / f"bad-pion-v{bad_ver}.db"
                    seed_bad_version_db(bp_node, bad_ver)
                    shutil.copy2(bp_node, bp_pion)
                    before_bytes = bp_pion.read_bytes()
                    nr_bad = run_node([{"op": "open", "path": str(bp_node)}])[0]
                    pr_bad = run_probe(probe_bin, [{"op": "open", "path": str(bp_pion)}])[0]
                    assert not nr_bad["ok"], f"Node should refuse v{bad_ver}"
                    assert not pr_bad["ok"], f"Pion should refuse v{bad_ver}"
                    assert pr_bad.get("code") == "schema_version_mismatch", f"unexpected error code: {pr_bad}"
                    assert bp_pion.read_bytes() == before_bytes, f"Pion mutated bad-v{bad_ver}.db bytes on refusal"
                    assert not Path(f"{bp_pion}-wal").exists(), f"Pion created -wal sidecar on bad-v{bad_ver}.db"
                    assert not Path(f"{bp_pion}-shm").exists(), f"Pion created -shm sidecar on bad-v{bad_ver}.db"
                    conn = sqlite3.connect(f"{bp_pion.resolve().as_uri()}?mode=ro&immutable=1", uri=True)
                    got_ver = conn.execute("PRAGMA user_version").fetchone()[0]
                    conn.close()
                    assert got_ver == bad_ver, f"user_version mutated from {bad_ver} to {got_ver}"

                leg_node = root / "legacy-node.db"
                leg_pion = root / "legacy-pion.db"
                seed_legacy_v12_db(leg_node)
                shutil.copy2(leg_node, leg_pion)
                assert run_node([{"op": "open", "path": str(leg_node)}, {"op": "close"}])[0]["ok"]
                assert run_probe(probe_bin, [{"op": "open", "path": str(leg_pion)}, {"op": "close"}])[0]["ok"]
                assert_shape_equal("Legacy v12 upgraded shape (Node vs Pion)", db_shape(leg_node), db_shape(leg_pion))
                assert_eq(
                    "Legacy v12 upgraded migration state (Node vs Pion)",
                    dump_migration_state(leg_pion),
                    dump_migration_state(leg_node),
                )

                slot_cases = [
                    None,
                    {},
                    {"deliver_to_slots": ["a", "", "b", "a"]},
                    {"visible_to_slots": ["x", "y", "x"]},
                    {"deliver_to_slots": ["a", "b", "c"], "visible_to_slots": ["c", "a", "z"]},
                    {"deliver_to_slots": [], "visible_to_slots": ["a"]},
                    {"visible_to_slots": []},
                    {"deliver_to_slots": ["lead", "qa"], "visible_to_slots": ["qa"]},
                ]
                slot_cmds = [{"op": "arrival_target_slots", "message": m} for m in slot_cases]
                assert_eq("arrivalTargetSlots parity", run_probe(probe_bin, slot_cmds), run_node(slot_cmds))

            # ── Suite D: Negative / fault injection ──
            def check_fault_injection() -> None:
                corrupt_zst = root / "corrupt.jsonl.zst"
                corrupt_zst.write_bytes(b"\x28\xb5\x2f\xfd\xff\x00\xde\xad")
                assert not run_node([{"op": "read_archive", "path": str(corrupt_zst)}])[0]["ok"]
                pr_corrupt = run_probe(probe_bin, [{"op": "read_archive", "path": str(corrupt_zst)}])[0]
                assert not pr_corrupt["ok"] and pr_corrupt.get("code") == "zstd_decompress_error"

                bad_kind_zst = root / "bad-kind.jsonl.zst"
                bad_jsonl = '{"thread":1,"n":1,"kind":"bogus","authorKind":"person","author":"a","at":1}\n'
                node_write_bad = subprocess.run(
                    [
                        "node",
                        "-e",
                        "const fs=require('fs'),z=require('zlib');fs.writeFileSync(process.argv[1],z.zstdCompressSync(Buffer.from(process.argv[2])));",
                        str(bad_kind_zst),
                        bad_jsonl,
                    ],
                    check=True,
                )
                assert node_write_bad.returncode == 0
                assert not run_node([{"op": "read_archive", "path": str(bad_kind_zst)}])[0]["ok"]
                pr_bad_kind = run_probe(probe_bin, [{"op": "read_archive", "path": str(bad_kind_zst)}])[0]
                assert not pr_bad_kind["ok"] and pr_bad_kind.get("code") == "invalid_archive_entry"

                # Tampered DDL column detection proof (self-contained even if Suite B failed).
                tampered_db = root / "tampered.db"
                if fresh_node_err is not None or fresh_node_shape is None:
                    raise AssertionError(fresh_node_err or "missing fresh Node baseline")
                src_db = pion_db if pion_db.is_file() else (root / "fresh-node" / "station.db")
                shutil.copy2(src_db, tampered_db)
                tconn = sqlite3.connect(str(tampered_db))
                tconn.execute("ALTER TABLE sessions ADD COLUMN rogue_col TEXT")
                tconn.commit()
                tconn.close()
                tamper_caught = False
                try:
                    assert_shape_equal("tampered check", fresh_node_shape, db_shape(tampered_db))
                except AssertionError:
                    tamper_caught = True
                assert tamper_caught, "shape comparison failed to catch rogue DDL column"

            def check_dual_memory_isolation() -> None:
                _run_dual_memory_isolation_check(probe_bin, root, sc["base_ms"], with_node=True)

            run_check("node_to_pion", check_node_to_pion)
            run_check("pion_to_node", check_pion_to_node)
            run_check("version_and_migration", check_version_and_migration)
            run_check("dual_memory_isolation", check_dual_memory_isolation)
            run_check("fault_injection", check_fault_injection)
        else:
            # `--no-node` mode (Windows sparse checkout / self-contained Pion + Python sqlite3 verification).
            def check_pion_self_parity() -> None:
                pion_db = root / "pion-only" / "station.db"
                pion_arch = root / "pion-only" / "archive"
                pw = run_probe(probe_bin, write_commands(pion_db, pion_arch, sc))
                assert all(x["ok"] for x in pw), f"Pion write scenario failed: {pw}"
                shape = db_shape(pion_db)
                assert shape[-1] == f"user_version {EXPECTED_USER_VERSION}", f"bad user_version: {shape[-1]}"
                table_names = {
                    l.split()[1].rstrip(":")
                    for l in shape
                    if l.startswith("table ")
                }
                missing = REQUIRED_TABLES - table_names
                assert not missing, f"missing tables: {sorted(missing)}"
                assert any(l.startswith("view merged:") for l in shape), "missing merged view"

                pion_zst = pion_arch / "threads" / "1.jsonl.zst"
                zst_bytes = pion_zst.read_bytes()
                assert zst_bytes[:4] == b"\x28\xb5\x2f\xfd", f"expected zstd magic, got {zst_bytes[:4]!r}"

                reads = run_probe(probe_bin, read_commands(pion_db, pion_arch, sc["s1"]["token"]))
                assert all(x["ok"] for x in reads), f"Pion read scenario failed: {reads}"
                assert len(reads[1]["sessions"]) == 2
                assert reads[7]["archived"] is True and reads[8]["archived"] is False
                assert len(reads[9]["entries"]) == 4
                assert reads[10]["messages"][0]["text"] == "Hello 世界 🚀 edited"
                assert reads[17]["pending"][0]["message"]["text"] == "hot message one revised"
                assert reads[18]["n"] == 3
                assert len(reads[21]["entries"]) == 4
                assert_eq("MAX_SAFE_INTEGER reverse decoded count", reads[23]["decoded"], 1)
                assert len(reads[23]["entries"]) == 1 and reads[23]["entries"][0]["n"] == 4

            def check_version_and_migration_no_node() -> None:
                for bad_ver in (11, 13):
                    bp = root / f"bad-v{bad_ver}.db"
                    seed_bad_version_db(bp, bad_ver)
                    before_bytes = bp.read_bytes()
                    pr_bad = run_probe(probe_bin, [{"op": "open", "path": str(bp)}])[0]
                    assert not pr_bad["ok"] and pr_bad.get("code") == "schema_version_mismatch"
                    assert bp.read_bytes() == before_bytes, f"Pion mutated bad-v{bad_ver}.db bytes on refusal"
                    assert not Path(f"{bp}-wal").exists(), f"Pion created -wal sidecar on bad-v{bad_ver}.db"
                    assert not Path(f"{bp}-shm").exists(), f"Pion created -shm sidecar on bad-v{bad_ver}.db"

                leg_pion = root / "legacy-pion.db"
                seed_legacy_v12_db(leg_pion)
                assert run_probe(probe_bin, [{"op": "open", "path": str(leg_pion)}, {"op": "close"}])[0]["ok"]
                mig = dump_migration_state(leg_pion)
                assert_eq("legacy sessions backfill", mig["sessions"], [("s-legacy", "manual")])
                assert_eq(
                    "legacy task_arrival_counts",
                    mig["task_arrival_counts"],
                    [(1, "lead", 2), (1, "worker", 3), (2, "solo", 1)],
                )

            def check_dual_memory_isolation_no_node() -> None:
                _run_dual_memory_isolation_check(probe_bin, root, sc["base_ms"], with_node=False)

            def check_fault_injection_no_node() -> None:
                corrupt_zst = root / "corrupt.jsonl.zst"
                corrupt_zst.write_bytes(b"\x28\xb5\x2f\xfd\xff\x00\xde\xad")
                pr_corrupt = run_probe(probe_bin, [{"op": "read_archive", "path": str(corrupt_zst)}])[0]
                assert not pr_corrupt["ok"] and pr_corrupt.get("code") == "zstd_decompress_error"

            run_check("pion_self_parity", check_pion_self_parity)
            run_check("version_and_migration", check_version_and_migration_no_node)
            run_check("dual_memory_isolation", check_dual_memory_isolation_no_node)
            run_check("fault_injection", check_fault_injection_no_node)

    results["duration_ms"] = round((time.monotonic() - suite_t0) * 1000.0, 1)
    results["ok"] = len(results["errors"]) == 0
    return results


def main() -> int:
    ap = argparse.ArgumentParser(description="Wave S2b station_store bidirectional parity suite")
    ap.add_argument("--probe", required=True, help="Path to built store_s2b_probe executable")
    ap.add_argument("--seed", type=int, default=20261228, help="Deterministic RNG seed")
    ap.add_argument("--no-node", action="store_true", help="Skip Node checks (for Windows sparse checkout)")
    ap.add_argument("--report", help="Optional path to write JSON parity report")
    args = ap.parse_args()

    res = run_suite(args.probe, args.seed, args.no_node)
    text = json.dumps(res, indent=2, ensure_ascii=False)
    if args.report:
        Path(args.report).write_text(text + "\n", encoding="utf-8")
    print(text)
    if not res["ok"]:
        print("FAILED CHECKS SUMMARY:", file=sys.stderr)
        for item in res["errors"]:
            print(f"  - [{item['check']}] {item['error']}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
