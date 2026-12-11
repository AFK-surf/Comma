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
import { AgyDriver, agyCatalog, agyCredentialIn, agyLinuxKeyring, agySignedIn, agyVariant, agyTranscript, noticeFailure, rfc3339Ms, toolName } from "../src/agents/agy.ts";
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

  test("its sign-in file counts only while it holds a credential; an empty or other file is as none, and the keyring is asked", { skip: process.platform !== "darwin" && process.platform !== "linux" }, async () => {
    const home = mkdtempSync(join(tmpdir(), "agy-signin-"));
    try {
      const env = { HOME: home, USERPROFILE: home };
      const file = join(home, ".gemini", "antigravity-cli", "antigravity-oauth-token");
      mkdirSync(dirname(file), { recursive: true });
      // The OS keyring as the station asks it here (macOS `security`, the Linux Secret Service over D-Bus).
      const keyring = (has: boolean) => async (command: string) =>
        command === "security" ? { ok: has, stdout: "" } : command === "python3" ? { ok: true, stdout: has ? "1\n" : "0\n" } : { ok: false, stdout: "" };
      const signedIn = async (text: string | null, has = false) => {
        rmSync(file, { force: true });
        if (text !== null) writeFileSync(file, text);
        return agySignedIn(env, keyring(has));
      };
      assert.equal(await signedIn(null), null);
      assert.equal(await signedIn(""), null);
      assert.equal(await signedIn("not json"), null);
      assert.equal(await signedIn(JSON.stringify({ auth_method: "consumer", id_token_email: "lin@example.com", token: { token_type: "Bearer" } })), null);
      assert.deepEqual(
        await signedIn(JSON.stringify({ auth_method: "consumer", id_token_email: "lin@example.com", token: { access_token: "a", token_type: "Bearer" } })),
        { email: "lin@example.com" },
      );
      assert.deepEqual(await signedIn("", true), { email: null });
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("a sign-in file holds a credential only while its access token may still work, by the time it was read; its expiry is read as a real RFC 3339 time", () => {
    const now = Date.UTC(2026, 11, 11, 10, 0, 0);
    const file = (token: unknown) => JSON.stringify({ id_token_email: "lin@example.com", token });
    // No access token, or only white space.
    for (const token of [undefined, null, "a", [], {}, { access_token: "" }, { access_token: "   " }, { access_token: "\t\n" }, { access_token: 1 }])
      assert.equal(agyCredentialIn(file(token), now), false, JSON.stringify(token));
    assert.equal(agyCredentialIn("not json", now), false);
    // A refresh token renews it, whatever its expiry; a blank one renews nothing.
    assert.equal(agyCredentialIn(file({ access_token: "a", refresh_token: "r", expiry: "2026-01-01T00:00:00Z" }), now), true);
    assert.equal(agyCredentialIn(file({ access_token: "a", refresh_token: " ", expiry: "2026-01-01T00:00:00Z" }), now), false);
    // Without one: no expiry said (none, or Go's zero time), or one still ahead.
    for (const expiry of [undefined, null, "", "0001-01-01T00:00:00Z", "2026-12-11T10:00:00.001Z", "2026-12-11T19:00:01+09:00"])
      assert.equal(agyCredentialIn(file({ access_token: "a", expiry }), now), true, String(expiry));
    for (const expiry of ["1970-01-01T00:00:00Z", "2026-12-11T10:00:00Z", "2026-12-11T09:59:59.999999999Z", "2027-02-30T00:00:00Z", "2026-13-01T00:00:00Z", "2027-01-01", "tomorrow", 1_900_000_000_000, {}])
      assert.equal(agyCredentialIn(file({ access_token: "a", expiry }), now), false, String(expiry));
    // Read as RFC 3339: leap days, offsets and fractions as they are; anything out of range is no time.
    assert.equal(rfc3339Ms("2028-02-29T00:00:00Z"), Date.UTC(2028, 1, 29));
    assert.equal(rfc3339Ms("2100-02-29T00:00:00Z"), null);
    assert.equal(rfc3339Ms("2000-02-29T00:00:00Z"), Date.UTC(2000, 1, 29));
    assert.equal(rfc3339Ms("2026-12-11T19:00:00.5+09:00"), Date.UTC(2026, 11, 11, 10, 0, 0, 500));
    assert.equal(rfc3339Ms("2026-12-11T05:30:00-04:30"), Date.UTC(2026, 11, 11, 10, 0, 0));
    assert.equal(rfc3339Ms("0001-01-01T00:00:00Z"), -62_135_596_800_000);
    for (const text of ["2026-12-11T24:00:00Z", "2026-12-11T10:60:00Z", "2026-12-11T10:00:60Z", "2026-12-11T10:00:00+24:00", "2026-12-11T10:00:00+01:60", "2026-12-11 10:00:00Z", "2026-12-11T10:00:00", "2026-04-31T00:00:00Z"])
      assert.equal(rfc3339Ms(text), null, text);
  });

  test("its sign-in file is read asynchronously, and checked at the time the read ended", async () => {
    const env = { HOME: join(tmpdir(), "agy-home-never-made"), USERPROFILE: join(tmpdir(), "agy-home-never-made") };
    const noItem = async () => ({ ok: false, stdout: "" });
    const at = Date.UTC(2026, 11, 11, 10, 0, 0);
    let clock = at - 1;
    const read = Promise.withResolvers<string>();
    const paths: string[] = [];
    const signedIn = agySignedIn(env, noItem, (path) => (paths.push(path), read.promise), () => clock);
    // Asked for, not yet read: by the time it is, its expiry has passed.
    assert.deepEqual(paths, [join(env.HOME, ".gemini", "antigravity-cli", "antigravity-oauth-token")]);
    clock = at;
    read.resolve(JSON.stringify({ id_token_email: "lin@example.com", token: { access_token: "a", expiry: "2026-12-11T10:00:00Z" } }));
    assert.equal(await signedIn, null);
    const text = JSON.stringify({ id_token_email: "lin@example.com", token: { access_token: "a", expiry: "2026-12-11T10:00:00Z" } });
    assert.deepEqual(await agySignedIn(env, noItem, async () => text, () => at - 1), { email: "lin@example.com" });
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
