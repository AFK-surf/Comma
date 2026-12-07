// GET /events as admin/events.rs has it: sidebar rows told by what changed, one `session` event per burst, `read`
// only to its viewer, job logs as they grow; and each event with its sequence number.
import type { Clock } from "effect";
import assert from "node:assert/strict";
import { appendFileSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { Events } from "../src/api/events.ts";
import type { StoreChange } from "../src/store/rows.ts";
import { settle, testClock } from "./hub-fakes.ts";

const viewer = (email: string) => ({ sub: email, email, name: email, role: "member", workspace: "w", device: "d" });

function setup(clock?: Clock.Clock) {
  let listener: (c: StoreChange) => void = () => {};
  const rows: Record<string, any[]> = { "a@x": [{ id: "1", title: "one" }], "b@x": [] };
  const reads: string[] = [];
  const readers: any = {
    read: async (op: string, args: any) => {
      reads.push(op);
      if (op === "chats") return JSON.stringify(rows[args.viewer.email] ?? []);
      if (op === "summary") return JSON.stringify({ key: args.key });
      if (op === "entries") return JSON.stringify({ entries: [{ n: 1, text: "hi" }] });
      throw new Error(op);
    },
  };
  const dir = mkdtempSync(join(tmpdir(), "events-"));
  const events = new Events({
    readers,
    subscribe: (l) => ((listener = l), () => {}),
    host: async () => ({ cpu: 1 }),
    jobLog: (id) => (id === "j" ? join(dir, "j.log") : null),
    tail: (path) => require("node:fs").readFileSync(path, "utf8"),
    outputAt: () => 7,
    sessionExists: (key) => key !== "gone",
    clock,
  });
  return { events, rows, reads, change: (c: StoreChange) => listener(c), dir };
}

/// Reads a stream's events as they come.
function reader(body: AsyncIterable<Buffer>) {
  const it = body[Symbol.asyncIterator]();
  const got: { id?: string; event?: string; data?: any; raw: string }[] = [];
  let pump: Promise<void> | null = null;
  const more = () =>
    (pump ??= (async () => {
      for (;;) {
        const next = await it.next();
        if (next.done) return;
        const raw = next.value.toString();
        const m = /^(?:id: ([0-9a-f]+\.\d+)\n)?event: (.+)\ndata: (.*)\n\n$/.exec(raw);
        const at = /^id: ([0-9a-f]+\.\d+)\n\n$/.exec(raw);
        got.push(m ? { id: m[1], event: m[2], data: JSON.parse(m[3]!), raw } : at ? { id: at[1], raw } : { raw });
      }
    })());
  more();
  return { got, close: () => it.return?.() };
}
import { createRequire } from "node:module";
const require = createRequire(import.meta.url);

test("changes are told as events, rows by what changed, read only to its viewer", async () => {
  const { events, rows, change, reads } = setup(testClock().clock);
  const a = reader((await events.open(viewer("a@x"), "zh", false, [], [])).body as AsyncIterable<Buffer>);
  const b = reader((await events.open(viewer("b@x"), "zh", false, [], [])).body as AsyncIterable<Buffer>);
  await settle();
  assert.equal(a.got[0]!.raw, "retry: 3000\n\n");
  rows["a@x"] = [{ id: "1", title: "one" }, { id: "2", title: "two" }];
  reads.length = 0;
  // A burst: one `session` event, one round of rows.
  change({ type: "session", key: "s" });
  change({ type: "session", key: "s" });
  change({ type: "session", key: "gone" });
  change({ type: "read", viewer: "b@x", thread: 3, n: 9 });
  await settle();
  const ofA = a.got.filter((e) => e.event).map((e) => [e.event, e.data]);
  assert.deepEqual(ofA, [["session", { key: "s" }], ["chat", { id: "2", title: "two" }]]);
  const ofB = b.got.filter((e) => e.event).map((e) => [e.event, e.data]);
  assert.deepEqual(ofB, [["read", { viewer: "b@x", thread: 3, n: 9 }], ["session", { key: "s" }]]);
  assert.equal(reads.filter((r) => r === "summary").length, 1);
  // Sequence numbers go up across the station.
  const ids = a.got.filter((e) => e.event && e.id).map((e) => Number(e.id!.split(".")[1]));
  assert.deepEqual(ids, [...ids].sort((x, y) => x - y));
  assert.equal(new Set(ids).size, ids.length);
  rows["a@x"] = [{ id: "2", title: "two" }];
  change({ type: "threadRemoved", id: 1 });
  await settle();
  assert.deepEqual(a.got.slice(-2).map((e) => [e.event, e.data]), [["thread-removed", { id: 1 }], ["chat-removed", { id: "1" }]]);
  change({ type: "thread", id: 4, entries: [{ n: 1 } as any] });
  await settle();
  assert.deepEqual(b.got.filter((e) => e.event === "thread").map((e) => e.data), [{ id: 4, entries: [{ n: 1, text: "hi" }] }]);
  await a.close();
  await b.close();
  assert.equal(events.inUse(), false);
});

test("a job's log is told now and as it grows", async () => {
  const time = testClock();
  const { events, dir } = setup(time.clock);
  writeFileSync(join(dir, "j.log"), "one\n");
  const s = reader((await events.open(viewer("a@x"), "zh", false, [], [["j", 50], ["nothing", 5]])).body as AsyncIterable<Buffer>);
  await settle();
  appendFileSync(join(dir, "j.log"), "two\n");
  // Looked at again within 5 s, its watch or not (what the watch tells is side/events.test.ts's), once.
  await time.adjust(5_000);
  await settle();
  const logs = s.got.filter((e) => e.event === "job-log").map((e) => e.data);
  assert.deepEqual(logs, [
    { id: "j", lines: 50, text: "one\n", outputAt: 7 },
    { id: "j", lines: 50, text: "one\ntwo\n", outputAt: 7 },
  ]);
  await s.close();
});

test("a stream that comes back since the last id it heard is told what it missed, and reads nothing again", async () => {
  const time = testClock();
  const { events, rows, change, reads } = setup(time.clock);
  const first = reader((await events.open(viewer("a@x"), "zh", false, [], [])).body as AsyncIterable<Buffer>);
  await settle();
  const since = first.got.findLast((e) => e.id)!.id!;
  await first.close();

  // While it was away: a session changed and a row came.
  rows["a@x"] = [{ id: "1", title: "one" }, { id: "2", title: "two" }];
  change({ type: "session", key: "s" });
  await settle();
  reads.length = 0;
  const back = await events.open(viewer("a@x"), "zh", false, [], [], since);
  assert.equal((back.headers as Record<string, string>)["stillfail-resumed"], "1");
  const again = reader(back.body as AsyncIterable<Buffer>);
  await settle();
  assert.deepEqual(again.got.filter((e) => e.event).map((e) => [e.event, e.data]), [["session", { key: "s" }], ["chat", { id: "2", title: "two" }]]);
  await again.close();

  // An id of another run, or one past what is kept (an hour with nobody), reads the station again.
  const stranger = await events.open(viewer("a@x"), "zh", false, [], [], "0.1");
  assert.equal((stranger.headers as Record<string, string>)["stillfail-resumed"], undefined);
  const told = reader(stranger.body as AsyncIterable<Buffer>);
  await settle();
  assert.deepEqual(told.got.filter((e) => e.event).map((e) => e.event), ["missed"]);
  const last = told.got.findLast((e) => e.id)!.id!;
  await told.close();
  await time.adjust(3_600_001);
  const late = await events.open(viewer("a@x"), "zh", false, [], [], last);
  assert.equal((late.headers as Record<string, string>)["stillfail-resumed"], undefined);
  await (late.body as AsyncIterableIterator<Buffer>).return?.();
});

test("host-scoped desktop streams are fail-closed across other workspaces and unscoped station events", async () => {
  let listener: (c: StoreChange) => void = () => {};
  const sessionHosts: Record<string, string | null> = {
    sA: "salix:wsA",
    sB: "salix:wsB",
    sLocal: null,
  };
  const threadHosts: Record<number, string | null> = {
    1: "salix:wsA",
    2: "salix:wsB",
    3: null,
  };
  const jobSessions: Record<string, string> = {
    jA: "sA",
    jB: "sB",
    jLocal: "sLocal",
  };
  const readers: any = {
    read: async (op: string, args: any) => {
      if (op === "chats") return JSON.stringify([]);
      if (op === "summary") return JSON.stringify({ key: args.key });
      if (op === "entries") return JSON.stringify({ entries: [{ n: 1, text: `t${args.thread}` }] });
      if (op === "job") return JSON.stringify({ id: args.id, session: jobSessions[args.id] });
      throw new Error(op);
    },
  };
  const events = new Events({
    readers,
    subscribe: (l) => ((listener = l), () => {}),
    host: async () => ({ cpu: 1 }),
    jobLog: () => null,
    tail: () => "",
    outputAt: () => null,
    sessionExists: () => true,
    sessionHostOf: (key) => sessionHosts[key] ?? null,
    threadHostOf: (id) => threadHosts[id] ?? null,
    clock: testClock().clock,
  });

  const wsA = reader((await events.open(viewer("a@x"), "zh", false, [], [], null, "salix:wsA")).body as AsyncIterable<Buffer>);
  const wsB = reader((await events.open(viewer("a@x"), "zh", false, [], [], null, "salix:wsB")).body as AsyncIterable<Buffer>);
  const unscoped = reader((await events.open(viewer("a@x"), "zh", false, [], [], null, null)).body as AsyncIterable<Buffer>);
  await settle();

  listener({ type: "session", key: "sA" });
  listener({ type: "session", key: "sB" });
  listener({ type: "session", key: "sLocal" });
  listener({ type: "thread", id: 1, entries: [{ n: 1 } as any] });
  listener({ type: "thread", id: 2, entries: [{ n: 1 } as any] });
  listener({ type: "thread", id: 3, entries: [{ n: 1 } as any] });
  listener({ type: "read", viewer: "a@x", thread: 1, n: 1 });
  listener({ type: "read", viewer: "a@x", thread: 2, n: 1 });
  listener({ type: "read", viewer: "a@x", thread: 3, n: 1 });
  listener({ type: "job", id: "jA" });
  listener({ type: "job", id: "jB" });
  listener({ type: "job", id: "jLocal" });
  await settle();
  listener({ type: "jobRemoved", id: "jA", session: "sA" });
  listener({ type: "jobRemoved", id: "jB", session: "sB" });
  listener({ type: "jobRemoved", id: "jLocal", session: "sLocal" });
  listener({ type: "sessionRemoved", key: "sA", host: "salix:wsA" });
  listener({ type: "sessionRemoved", key: "sB", host: "salix:wsB" });
  listener({ type: "sessionRemoved", key: "sLocal", host: null });
  listener({ type: "threadRemoved", id: 1, host: "salix:wsA" });
  listener({ type: "threadRemoved", id: 2, host: "salix:wsB" });
  listener({ type: "threadRemoved", id: 3, host: null });
  listener({ type: "usage" });
  await settle();

  const seen = (s: { got: { event?: string; data?: any }[] }) =>
    s.got.filter((e) => e.event).map((e) => `${e.event}:${JSON.stringify(e.data)}`);

  const aEvents = seen(wsA);
  const bEvents = seen(wsB);
  const allEvents = seen(unscoped);

  // wsA receives only salix:wsA events — never wsB, never unscoped local, never usage.
  assert.ok(aEvents.some((e) => e.startsWith("session:") && e.includes('"sA"')));
  assert.ok(aEvents.some((e) => e.startsWith("thread:") && e.includes('"id":1')));
  assert.ok(aEvents.some((e) => e.startsWith("read:") && e.includes('"thread":1')));
  assert.ok(aEvents.some((e) => e.startsWith("job:") && e.includes('"jA"')));
  assert.ok(aEvents.some((e) => e.startsWith("job-removed:") && e.includes('"jA"')));
  assert.ok(aEvents.some((e) => e.startsWith("session-removed:") && e.includes('"sA"')));
  assert.ok(aEvents.some((e) => e.startsWith("thread-removed:") && e.includes('"id":1')));
  assert.ok(!aEvents.some((e) => e.includes("sB") || e.includes("sLocal") || e.includes("jB") || e.includes("jLocal") || e.includes('"id":2') || e.includes('"id":3') || e.includes('"thread":2') || e.includes('"thread":3') || e.startsWith("usage:")));

  // wsB receives only salix:wsB events.
  assert.ok(bEvents.some((e) => e.startsWith("session:") && e.includes('"sB"')));
  assert.ok(!bEvents.some((e) => e.includes("sA") || e.includes("sLocal") || e.includes("jA") || e.includes("jLocal") || e.startsWith("usage:")));

  // Unscoped clients still receive all events including unscoped local and usage.
  assert.ok(allEvents.some((e) => e.includes("sLocal")));
  assert.ok(allEvents.some((e) => e.startsWith("usage:")));

  await wsA.close();
  await wsB.close();
  await unscoped.close();
});
