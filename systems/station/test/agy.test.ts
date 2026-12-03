// The Antigravity CLI driver (src/agents/agy.ts) against a fake `agy acp` (test/fake/agy.mjs) under the real runner:
// a session opened and resumed, a turn's steps and its end, failures told in words and in errors, a takeover, abort,
// a permission granted, the process exiting, the transcript the station keeps and its timeline, and a session handed
// to a next driver.
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { after, describe, test } from "node:test";
import { fileURLToPath } from "node:url";
import { AgyDriver, agyCatalog, agyLinuxKeyring, agyVariant, agyTranscript, noticeFailure, toolName } from "../src/agents/agy.ts";
import type { AgentSession, OpenOptions, RuntimeEvent } from "../src/agents/runtime.ts";
import { readTimeline } from "../src/read/transcript.ts";

const fake = join(dirname(fileURLToPath(import.meta.url)), "fake");
process.env.PATH = `${fake}${delimiter}${process.env.PATH}`;
// Inherited, and not to reach the agent.
process.env.GEMINI_API_KEY = "leaked";
// Short: the runners' sockets live under it (104 bytes at most on macOS).
const data = mkdtempSync(process.platform === "win32" ? join(tmpdir(), "ag-") : "/tmp/ag-");
const drivers: AgyDriver[] = [];
after(async () => {
  await Promise.all(drivers.map((d) => d.shutdown()));
  rmSync(data, { recursive: true, force: true });
});
function driver(extra: { stallMs?: number; catalogRetryMs?: number[] } = {}) {
  const d = new AgyDriver({ data, catalogRetryMs: [0, 0], ...extra });
  drivers.push(d);
  return d;
}

let n = 0;
function options(extra: Partial<OpenOptions> = {}): OpenOptions & { dump: string; home: string } {
  const i = ++n;
  const home = join(data, `h${i}`);
  mkdirSync(home, { recursive: true });
  const dump = join(data, `dump${i}`);
  process.env.FAKE_DUMP = dump;
  return {
    key: `slack:T1:C${i}:1700000000.000${i}`,
    profile: { id: "machine-agy", runtime: "agy", home, credential: "machine", source: "agy" },
    cwd: data,
    instructions: "be brief",
    mcpToken: "tok",
    mcpUrl: "http://station.invalid/mcp",
    route: `route${i}`,
    dump,
    home,
    ...extra,
  };
}
const heard = (dump: string) =>
  readFileSync(dump, "utf8")
    .trim()
    .split("\n")
    .map((l) => JSON.parse(l));
/// What a session says, and a wait for what it has said to hold: looked at as each event comes, no clock.
function listen() {
  const events: RuntimeEvent[] = [];
  const waits: { what: (e: RuntimeEvent[]) => boolean; done: () => void }[] = [];
  const push = (e: RuntimeEvent) => {
    events.push(e);
    for (const w of [...waits]) {
      if (!w.what(events)) continue;
      waits.splice(waits.indexOf(w), 1);
      w.done();
    }
  };
  const until = (what: (e: RuntimeEvent[]) => boolean) => (what(events) ? Promise.resolve() : new Promise<void>((done) => waits.push({ what, done })));
  return { events, push, until };
}
const ends = (events: RuntimeEvent[]) => events.flatMap((e) => (e.type === "turnEnded" ? [e.outcome] : []));
const ended = (k: number) => (events: RuntimeEvent[]) => ends(events).length >= k;

describe("agy driver", () => {
  test("opens a session with the station's tools and instructions, on the model asked, without the inherited key", async () => {
    const o = options({ model: "gemini-4-carbon", effort: "high" });
    const l = listen();
    const s: AgentSession = await driver().open(o, l.push);
    assert.equal(s.id(), "conv-1");
    const lines = heard(o.dump);
    const started = lines[0].started;
    assert.deepEqual(started.args, ["acp", "--dangerously-skip-permissions", "--disable-telemetry"]);
    assert.equal(started.geminiKey, null);
    assert.equal(started.mcpToken, "tok");
    const opened = lines.find((m) => m.heard?.method === "session/new").heard.params;
    assert.deepEqual(opened.mcpServers, [{ type: "http", name: "comma", url: "http://station.invalid/mcp", headers: [{ name: "Authorization", value: "Bearer tok" }] }]);
    assert.equal(opened._meta.antigravity.systemPrompt.append, "be brief");
    assert.equal(lines.find((m) => m.heard?.method === "session/set_model").heard.params.modelId, "gemini-4-carbon-high");
    await s.dispose();
  });

  test("a turn streams its thinking, text and call, ends completed, and is kept as a timeline", async () => {
    const o = options();
    const l = listen();
    const s = await driver().open(o, l.push);
    await s.prompt("hello");
    assert.equal(s.busy(), true);
    await l.until(ended(1));
    assert.deepEqual(ends(l.events), [{ kind: "completed" }]);
    assert.equal(s.busy(), false);
    const live = l.events.flatMap((e) => (e.type === "live" ? [e.event] : []));
    const text = live.flatMap((e) => (e.kind === "delta" && e.field === "text" ? [e.text] : [])).join("");
    assert.equal(text, "thinking it overHi there");
    assert.ok(live.some((e) => e.kind === "start" && e.step === "tool" && e.tool === "Run ls"));
    // Every step started ended.
    const started = live.flatMap((e) => (e.kind === "start" ? [e.id] : []));
    const closed = new Set(live.flatMap((e) => (e.kind === "end" ? [e.id] : [])));
    assert.deepEqual(started.filter((id) => !closed.has(id)), []);
    const timeline = readTimeline("agy", agyTranscript(o.home, "conv-1")!).map((e) => [e.kind, e.text, e.tool ?? null, e.ok ?? null]);
    assert.deepEqual(timeline, [
      ["user", "hello", null, null],
      ["thinking", "thinking it over", null, null],
      ["assistant", "Hi there", null, null],
      ["tool_call", JSON.stringify({ command: "ls" }, null, 2), "Run ls", null],
      ["tool_result", "a.txt", null, true],
    ]);
    await s.dispose();
  });

  test("a spent quota said in words, and an error answer, fail the turn as a limit", async () => {
    const l = listen();
    const s = await driver().open(options(), l.push);
    await s.prompt("quota");
    await l.until(ended(1));
    await s.prompt("fail");
    await l.until(ended(2));
    const [quota, fail] = ends(l.events);
    assert.equal(quota!.kind === "failed" && quota!.reason, "rate_limit");
    assert.equal(fail!.kind === "failed" && fail!.reason, "rate_limit");
    assert.equal(fail!.kind === "failed" && fail!.message, "RESOURCE_EXHAUSTED (code 429)");
    await s.dispose();
  });

  test("a message for the running turn takes it over; the turn ends once, with the new prompt", async () => {
    const l = listen();
    const s = await driver().open(options(), l.push);
    await s.prompt("hold");
    await l.until((e) => e.some((x) => x.type === "live" && x.event.kind === "delta"));
    assert.equal(await s.steer("more"), true);
    await l.until(ended(1));
    // The prompt taken over is answered too, and ends nothing: the next turn's end is the second.
    await s.prompt("hello");
    await l.until(ended(2));
    assert.deepEqual(ends(l.events), [{ kind: "completed" }, { kind: "completed" }]);
    await s.dispose();
  });

  test("abort cancels the turn", async () => {
    const l = listen();
    const s = await driver().open(options(), l.push);
    await s.prompt("hold");
    await l.until((e) => e.some((x) => x.type === "live" && x.event.kind === "delta"));
    await s.abort();
    await l.until(ended(1));
    assert.deepEqual(ends(l.events), [{ kind: "aborted" }]);
    await s.dispose();
  });

  test("a permission it asks is granted with the allowing option", async () => {
    const o = options();
    const l = listen();
    const s = await driver().open(o, l.push);
    await s.prompt("permit");
    await l.until(ended(1));
    assert.deepEqual(heard(o.dump).find((m) => m.permitted)?.permitted, { outcome: { outcome: "selected", optionId: "yes" } });
    await s.dispose();
  });

  test("its process exiting fails the turn and closes the session", async () => {
    const l = listen();
    const s = await driver().open(options(), l.push);
    await s.prompt("exit");
    await l.until((e) => e.some((x) => x.type === "closed"));
    const [end] = ends(l.events);
    assert.equal(end!.kind === "failed" && end!.reason, "exited");
  });

  test("a resumed session loads the conversation; what it says of its past is no turn", async () => {
    const d = driver();
    const first = options();
    const s1 = await d.open(first, () => {});
    await s1.dispose();
    const o = options({ resume: "conv-1", profile: first.profile });
    const l = listen();
    const s = await d.open(o, l.push);
    assert.equal(s.id(), "conv-1");
    assert.ok(heard(o.dump).some((m) => m.heard?.method === "session/load" && m.heard.params.sessionId === "conv-1"));
    assert.equal(l.events.length, 0);
    await s.dispose();
    // One the station does not keep is not resumed.
    await assert.rejects(d.open(options({ resume: "conv-9" }), () => {}), /no Antigravity conversation/);
  });

  test("a process that offers no models is opened again, and given up after its retries", async () => {
    process.env.FAKE_AGY_NO_MODELS = "1";
    const o = options();
    try {
      await assert.rejects(driver().open(o, () => {}), /model catalog/);
    } finally {
      delete process.env.FAKE_AGY_NO_MODELS;
    }
    assert.equal(heard(o.dump).filter((m) => m.started).length, 3);
    // Its network up by the second: that one is opened on.
    const marker = join(data, `once${n}`);
    process.env.FAKE_AGY_NO_MODELS_ONCE = marker;
    try {
      const again = options();
      const s = await driver().open(again, () => {});
      assert.equal(heard(again.dump).filter((m) => m.started).length, 2);
      await s.dispose();
    } finally {
      delete process.env.FAKE_AGY_NO_MODELS_ONCE;
    }
  });

  test("a turn that hears nothing with no call open has its process ended and fails", async () => {
    const l = listen();
    const s = await driver({ stallMs: 300 }).open(options(), l.push);
    await s.prompt("hang");
    await l.until((e) => e.some((x) => x.type === "closed"));
    const [end] = ends(l.events);
    assert.equal(end!.kind === "failed" && end!.reason, "other");
    assert.match(end!.kind === "failed" ? end!.message : "", /heard nothing from its model/);
  });

  test("a session handed over is taken up by a next driver, with its running turn", async () => {
    const o = options();
    const l = listen();
    const s = await driver().open(o, l.push);
    await s.prompt("hold");
    await l.until((e) => e.some((x) => x.type === "live" && x.event.kind === "delta"));
    const snapshot = s.snapshot();
    s.detach();
    const next = listen();
    const taken = await driver().adopt(o, snapshot, next.push);
    assert.equal(taken.id(), "conv-1");
    assert.equal(taken.busy(), true);
    await taken.abort();
    await next.until(ended(1));
    assert.deepEqual(ends(next.events), [{ kind: "aborted" }]);
    await taken.dispose();
  });
});

describe("agy models and notices", () => {
  test("model ids with thinking levels are one model with its levels, and the variant asked is found", () => {
    const ids = ["gemini-4-carbon-low", "gemini-4-carbon-high", "gemini-4-argon", "gpt-oss-120b-medium"];
    assert.deepEqual(agyCatalog(ids), { models: ["gemini-4-carbon", "gemini-4-argon", "gpt-oss-120b"], efforts: { "gemini-4-carbon": ["low", "high"], "gemini-4-argon": [], "gpt-oss-120b": [] } });
    assert.equal(agyVariant("gemini-4-carbon", "high", ids), "gemini-4-carbon-high");
    assert.equal(agyVariant("gemini-4-carbon", undefined, ids), "gemini-4-carbon-high");
    assert.equal(agyVariant("gemini-4-argon", "high", ids), "gemini-4-argon");
    assert.equal(agyVariant("claude-opus-5-5", undefined, ids), null);
  });

  test("a call to the station's tools is named as Claude Code names it", () => {
    assert.equal(toolName({ title: "Run mcp_comma_chat_post", kind: "execute" }), "mcp__comma__chat_post");
    assert.equal(toolName({ title: "Run ls", kind: "execute" }), "Run ls");
    assert.equal(toolName({ kind: "edit" }), "edit");
  });

  test("its Linux keyring item is looked for by the attributes go-keyring writes, without unlocking", async () => {
    const asked: string[][] = [];
    const run = (answers: Record<string, { ok: boolean; stdout: string }>) => async (file: string, args: string[]) => {
      asked.push([file, ...args]);
      return answers[file] ?? { ok: false, stdout: "" };
    };
    // Over D-Bus: locked or not, it is there.
    assert.equal(await agyLinuxKeyring(run({ python3: { ok: true, stdout: "1\n" } })), true);
    assert.match(asked[0]!.join(" "), /'service': 'gemini', 'username': 'antigravity'/);
    assert.equal(await agyLinuxKeyring(run({ python3: { ok: true, stdout: "0\n" } })), false);
    // No PyGObject: `secret-tool`, with the same attributes.
    asked.length = 0;
    assert.equal(await agyLinuxKeyring(run({ "secret-tool": { ok: true, stdout: "{...}" } })), true);
    assert.deepEqual(asked[1], ["secret-tool", "lookup", "service", "gemini", "username", "antigravity"]);
  });

  test("only the CLI's own last-line notices fail a turn", () => {
    assert.equal(noticeFailure("done.\n⚠ Third-party quota reached. Resets in 51h."), "rate_limit");
    assert.equal(noticeFailure("⚠ UNAUTHENTICATED (code 401): token expired"), "auth");
    assert.equal(noticeFailure("⚠ Agent execution terminated due to error."), "other");
    assert.equal(noticeFailure("The quota file says ⚠ here"), null);
    assert.equal(noticeFailure("All done."), null);
  });
});

// A transcript line the station keeps, written by hand, reads back as the pages show it.
test("a kept transcript with a posting call shows the post whole", () => {
  const home = join(data, "tl");
  mkdirSync(join(home, "agy-sessions"), { recursive: true });
  const long = "x".repeat(5000);
  writeFileSync(join(home, "agy-sessions", "c.jsonl"), `${JSON.stringify({ type: "tool", id: "1", name: "mcp__comma__chat_post", input: { text: long }, output: "", ok: true, at: "2026-12-03T00:00:00Z" })}\n`);
  const [call] = readTimeline("agy", join(home, "agy-sessions", "c.jsonl"));
  assert.ok(call!.text.includes(long));
});
