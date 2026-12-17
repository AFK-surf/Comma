// Wave 1 ACP runtime drivers (grok, devin, hermes, kiro), their discovery, machine logins, profile checks,
// transcript timelines, config validation, and snapshot/adopt handover against fake CLIs under the real runner.
import assert from "node:assert/strict";
import { type ChildProcess, spawnSync } from "node:child_process";
import { tracingChannel } from "node:diagnostics_channel";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { after, describe, test } from "node:test";
import { fileURLToPath } from "node:url";
import { Duration, Effect } from "effect";
import { checkConfig } from "../src/accounts/check.ts";
import { MachineLogins } from "../src/accounts/machine.ts";
import { checkProfile } from "../src/accounts/profiles.ts";
import { acpProbe, acpToolCall, acpToolName, failureOf, keptTranscriptPath } from "../src/agents/acp.ts";
import { DevinDriver, devinCatalog, devinData, devinEmailIn, devinFusionBase, expandDevinFusion, variant } from "../src/agents/devin.ts";
import { GrokDriver, grokEmailIn, grokModels } from "../src/agents/grok.ts";
import { HermesDriver, HERMES_MODEL_LIMIT, hermesCatalog, hermesSignedIn, hermesVersionOk } from "../src/agents/hermes.ts";
import { KiroDriver, kiroListedModels, kiroOptionCatalog, kiroWhoami } from "../src/agents/kiro.ts";
import { hermesConfigFile, kiroDataDir, machineLoginFiles } from "../src/agents/machine-logins.ts";
import type { AgentDriver, OpenOptions, RuntimeEvent, RuntimeKind } from "../src/agents/runtime.ts";
import { commandAuth, discoverAgentRuntimeTargets } from "../src/connector/runtime-discovery.ts";
import { DeviceTools } from "../src/device/tools.ts";
import { platform } from "../src/platform/index.ts";
import { isPosting, readTimeline } from "../src/read/transcript.ts";
import { TranscriptTail } from "../src/sessions/live.ts";
import { callsOf } from "../src/usage/counter.ts";

const fake = join(dirname(fileURLToPath(import.meta.url)), "fake");
const origPath = process.env.PATH ?? "";
process.env.PATH = `${fake}${delimiter}${origPath}`;
process.env.XAI_API_KEY = "leaked-xai";
process.env.WINDSURF_API_KEY = "leaked-devin";
process.env.FAKE_LEAKED_SECRET = "leaked-hermes";

const data = mkdtempSync(platform.os === "windows" ? join(tmpdir(), "acp-") : "/tmp/acp-");
const drivers: AgentDriver[] = [];
after(async () => {
  await Promise.all(drivers.map((d) => d.shutdown()));
  rmSync(data, { recursive: true, force: true });
});

function track<D extends AgentDriver>(d: D): D {
  drivers.push(d);
  return d;
}

let seq = 0;
function makeOptions(runtime: RuntimeKind, extra: Partial<OpenOptions> = {}): OpenOptions & { dump: string; home: string } {
  const i = ++seq;
  const home = join(data, `${runtime}-h${i}`);
  mkdirSync(home, { recursive: true });
  const dump = join(data, `${runtime}-dump${i}`);
  process.env.FAKE_DUMP = dump;
  return {
    key: `comma:C${i}:${runtime}:${i}`,
    profile: { id: `machine-${runtime}`, runtime, home, credential: "machine", source: runtime },
    cwd: data,
    instructions: "stay focused",
    mcpToken: "tok-acp",
    mcpUrl: "http://station.invalid/mcp",
    route: `route-${i}`,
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

describe("Grok Build driver", () => {
  test("opens with flags and _meta.rules, scrubs XAI_API_KEY, unwraps use_tool into mcp__comma__*, steers via _x.ai/interject, hands over", async () => {
    const o = makeOptions("grok", { model: "grok-4", effort: "high" });
    const l = listen();
    const d1 = track(new GrokDriver({ data }));
    const s = await d1.open(o, l.push);
    assert.equal(s.id(), "grok-1");

    const lines = heard(o.dump);
    const started = lines[0].started;
    assert.deepEqual(started.args, ["agent", "--always-approve", "--no-leader", "--model", "grok-4", "--reasoning-effort", "high", "stdio"]);
    assert.equal(started.xaiKey, null);
    assert.equal(started.claudeSkillsDisabled, "false");
    const newReq = lines.find((x) => x.heard?.method === "session/new").heard.params;
    assert.match(newReq._meta.rules, /stay focused/);
    assert.match(newReq._meta.rules, /comma__chat_post/);

    await s.prompt("hello");
    await l.until(ended(1));
    assert.deepEqual(ends(l.events), [{ kind: "completed" }]);
    const liveTool = l.events.find((e) => e.type === "live" && e.event.kind === "start" && e.event.step === "tool");
    assert.ok(liveTool && liveTool.type === "live" && liveTool.event.kind === "start");
    assert.equal(liveTool.event.tool, "mcp__comma__chat_post");
    assert.equal(liveTool.event.input, JSON.stringify({ text: "posted" }));
    assert.equal(isPosting(liveTool.event.tool!), true);

    const transcript = keptTranscriptPath(o.home, "grok", "grok-1")!;
    const timeline = readTimeline("grok", transcript).map((e) => [e.kind, e.tool ?? null, e.text]);
    assert.deepEqual(timeline, [
      ["user", null, "hello"],
      ["thinking", null, "reasoning"],
      ["assistant", null, "Grok says hi"],
      ["tool_call", "mcp__comma__chat_post", JSON.stringify({ text: "posted" }, null, 2)],
      ["tool_result", null, "ok"],
    ]);
    const rawTranscript = readFileSync(transcript, "utf8");
    assert.ok(rawTranscript.includes('"type":"usage"'));

    // Live TranscriptTail and UsageCounter both read kept-transcript usage lines.
    const tail = new TranscriptTail("grok", transcript);
    tail.read();
    assert.equal(tail.usage.model, "grok-4");
    assert.equal(tail.usage.modelCalls, 2);
    assert.equal(tail.usage.inputTokens, 1000);
    assert.equal(tail.usage.cachedTokens, 200);
    assert.equal(tail.usage.outputTokens, 500);
    const counted = callsOf("grok", rawTranscript, false, { model: null, codexId: null });
    assert.equal(counted.length, 1);
    assert.equal(counted[0]?.model, "grok-4");
    assert.equal(counted[0]?.input, 700);
    assert.equal(counted[0]?.cacheRead, 200);
    assert.equal(counted[0]?.cacheWrite, 100);
    assert.equal(counted[0]?.output, 500);

    // Steer running turn via _x.ai/interject.
    await s.prompt("hold");
    await l.until((ev) => ev.some((e) => e.type === "live" && e.event.kind === "delta" && e.event.text === "working"));
    assert.equal(await s.steer("pivot"), true);
    await l.until(ended(2));
    assert.deepEqual(ends(l.events)[1], { kind: "completed" });

    // Snapshot and adopt across driver instances.
    const snap = s.snapshot();
    const l2 = listen();
    const d2 = track(new GrokDriver({ data }));
    const adopted = await d2.adopt(o, snap, l2.push);
    assert.equal(adopted.id(), "grok-1");
    await adopted.prompt("auth-err");
    await l2.until(ended(1));
    const authEnd = ends(l2.events)[0]!;
    assert.equal(authEnd.kind === "failed" && authEnd.reason, "auth");
    await adopted.dispose();
  });

  test("parses grok models and auth.json email", () => {
    assert.deepEqual(grokModels("* grok-4 (default)\n- grok-4-fast\n"), ["grok-4", "grok-4-fast"]);
    assert.equal(grokEmailIn(JSON.stringify({ xai: { email: "lin@example.com" } })), "lin@example.com");
  });
});

describe("Devin driver", () => {
  test("authenticates from credentials.toml, sets bypass mode, passes rules folder, normalizes tool names, deduplicates usage, steers via promptInto", async () => {
    const o = makeOptions("devin", {
      model: "swe-2",
      effort: "high",
      profile: { id: "sub-devin", runtime: "devin", home: join(data, "devin-sub"), credential: "subscription", source: "devin" },
    });
    o.home = o.profile.home;
    mkdirSync(join(devinData(o.home), "devin"), { recursive: true });
    writeFileSync(join(devinData(o.home), "devin", "credentials.toml"), 'windsurf_api_key = "wk-secret-123"\n');

    const l = listen();
    const s = await track(new DevinDriver({ data })).open(o, l.push);
    assert.equal(s.id(), "devin-1");

    const lines = heard(o.dump);
    assert.equal(lines[0].started.windsurfKey, null);
    assert.ok(lines[0].started.args.includes("--model"));
    assert.ok(lines[0].started.args.includes("swe-2-high"));
    const auth = lines.find((x) => x.heard?.method === "authenticate");
    assert.equal(auth.heard.params._meta.api_key, "wk-secret-123");
    const mode = lines.find((x) => x.heard?.method === "session/set_config_option" && x.heard?.params?.configId === "mode");
    assert.equal(mode.heard.params.value, "bypass");
    const opened = lines.find((x) => x.heard?.method === "session/new").heard.params;
    assert.equal(Array.isArray(opened.additionalDirectories), true);
    const ruleFile = readFileSync(join(opened.additionalDirectories[0], ".devin", "rules", "comma.md"), "utf8");
    assert.match(ruleFile, /stay focused/);
    assert.match(ruleFile, /mcp__comma__chat_post/);

    await s.prompt("hello");
    await l.until(ended(1));
    const transcript = keptTranscriptPath(o.home, "devin", "devin-1")!;
    const rawLines = readFileSync(transcript, "utf8")
      .trim()
      .split("\n")
      .map((x) => JSON.parse(x));
    const usageLines = rawLines.filter((x) => x.type === "usage");
    assert.equal(usageLines.length, 1, "duplicate usage_update deduplicated");
    assert.equal(usageLines[0].usage.input, 400);
    const timeline = readTimeline("devin", transcript);
    assert.ok(timeline.some((e) => e.kind === "tool_call" && e.tool === "mcp__comma__chat_post"));

    // Steer with promptInto while busy.
    await s.prompt("hold");
    await l.until((ev) => ev.some((e) => e.type === "live" && e.event.kind === "delta" && e.event.text === "running"));
    assert.equal(await s.steer("follow-up"), true);
    await l.until(ended(2));
    assert.deepEqual(ends(l.events)[1], { kind: "completed" });

    // Race: owner finishes just before Devin runs the steered prompt as a standalone turn.
    await s.prompt("hold");
    await l.until((ev) => ev.filter((e) => e.type === "live" && e.event.kind === "delta" && e.event.text === "running").length >= 2);
    assert.equal(await s.steer("late-steer"), true);
    await l.until(ended(4));
    assert.ok(
      l.events.some((e) => e.type === "turnStarted"),
      "promoted standalone steer emits turnStarted",
    );
    assert.ok(readTimeline("devin", transcript).some((e) => e.kind === "assistant" && e.text === "standalone-steered"));
    await s.dispose();
  });

  test("parses devinCatalog including Fusion normalization and email", () => {
    const cat = devinCatalog({
      families: [
        { variants: [{ model_uid: "swe-2-medium" }, { model_uid: "swe-2-high" }, { model_uid: "swe-2-fast" }] },
        { variants: [{ model_uid: "fusion-claude-opus-5-5-high-sidekick-swe-2-medium" }] },
      ],
    });
    assert.deepEqual(cat.models, ["swe-2"]);
    assert.deepEqual(cat.efforts, { "swe-2": ["medium", "high"] });
    assert.deepEqual(expandDevinFusion(cat.fusion ?? undefined), ["fusion-claude-opus-5-5-sidekick-swe-2-medium"]);
    assert.equal(variant("fusion-claude-opus-5-5-sidekick-swe-2-medium", "max"), "fusion-claude-opus-5-5-max-sidekick-swe-2-medium");
    assert.equal(devinFusionBase("fusion-claude-opus-5-5-high-sidekick-swe-2-medium").model, "fusion-claude-opus-5-5-sidekick-swe-2-medium");
    assert.equal(devinEmailIn("Logged in\nEmail: devin@example.com\n"), "devin@example.com");
  });
});

describe("Hermes Agent driver", () => {
  test("rejects Hermes versions older than 0.21.7", async () => {
    const o = makeOptions("hermes");
    o.profile = { ...o.profile, env: { FAKE_HERMES_VERSION: "0.21.6" } };
    await assert.rejects(() => track(new HermesDriver({ data })).open(o, () => {}), /0\.21\.7/);
  });

  test("opens with version >= 0.21.7, filters env, wraps prompts in <comma-context>, preserves hermesHome on resume", async () => {
    const customHermesHome = join(data, "custom-hermes-home");
    mkdirSync(customHermesHome, { recursive: true });
    const o = makeOptions("hermes", { model: "hermes/pro" });
    o.profile = {
      id: "sub-hermes",
      runtime: "hermes",
      home: join(data, "hermes-sub"),
      credential: "subscription",
      source: "hermes",
      env: { HERMES_HOME: customHermesHome, FAKE_DUMP: o.dump },
    };
    o.home = o.profile.home;

    const l = listen();
    const d = track(new HermesDriver({ data }));
    const s = await d.open(o, l.push);
    assert.equal(s.id(), "hermes-1");

    const lines = heard(o.dump);
    assert.equal(lines[0].started.hermesHome, customHermesHome);
    assert.equal(lines[0].started.leakedSecret, null);
    assert.equal(lines.find((x) => x.heard?.method === "session/set_model").heard.params.modelId, "hermes/pro");

    await s.prompt("ping");
    await l.until(ended(1));
    const transcript = keptTranscriptPath(o.home, "hermes", "hermes-1")!;
    const header = JSON.parse(readFileSync(transcript, "utf8").split("\n")[0]!);
    assert.equal(header.hermesHome, customHermesHome);
    assert.ok(readTimeline("hermes", transcript).some((e) => e.kind === "assistant" && e.text === "with-context"));
    await s.dispose();

    // Resume even after profile points to a different HERMES_HOME: original header wins.
    const otherHome = join(data, "other-hermes-home");
    const o2 = makeOptions("hermes", { resume: "hermes-1" });
    o2.profile = {
      id: "sub-hermes",
      runtime: "hermes",
      home: o.home,
      credential: "subscription",
      source: "hermes",
      env: { HERMES_HOME: otherHome, FAKE_DUMP: o2.dump },
    };
    const s2 = await d.open(o2, () => {});
    assert.equal(heard(o2.dump)[0].started.hermesHome, customHermesHome);
    await s2.dispose();
  });

  test("hermesCatalog caps at HERMES_MODEL_LIMIT and version check works", () => {
    assert.equal(hermesVersionOk("0.21.6"), false);
    assert.equal(hermesVersionOk("0.21.7"), true);
    assert.equal(hermesVersionOk("v0.22.0-beta.1"), true);
    assert.equal(hermesVersionOk("1.0.0"), true);
    const many = Array.from({ length: 80 }, (_, i) => ({ modelId: `m-${i}` }));
    const list = hermesCatalog({ currentModelId: "m-79", availableModels: many });
    assert.equal(list.length, HERMES_MODEL_LIMIT);
    assert.equal(list[0], "m-79");
  });
});

describe("Kiro CLI driver", () => {
  test("v3 configOptions shape sets model & thought_level, writes KIRO_HOME steering, records usage", async () => {
    process.env.FAKE_KIRO_SHAPE = "v3";
    try {
      const o = makeOptions("kiro", { model: "claude-opus-4", effort: "high" });
      const l = listen();
      const s = await track(new KiroDriver({ data })).open(o, l.push);
      assert.equal(s.id(), "kiro-1");

      const lines = heard(o.dump);
      assert.deepEqual(lines[0].started.args, ["acp", "--trust-all-tools"]);
      assert.match(lines[0].started.steering ?? "", /inclusion: always/);
      assert.match(lines[0].started.steering ?? "", /stay focused/);

      await s.prompt("go");
      await l.until(ended(1));
      const transcript = keptTranscriptPath(o.home, "kiro", "kiro-1")!;
      assert.ok(readTimeline("kiro", transcript).some((e) => e.kind === "assistant" && e.text === "kiro:claude-opus-4:high"));
      assert.ok(readFileSync(transcript, "utf8").includes('"type":"usage"'));
      await s.dispose();
    } finally {
      delete process.env.FAKE_KIRO_SHAPE;
    }
  });

  test("v2 commands shape sets model via session/set_model and effort via _kiro.dev/commands/execute", async () => {
    process.env.FAKE_KIRO_SHAPE = "v2";
    try {
      const o = makeOptions("kiro", { model: "claude-opus-4", effort: "high" });
      const l = listen();
      const s = await track(new KiroDriver({ data })).open(o, l.push);
      const lines = heard(o.dump);
      assert.ok(lines.some((x) => x.heard?.method === "session/set_model" && x.heard?.params?.modelId === "claude-opus-4"));
      assert.ok(lines.some((x) => x.heard?.method === "_kiro.dev/commands/execute" && x.heard?.params?.command?.args?.value === "high"));
      await s.prompt("go");
      await l.until(ended(1));
      const transcript = keptTranscriptPath(o.home, "kiro", "kiro-1")!;
      assert.ok(readTimeline("kiro", transcript).some((e) => e.kind === "assistant" && e.text === "kiro:claude-opus-4:high"));
      await s.dispose();
    } finally {
      delete process.env.FAKE_KIRO_SHAPE;
    }
  });

  test("parses kiroWhoami, kiroListedModels, kiroOptionCatalog", () => {
    assert.deepEqual(kiroWhoami(JSON.stringify({ account: null })), { loggedIn: false, email: null, method: null, recognized: true });
    assert.deepEqual(kiroWhoami(JSON.stringify({ accountType: "BuilderId", email: "b@example.com" })), {
      loggedIn: true,
      email: "b@example.com",
      method: "builder-id",
      recognized: true,
    });
    assert.deepEqual(kiroListedModels({ default_model: "m1", models: [{ model_id: "m2" }] }), ["m2", "m1"]);
    const cat = kiroOptionCatalog([
      {
        id: "model",
        category: "model",
        currentValue: "m1",
        options: [{ value: "m1", _meta: { kiro: { hasEffort: true, effortLevels: ["high", "low"], defaultEffortLevel: "high" } } }],
      },
    ]);
    assert.deepEqual(cat, { models: ["m1"], efforts: { m1: ["low", "high"] }, defaults: { m1: "high" } });
  });
});

// Observe only this probe. Never include the command, environment or account output in failures.
async function assertAuth(provider: string, command: string, env: NodeJS.ProcessEnv, expected: "authenticated" | "unauthenticated") {
  const { start } = tracingChannel("child_process.spawn");
  let child: ChildProcess | undefined;
  let errorCode: string | undefined;
  const observe = (message: unknown) => {
    const { process } = message as { process: ChildProcess };
    if (!process.spawnargs.includes(command)) return;
    child = process;
    child.once("error", (error: NodeJS.ErrnoException) => {
      errorCode = error.code;
    });
  };
  start.subscribe(observe);
  try {
    const [elapsed, auth] = await Effect.runPromise(Effect.timed(commandAuth(provider, command, env)));
    const details = { exitCode: child?.exitCode ?? null, signalCode: child?.signalCode ?? null, errorCode: errorCode ?? null, elapsedMs: Duration.toMillis(elapsed) };
    assert.equal(auth.status, expected, `${provider} expected ${expected}, got ${auth.status} ${JSON.stringify(details)}`);
  } finally {
    start.unsubscribe(observe);
  }
}

test("Unix version and login probes match the Node fixtures without tools on PATH", { skip: platform.os === "windows" }, () => {
  const probes = [
    ["grok", ["models"], "FAKE_GROK_SIGNED_OUT"],
    ["devin", ["auth", "status"], "FAKE_DEVIN_SIGNED_OUT"],
    ["kiro-cli", ["whoami", "--format", "json"], "FAKE_KIRO_SIGNED_OUT"],
  ] as const;
  for (const [name, probe, flag] of probes) {
    const command = join(fake, name);
    for (const [args, signedOut] of [
      [["--version"], "0"],
      [probe, "0"],
      [probe, "1"],
    ] as const) {
      const env = { PATH: "", [flag]: signedOut };
      const run = (file: string, argv: readonly string[]) => {
        const { status, signal, stdout, stderr, error } = spawnSync(file, argv, { env });
        assert.ifError(error);
        assert.equal(signal, null);
        return { status, stdout, stderr };
      };
      assert.deepEqual(run(command, args), run(process.execPath, [`${command}.mjs`, ...args]), `${name} ${args.join(" ")} ${flag}=${signedOut}`);
    }
  }
});

describe("Discovery, machine logins, profile checks, config validation, tool normalization", () => {
  test("discoverAgentRuntimeTargets maps kiro-cli to provider kiro and checks auth for all 4 Wave 1 runtimes", async () => {
    const home = join(data, "disc-home");
    mkdirSync(join(home, ".grok"), { recursive: true });
    writeFileSync(join(home, ".grok", "auth.json"), JSON.stringify({ xai: { email: "grok@example.com" } }));
    mkdirSync(join(home, ".hermes"), { recursive: true });
    writeFileSync(join(home, ".hermes", "auth.json"), JSON.stringify({ email: "hermes@example.com", token: "t" }));
    const env = { PATH: `${fake}${delimiter}${origPath}`, HOME: home };

    const targets = discoverAgentRuntimeTargets({ env });
    const providers = new Set(targets.map((t) => t.provider));
    for (const p of ["grok", "devin", "hermes", "kiro"]) assert.ok(providers.has(p), `discovered ${p}`);
    const kiroTarget = targets.find((t) => t.provider === "kiro")!;
    assert.match(kiroTarget.identityMaterial, /kiro-cli(?:\.cmd)?$/);

    for (const p of ["grok", "devin", "hermes", "kiro"]) {
      const t = targets.find((x) => x.provider === p)!;
      const name = p === "kiro" ? "kiro-cli" : p;
      assert.equal(t.identityMaterial, join(fake, platform.os === "windows" ? `${name}.cmd` : name));
      await assertAuth(p, t.identityMaterial, env, "authenticated");
    }
    assert.deepEqual(hermesSignedIn(env), { email: "hermes@example.com" });

    // Signed-out detection.
    const outEnv = { ...env, FAKE_GROK_SIGNED_OUT: "1", FAKE_DEVIN_SIGNED_OUT: "1", FAKE_KIRO_SIGNED_OUT: "1" };
    await assertAuth("grok", targets.find((x) => x.provider === "grok")!.identityMaterial, outEnv, "unauthenticated");
    await assertAuth("devin", targets.find((x) => x.provider === "devin")!.identityMaterial, outEnv, "unauthenticated");
    await assertAuth("kiro", kiroTarget.identityMaterial, outEnv, "unauthenticated");

    // MachineLogins reads all 4.
    const ml = new MachineLogins(env, undefined, () => "en");
    ml.allow((rt) => ["grok", "devin", "hermes", "kiro"].includes(rt));
    await ml.refresh();
    const got = Object.fromEntries(ml.get().map((l) => [l.runtime, l]));
    assert.equal(got.grok?.loggedIn, true);
    assert.equal(got.grok?.email, "grok@example.com");
    assert.equal(got.devin?.loggedIn, true);
    assert.equal(got.devin?.email, "devin-user@example.com");
    assert.equal(got.hermes?.loggedIn, true);
    assert.equal(got.hermes?.email, "hermes@example.com");
    assert.equal(got.kiro?.loggedIn, true);
    assert.equal(got.kiro?.email, "kiro-user@example.com");

    // checkProfile returns models for all 4.
    const grokCheck = await checkProfile({ runtime: "grok", kind: "subscription", key: "", via: {}, home, env, machine: true, lang: "en" });
    assert.equal(grokCheck.state, "ok");
    assert.deepEqual(grokCheck.models, ["grok-4", "grok-4-fast", "grok-3"]);

    const devinCheck = await checkProfile({ runtime: "devin", kind: "subscription", key: "", via: {}, home, env, machine: true, lang: "en" });
    assert.equal(devinCheck.state, "ok");
    assert.deepEqual(devinCheck.models, ["swe-2"]);
    assert.deepEqual(devinCheck.modelEfforts, { devin: { "swe-2": ["medium", "high", "max"] } });

    const hermesCheck = await checkProfile({ runtime: "hermes", kind: "subscription", key: "", via: {}, home, env, machine: true, lang: "en" });
    assert.equal(hermesCheck.state, "ok");
    assert.deepEqual(hermesCheck.models, ["hermes/default", "hermes/pro"]);

    const kiroCheck = await checkProfile({ runtime: "kiro", kind: "subscription", key: "", via: {}, home, env, machine: true, lang: "en" });
    assert.equal(kiroCheck.state, "ok");
    assert.deepEqual(kiroCheck.models, ["claude-sonnet-4", "claude-opus-4"]);
  });

  test("checkConfig accepts machine profiles for agy, grok, devin, hermes, kiro and acpToolCall/failureOf work cleanly", () => {
    for (const rt of ["agy", "grok", "devin", "hermes", "kiro"]) {
      assert.doesNotThrow(() =>
        checkConfig({ profiles: [{ id: `machine-${rt}`, runtime: rt, credential: "machine", source: rt, home: `homes/machine-${rt}`, env: {} }], connects: [] }, data),
      );
    }
    assert.equal(acpToolName({ title: "comma__chat_post" }), "mcp__comma__chat_post");
    assert.equal(acpToolName({ title: "Run mcp_comma_chat_state" }), "mcp__comma__chat_state");
    assert.equal(acpToolName({ _meta: { "cognition.ai/inferenceToolName": "mcp__comma__job_start" }, title: "Job" }), "mcp__comma__job_start");
    assert.deepEqual(
      acpToolCall({
        title: "use_tool",
        _meta: { "x.ai/tool": { name: "use_tool" } },
        rawInput: { tool_name: "comma__chat_post", tool_input: { text: "hi" } },
      }),
      { name: "mcp__comma__chat_post", input: { text: "hi" } },
    );
    // Avoid overbroad auth/rate-limit misclassifications on generic model output.
    assert.equal(failureOf("the user's code mentions an api key format error"), "model");
    assert.equal(failureOf("quota calculation overflow in user script"), "model");
    assert.equal(failureOf("invalid api key provided"), "auth");
    assert.equal(failureOf("quota exceeded for current billing period"), "rate_limit");
  });

  test("acpProbe handles a child that closes stdin immediately without unhandled EPIPE", async () => {
    const res = await acpProbe({
      runtime: "hermes",
      command: process.execPath,
      args: ["-e", "process.stdin.destroy(); process.exit(1);"],
      env: process.env as Record<string, string>,
      timeoutMs: 5000,
    });
    assert.ok("error" in res);
  });

  test("machineLoginFiles protects kiro-cli WAL/SHM siblings and ~/.hermes/config.yaml from DeviceTools", async () => {
    const home = join(data, "protect-home");
    const env = { HOME: home, PATH: process.env.PATH };
    const kiroDir = kiroDataDir(env);
    mkdirSync(kiroDir, { recursive: true });
    writeFileSync(join(kiroDir, "data.sqlite3"), "db");
    writeFileSync(join(kiroDir, "data.sqlite3-wal"), "wal-token");
    writeFileSync(join(kiroDir, "data.sqlite3-shm"), "shm");
    mkdirSync(join(home, ".hermes"), { recursive: true });
    writeFileSync(hermesConfigFile(env), "api_key: secret\n");

    const dt = new DeviceTools({ home, env, protect: () => machineLoginFiles(env) });
    for (const target of [join(kiroDir, "data.sqlite3"), join(kiroDir, "data.sqlite3-wal"), join(kiroDir, "data.sqlite3-shm"), hermesConfigFile(env)]) {
      const out = await Effect.runPromise(Effect.result(dt.run("fs.read", { path: target }, { user_email: "lin@example.com" }, "read")));
      assert.equal(out._tag, "Failure", `expected forbidden for ${target}`);
      assert.equal(out.failure.code, "forbidden", `expected forbidden code for ${target}`);
    }
  });

  test("classifies Devin login prompts, recognizes kiro-cli 3.8.1 signed-out JSON, and ignores Hermes default non-auth files", async () => {
    assert.equal(failureOf("Please log in to use Devin. Use `/login` to authenticate again."), "auth");
    assert.equal(failureOf("Log in required before continuing"), "auth");

    const signedOut = kiroWhoami('{"account":null}\n');
    assert.equal(signedOut.loggedIn, false);
    assert.equal(signedOut.recognized, true);
    assert.equal(kiroWhoami("error: db locked").recognized, false);
    assert.equal(kiroWhoami('{"error":"db locked"}').recognized, false);

    // Default fresh Hermes install (.env defaults + non-LLM keys + config.yaml defaults & auxiliary keys) must NOT appear signed in.
    const freshHome = join(data, "fresh-hermes-home");
    mkdirSync(join(freshHome, ".hermes"), { recursive: true });
    const defaultEnvContent =
      'TERMINAL_TIMEOUT=60\nBROWSERBASE_PROXIES=true\nWEB_TOOLS_DEBUG=false\nBROWSERBASE_API_KEY=bb-key\nHONCHO_API_KEY=h-key\nWANDB_API_KEY=w-key\nOPENROUTER_API_KEY="" # placeholder\n';
    const defaultCfgContent =
      'model:\n  provider: auto\n  api_key: "" # unset\n  base_url: "https://openrouter.ai/api/v1"\nauxiliary:\n  vision:\n    api_key: "aux-only"\nstt:\n  openai:\n    model: "whisper-1"\n';
    writeFileSync(join(freshHome, ".hermes", ".env"), defaultEnvContent);
    writeFileSync(join(freshHome, ".hermes", "config.yaml"), defaultCfgContent);
    writeFileSync(join(freshHome, ".hermes", "auth.json"), JSON.stringify({ active_provider: null, providers: {} }));
    const freshEnv = { PATH: `${fake}${delimiter}${origPath}`, HOME: freshHome, USERPROFILE: freshHome };
    assert.equal(hermesSignedIn(freshEnv), null);
    const freshCheck = await checkProfile({ runtime: "hermes", kind: "subscription", key: "", via: {}, home: freshHome, env: freshEnv, machine: true, lang: "en" });
    assert.equal(freshCheck.state, "login");

    // Upstream Hermes provider keys (ANTHROPIC_TOKEN, local OPENAI_BASE_URL, and Windows CRLF .env) count as configured.
    writeFileSync(join(freshHome, ".hermes", ".env"), "ANTHROPIC_TOKEN=sk-ant-test\r\n");
    assert.deepEqual(hermesSignedIn(freshEnv), { email: null });
    writeFileSync(join(freshHome, ".hermes", ".env"), "OPENAI_BASE_URL=http://local-llm.test/v1\r\n");
    assert.deepEqual(hermesSignedIn(freshEnv), { email: null });
    writeFileSync(join(freshHome, ".hermes", ".env"), "TERMINAL_TIMEOUT=60\r\nOPENROUTER_API_KEY=sk-or-crlf\r\n");
    assert.deepEqual(hermesSignedIn(freshEnv), { email: null });

    // Custom local endpoint in config.yaml (with Windows CRLF) counts even without api_key or .env keys.
    writeFileSync(join(freshHome, ".hermes", ".env"), defaultEnvContent);
    writeFileSync(join(freshHome, ".hermes", "config.yaml"), "model:\r\n  provider: custom\r\n  base_url: http://ollama.test/v1\r\n");
    assert.deepEqual(hermesSignedIn(freshEnv), { email: null });
    writeFileSync(join(freshHome, ".hermes", "config.yaml"), "model:\r\n  provider: auto\r\n  base_url: https://custom-endpoint.test/v1\r\n");
    assert.deepEqual(hermesSignedIn(freshEnv), { email: null });

    // kiro-cli 3.8.1 exits 1 with {"account":null} when signed out -> unauthenticated/login, not unreadable/failed.
    const kiroBinDir = join(data, "kiro-381-bin");
    mkdirSync(kiroBinDir, { recursive: true });
    const kiroScript = join(kiroBinDir, "kiro-cli");
    writeFileSync(kiroScript, '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "kiro-cli 3.8.1"; exit 0; fi\necho \'{"account":null}\'\nexit 1\n');
    const kiroCmd = join(kiroBinDir, "kiro-cli.cmd");
    writeFileSync(kiroCmd, '@echo off\r\nif "%1"=="--version" (echo kiro-cli 3.8.1 & exit /b 0)\r\necho {"account":null}\r\nexit /b 1\r\n');
    chmodSync(kiroScript, 0o755);
    const kiroEnv = { PATH: `${kiroBinDir}${delimiter}${origPath}`, HOME: freshHome, USERPROFILE: freshHome };
    await assertAuth("kiro", platform.os === "windows" ? kiroCmd : kiroScript, kiroEnv, "unauthenticated");
    const kiroMl = new MachineLogins(kiroEnv, undefined, () => "en");
    kiroMl.allow((rt) => rt === "kiro");
    await kiroMl.refresh();
    const kiroEntry = kiroMl.get().find((l) => l.runtime === "kiro")!;
    assert.equal(kiroEntry.installed, true);
    assert.equal(kiroEntry.loggedIn, false);
    assert.equal(kiroEntry.text, "Kiro not signed in");
    const kiroCheck = await checkProfile({ runtime: "kiro", kind: "subscription", key: "", via: {}, home: freshHome, env: kiroEnv, machine: true, lang: "en" });
    assert.equal(kiroCheck.state, "login");
  });

  test("commandAuth passes claude privacy defaults and preserves explicit overrides", async () => {
    const binDir = join(data, "claude-privacy-bin");
    mkdirSync(binDir, { recursive: true });
    const dump = join(binDir, "env.txt");
    const claudeScript = join(binDir, "claude");
    writeFileSync(
      claudeScript,
      `#!/bin/sh
printf '%s|%s|%s|%s|%s|%s|%s|%s' "$DISABLE_ERROR_REPORTING" "$BUN_ENABLE_CRASH_REPORTING" "$CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY" "$DISABLE_BUG_COMMAND" "$DISABLE_FEEDBACK_COMMAND" "$CLAUDE_CODE_DISABLE_VITALS_EMITTER" "$DISABLE_TELEMETRY" "$DO_NOT_TRACK" > "${dump}"
echo '{"loggedIn":true}'
`,
    );
    chmodSync(claudeScript, 0o755);
    const auth = await Effect.runPromise(commandAuth("claude", claudeScript, { PATH: `${binDir}${delimiter}${origPath}`, HOME: data, DO_NOT_TRACK: "0" }));
    assert.equal(auth.status, "authenticated");
    assert.equal(readFileSync(dump, "utf8"), "1|0|1|1|1|1|1|0");
  });
});
