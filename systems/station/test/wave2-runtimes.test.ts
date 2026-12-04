// Wave 2 bridge/RPC/SDK runtime drivers (dsh, pi, cursor, copilot), their discovery, machine logins, profile checks,
// transcript timelines, usage accounting, credential protection, and snapshot/adopt handover under the real runner.
import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { after, describe, test } from "node:test";
import { fileURLToPath } from "node:url";
import { Effect } from "effect";
import { checkConfig } from "../src/accounts/check.ts";
import { MachineLogins } from "../src/accounts/machine.ts";
import { checkProfile } from "../src/accounts/profiles.ts";
import { failureOf, keptTranscriptPath } from "../src/agents/acp.ts";
import { runtimeLabel } from "../src/agents/runtime.ts";
import { tr } from "../src/ops/i18n.ts";
import {
  CopilotDriver,
  copilotChatModels,
  copilotListModels,
  copilotMachineToken,
  copilotRules,
  findCopilotSdkSync,
} from "../src/agents/copilot.ts";
import { CursorDriver, cursorSignedIn, findCursorSdkSync } from "../src/agents/cursor.ts";
import { DshDriver, dshSetup, dshSignedIn, patchText } from "../src/agents/dsh.ts";
import {
  copilotConfigDir,
  copilotMachineDir,
  cursorAuthFile,
  cursorConfigAuthFile,
  dshMachineHome,
  machineLoginFiles,
  piAuthFile,
  piModelsFile,
} from "../src/agents/machine-logins.ts";
import { PiDriver, piSignedIn } from "../src/agents/pi.ts";
import { allLeft } from "../src/agents/runner.ts";
import type { AgentDriver, OpenOptions, RuntimeEvent, RuntimeKind } from "../src/agents/runtime.ts";
import { commandAuth, discoverAgentRuntimeTargets, runtimeObservation } from "../src/connector/runtime-discovery.ts";
import { DeviceTools } from "../src/device/tools.ts";
import { ConfigFile } from "../src/ops/config.ts";
import { platform } from "../src/platform/index.ts";
import { isPosting, readTimeline } from "../src/read/transcript.ts";
import { TranscriptTail } from "../src/sessions/live.ts";
import { Updates } from "../src/updates/updates.ts";
import { callsOf } from "../src/usage/counter.ts";

const fake = join(dirname(fileURLToPath(import.meta.url)), "fake");
const fakeCursorSdk = join(fake, "cursor-sdk");
const fakeCopilotSdk = join(fake, "copilot-sdk");
const origPath = process.env.PATH ?? "";
process.env.PATH = `${fake}${delimiter}${origPath}`;
process.env.DEEPSEEK_API_KEY = "leaked-dsh-key";
process.env.ANTHROPIC_API_KEY = "leaked-pi-key";

const data = mkdtempSync(platform.os === "windows" ? join(tmpdir(), "w2-") : "/tmp/w2-");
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
    mcpToken: "tok-w2",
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

describe("DeepSeek Harness (dsh) driver (real dsh-bridge.mjs)", () => {
  test("opens via --profile acp --patch, normalizes comma tool calls, steers, aborts, keeps transcript/usage, and hands over", async () => {
    const o = makeOptions("dsh", { model: "deepseek-chat", effort: "high" });
    const l = listen();
    const d1 = track(new DshDriver({ data }));
    const s = await d1.open(o, l.push);
    assert.equal(s.id(), "dsh-sess-1");

    const started = heard(o.dump)[0].started;
    assert.ok(started.args.includes("--profile") && started.args.includes("acp") && started.args.includes("--patch"));
    assert.ok(started.patch.includes("dsh-bridge.mjs"));
    assert.equal(started.mcpUrl, "http://station.invalid/mcp");
    assert.equal(started.mcpToken, "tok-w2");

    await s.prompt("hello dsh");
    await l.until(ended(1));
    assert.deepEqual(ends(l.events), [{ kind: "completed" }]);

    const transcript = keptTranscriptPath(o.home, "dsh", "dsh-sess-1")!;
    const timeline = readTimeline("dsh", transcript);
    const toolEntry = timeline.find((e) => e.kind === "tool_call" && e.tool === "mcp__comma__chat_post");
    assert.ok(toolEntry && isPosting(toolEntry.tool!));
    assert.ok(timeline.some((e) => e.kind === "assistant" && e.text.includes("dsh echo: hello dsh")));

    const tail = new TranscriptTail("dsh", transcript);
    tail.read();
    assert.equal(tail.usage.model, "deepseek-chat");
    assert.equal(tail.usage.inputTokens, 160);
    assert.equal(tail.usage.cachedTokens, 40);
    assert.equal(tail.usage.outputTokens, 25);

    const calls = callsOf("dsh", readFileSync(transcript, "utf8"), false, { model: null, codexId: null });
    assert.equal(calls.length, 1);
    assert.equal(calls[0].model, "deepseek-chat");
    assert.equal(calls[0].input, 120);
    assert.equal(calls[0].cacheRead, 40);
    assert.equal(calls[0].output, 25);

    // Steer an in-flight turn
    await s.prompt("HOLD please");
    await l.until((ev) => ev.some((e) => e.type === "live" && e.event.kind === "delta" && e.event.text.includes("holding dsh")));
    assert.equal(await s.steer("pivot now"), true);
    await l.until(ended(2));
    assert.equal(ends(l.events)[1].kind, "completed");

    // Abort an in-flight turn
    await s.prompt("HOLD abort");
    await s.abort();
    await l.until(ended(3));
    assert.equal(ends(l.events)[2].kind, "aborted");

    // Handover via snapshot / detach / adopt
    const snap = s.snapshot!();
    d1.detach!();
    await allLeft();
    const l2 = listen();
    const d2 = track(new DshDriver({ data }));
    const adopted = await d2.adopt!(o, snap, l2.push);
    assert.equal(adopted.id(), "dsh-sess-1");
    await adopted.prompt("after adopt");
    await l2.until(ended(1));
    assert.equal(ends(l2.events)[0].kind, "completed");
    await adopted.dispose();
  });

  test("dshSetup + patchText configures bridge, comma MCP server, model, and effort", () => {
    const setup = dshSetup("deepseek-chat", "high", "be concise", data, "http://station.invalid/mcp", "/tmp/dsh-bridge.mjs");
    const yaml = patchText(setup.patch);
    assert.ok(yaml.includes('"/tmp/dsh-bridge.mjs"'));
    assert.ok(yaml.includes('"http://station.invalid/mcp"'));
    assert.ok(yaml.includes('"deepseek-chat"'));
    assert.ok(yaml.includes("process.env.COMMA_STATION_MCP_TOKEN"));
  });
});

describe("Pi Coding Agent driver", () => {
  test("opens via --mode rpc --session -e, cancels extension_ui_request, normalizes tools, steers, aborts, and hands over", async () => {
    const o = makeOptions("pi", { model: "anthropic/claude-sonnet-4", effort: "medium" });
    const l = listen();
    const d1 = track(new PiDriver({ data }));
    const s = await d1.open(o, l.push);
    const sid = s.id();
    assert.ok(sid.length > 0);

    const started = heard(o.dump)[0].started;
    assert.ok(started.args.includes("--mode") && started.args.includes("rpc"));
    assert.ok(started.args.includes("--session") && started.args.includes("-e"));
    assert.equal(started.mcpUrl, "http://station.invalid/mcp");

    await s.prompt("hello pi");
    await l.until(ended(1));
    assert.deepEqual(ends(l.events), [{ kind: "completed" }]);

    // Verify extension_ui_request was automatically cancelled by the driver
    const inbound = heard(o.dump).map((x) => x.in).filter(Boolean);
    assert.ok(inbound.some((m) => m.type === "extension_ui_response" && m.id === "ui-1" && m.cancelled === true));

    const transcript = keptTranscriptPath(o.home, "pi", sid)!;
    const timeline = readTimeline("pi", transcript);
    const toolEntry = timeline.find((e) => e.kind === "tool_call" && e.tool === "mcp__comma__chat_post");
    assert.ok(toolEntry && isPosting(toolEntry.tool!));
    assert.ok(timeline.some((e) => e.kind === "assistant" && e.text.includes("pi echo: hello pi")));

    const calls = callsOf("pi", readFileSync(transcript, "utf8"), false, { model: null, codexId: null });
    assert.equal(calls.length, 1);
    assert.equal(calls[0].model, "anthropic/claude-sonnet-4");
    assert.equal(calls[0].input, 200);
    assert.equal(calls[0].cacheRead, 50);
    assert.equal(calls[0].cacheWrite, 10);
    assert.equal(calls[0].output, 45);

    // Steer
    await s.prompt("HOLD pi");
    await l.until((ev) => ev.some((e) => e.type === "live" && e.event.kind === "delta" && e.event.text.includes("holding pi")));
    assert.equal(await s.steer("pi steer text"), true);
    await l.until(ended(2));
    assert.equal(ends(l.events)[1].kind, "completed");

    // Abort
    await s.prompt("HOLD pi abort");
    await s.abort();
    await l.until(ended(3));
    assert.equal(ends(l.events)[2].kind, "aborted");

    // Handover
    const snap = s.snapshot!();
    d1.detach!();
    await allLeft();
    const l2 = listen();
    const d2 = track(new PiDriver({ data }));
    const adopted = await d2.adopt!(o, snap, l2.push);
    assert.equal(adopted.id(), sid);
    await adopted.prompt("pi after adopt");
    await l2.until(ended(1));
    assert.equal(ends(l2.events)[0].kind, "completed");
    await adopted.dispose();
  });

  test("waits for agent_settled across Pi 1.5 auto-retry instead of ending on agent_end { willRetry: true }", async () => {
    const o = makeOptions("pi", { model: "anthropic/claude-sonnet-4" });
    const l = listen();
    const d = track(new PiDriver({ data }));
    const s = await d.open(o, l.push);
    await s.prompt("RETRY");
    await l.until(ended(1));
    assert.deepEqual(ends(l.events), [{ kind: "completed" }]);
    const deltas = l.events
      .flatMap((e) => (e.type === "live" && e.event.kind === "delta" ? [e.event.text] : []))
      .join("");
    assert.match(deltas, /retry ok/);
    assert.equal(s.busy(), false);
    await s.dispose();
  });
});

describe("Cursor driver (real cursor-bridge.mjs + fake @cursor/sdk)", () => {
  test("opens, runs prompt/tool/steer/abort through cursor-bridge.mjs, records transcript/usage, and hands over", async () => {
    const o = makeOptions("cursor", { model: "composer-1.5" });
    const l = listen();
    const d1 = track(new CursorDriver({ data, sdk: fakeCursorSdk }));
    const s = await d1.open(o, l.push);
    assert.equal(s.id(), "cursor-sess-1");

    await s.prompt("hello cursor");
    await l.until(ended(1));
    assert.deepEqual(ends(l.events), [{ kind: "completed" }]);

    const transcript = keptTranscriptPath(o.home, "cursor", "cursor-sess-1")!;
    const timeline = readTimeline("cursor", transcript);
    const toolEntry = timeline.find((e) => e.kind === "tool_call" && e.tool === "mcp__comma__chat_post");
    assert.ok(toolEntry && isPosting(toolEntry.tool!));
    assert.ok(timeline.some((e) => e.kind === "assistant" && e.text.includes("cursor echo: hello cursor")));

    const calls = callsOf("cursor", readFileSync(transcript, "utf8"), false, { model: null, codexId: null });
    assert.equal(calls.length, 1);
    assert.equal(calls[0].model, "composer-1.5");
    assert.equal(calls[0].input, 150);
    assert.equal(calls[0].cacheRead, 30);
    assert.equal(calls[0].cacheWrite, 5);
    assert.equal(calls[0].output, 40);

    // Steer
    await s.prompt("HOLD cursor");
    await l.until((ev) => ev.some((e) => e.type === "live" && e.event.kind === "delta" && e.event.text.includes("holding cursor")));
    assert.equal(await s.steer("cursor steer"), true);
    await l.until(ended(2));
    assert.equal(ends(l.events)[1].kind, "completed");

    // Abort
    await s.prompt("HOLD cursor abort");
    await s.abort();
    await l.until(ended(3));
    assert.equal(ends(l.events)[2].kind, "aborted");

    // Handover
    const snap = s.snapshot!();
    d1.detach!();
    await allLeft();
    const l2 = listen();
    const d2 = track(new CursorDriver({ data, sdk: fakeCursorSdk }));
    const adopted = await d2.adopt!(o, snap, l2.push);
    assert.equal(adopted.id(), "cursor-sess-1");
    await adopted.prompt("cursor after adopt");
    await l2.until(ended(1));
    assert.equal(ends(l2.events)[0].kind, "completed");
    await adopted.dispose();
  });
});

describe("GitHub Copilot driver (real copilot-bridge.mjs + fake @microsoft/copilot-sdk)", () => {
  test("lists enabled chat models via stdin without leaking token in child env, detects 401 auth errors", async () => {
    const dump = join(data, "copilot-models-dump");
    const ok = await copilotListModels({
      sdk: fakeCopilotSdk,
      token: "gho_valid_token",
      env: { ...process.env, FAKE_DUMP: dump },
    });
    assert.equal(ok.ok, true);
    if (ok.ok) assert.deepEqual(ok.models, ["gpt-5.4", "claude-sonnet-4.5"]);
    const rec = heard(dump).find((x) => x.copilotClient)?.copilotClient;
    assert.equal(rec.hasToken, true);
    assert.equal(rec.tokenPrefix, "gho_");
    assert.equal(rec.leakedBridgeTokenInChildEnv, false);

    const bad = await copilotListModels({
      sdk: fakeCopilotSdk,
      token: "gho_expired",
      env: { ...process.env, FAKE_DUMP: dump },
    });
    assert.equal(bad.ok, false);
    if (!bad.ok) assert.equal(bad.auth, true);
  });

  test("opens, runs prompt/tool/steer/abort through copilot-bridge.mjs, records transcript/usage, and hands over", async () => {
    const copilotHomeDir = join(data, "copilot-p1");
    mkdirSync(copilotHomeDir, { recursive: true });
    const o = makeOptions("copilot", {
      model: "gpt-5.4",
      effort: "high",
      profile: {
        id: "machine-copilot",
        runtime: "copilot",
        home: copilotHomeDir,
        credential: "machine",
        source: "copilot",
        env: { COPILOT_GITHUB_TOKEN: "gho_session_tok" },
      },
    });
    const l = listen();
    const d1 = track(new CopilotDriver({ data, sdk: fakeCopilotSdk }));
    const s = await d1.open(o, l.push);
    assert.equal(s.id(), "copilot-sess-1");

    await s.prompt("hello copilot");
    await l.until(ended(1));
    assert.deepEqual(ends(l.events), [{ kind: "completed" }]);

    const transcript = keptTranscriptPath(o.profile.home, "copilot", "copilot-sess-1")!;
    const timeline = readTimeline("copilot", transcript);
    const toolEntry = timeline.find((e) => e.kind === "tool_call" && e.tool === "mcp__comma__chat_post");
    assert.ok(toolEntry && isPosting(toolEntry.tool!));
    assert.ok(timeline.some((e) => e.kind === "assistant" && e.text.includes("copilot echo: hello copilot")));

    const calls = callsOf("copilot", readFileSync(transcript, "utf8"), false, { model: null, codexId: null });
    assert.equal(calls.length, 1);
    assert.equal(calls[0].model, "gpt-5.4");
    assert.equal(calls[0].input, 200); // 300 total - 100 cacheRead
    assert.equal(calls[0].cacheRead, 100);
    assert.equal(calls[0].cacheWrite, 10);
    assert.equal(calls[0].output, 55);

    // Steer
    await s.prompt("HOLD copilot");
    await l.until((ev) => ev.some((e) => e.type === "live" && e.event.kind === "delta" && e.event.text.includes("holding copilot")));
    assert.equal(await s.steer("copilot steer"), true);
    await l.until(ended(2));
    assert.equal(ends(l.events)[1].kind, "completed");

    // Abort
    await s.prompt("HOLD copilot abort");
    await s.abort();
    await l.until(ended(3));
    assert.equal(ends(l.events)[2].kind, "aborted");

    // Handover
    const snap = s.snapshot!();
    d1.detach!();
    await allLeft();
    const l2 = listen();
    const d2 = track(new CopilotDriver({ data, sdk: fakeCopilotSdk }));
    const adopted = await d2.adopt!(o, snap, l2.push);
    assert.equal(adopted.id(), "copilot-sess-1");
    await adopted.prompt("copilot after adopt");
    await l2.until(ended(1));
    assert.equal(ends(l2.events)[0].kind, "completed");
    await adopted.dispose();
  });

  test("copilotRules & copilotChatModels helpers", () => {
    assert.ok(copilotRules("be brief").includes("comma-chat_post"));
    assert.deepEqual(
      copilotChatModels({
        data: [
          { id: "gpt-5.4", capabilities: { type: "chat", supports: { tool_calls: true } } },
          { id: "embed-1", capabilities: { type: "embeddings" } },
        ],
      }),
      ["gpt-5.4"],
    );
  });
});

describe("Wave 2 discovery, machine logins, profile checks, usage fallback & credential protection", () => {
  test("discovers dsh, pi, cursor (SDK), copilot (SDK), checks auth, MachineLogins, checkProfile, and checkConfig", async () => {
    const home = join(data, "disc-home");
    mkdirSync(join(home, ".dsh"), { recursive: true });
    writeFileSync(join(home, ".dsh", "auth.json"), JSON.stringify({ accessToken: "dsh-tok", email: "lin@example.com" }));
    mkdirSync(join(home, ".pi", "agent"), { recursive: true });
    writeFileSync(join(home, ".pi", "agent", "auth.json"), JSON.stringify({ anthropic: { type: "api_key", key: "sk-ant-test" } }));
    mkdirSync(join(home, ".cursor"), { recursive: true });
    writeFileSync(join(home, ".cursor", "auth.json"), JSON.stringify({ apiKey: "cur-key", email: "lin@example.com" }));
    mkdirSync(join(home, ".config", "github-copilot"), { recursive: true });
    writeFileSync(
      join(home, ".config", "github-copilot", "apps.json"),
      JSON.stringify({ "github.com:client": { oauth_token: "gho_app_tok", user: "lin-dev" } }),
    );

    const env = {
      PATH: `${fake}${delimiter}${origPath}`,
      HOME: home,
      XDG_CONFIG_HOME: join(home, ".config"),
      COMMA_CURSOR_SDK: fakeCursorSdk,
      COMMA_COPILOT_SDK: fakeCopilotSdk,
    };

    assert.equal(findCursorSdkSync(undefined, env), fakeCursorSdk);
    assert.equal(findCopilotSdkSync(undefined, env), fakeCopilotSdk);
    assert.deepEqual(dshSignedIn(env), { email: "lin@example.com" });
    assert.deepEqual(piSignedIn(env), { email: null });
    assert.deepEqual(cursorSignedIn(env), { email: "lin@example.com", apiKey: "cur-key" });
    assert.deepEqual(copilotMachineToken(env), { token: "gho_app_tok", user: "lin-dev" });

    const targets = discoverAgentRuntimeTargets({ env });
    for (const provider of ["dsh", "pi", "cursor", "copilot"]) {
      assert.ok(targets.some((t) => t.provider === provider), `expected target for ${provider}`);
    }

    const cursorTarget = targets.find((t) => t.provider === "cursor")!;
    const cursorObs = await Effect.runPromise(runtimeObservation(cursorTarget, env));
    assert.equal(cursorObs.ready, true);
    assert.equal(cursorObs.version, "1.2.3-fake");
    assert.equal(cursorObs.auth_ready, true);

    const copilotTarget = targets.find((t) => t.provider === "copilot")!;
    const copilotObs = await Effect.runPromise(runtimeObservation(copilotTarget, env));
    assert.equal(copilotObs.ready, true);
    assert.equal(copilotObs.version, "0.7.0-fake");
    assert.equal(copilotObs.auth_ready, true);

    for (const provider of ["dsh", "pi", "cursor", "copilot"]) {
      const target = targets.find((t) => t.provider === provider)!;
      const auth = await Effect.runPromise(commandAuth(provider, target.identityMaterial, env));
      assert.equal(auth.status, "authenticated", `expected authenticated for ${provider}`);
    }

    const logins = new MachineLogins(env, undefined, () => "en", undefined, data);
    logins.allow((rt) => ["dsh", "pi", "cursor", "copilot"].includes(rt));
    await logins.refresh();
    const got = Object.fromEntries(logins.get().map((l) => [l.runtime, l]));
    for (const rt of ["dsh", "pi", "cursor", "copilot"] as const) {
      assert.equal(got[rt]?.installed, true, `${rt} installed`);
      assert.equal(got[rt]?.loggedIn, true, `${rt} loggedIn`);
      assert.equal(got[rt]?.usable, true, `${rt} usable`);
    }

    const dshCheck = await checkProfile({ runtime: "dsh", kind: "subscription", key: "", via: {}, home, env, machine: true, lang: "en" });
    assert.equal(dshCheck.state, "ok");
    const piCheck = await checkProfile({ runtime: "pi", kind: "subscription", key: "", via: {}, home, env, machine: true, lang: "en" });
    assert.equal(piCheck.state, "ok");
    const cursorCheck = await checkProfile({ runtime: "cursor", kind: "subscription", key: "", via: {}, home, env, machine: true, lang: "en" });
    assert.equal(cursorCheck.state, "ok");
    const copilotCheck = await checkProfile({ runtime: "copilot", kind: "subscription", key: "", via: {}, home, env, data, machine: true, lang: "en" });
    assert.equal(copilotCheck.state, "ok");
    assert.deepEqual(copilotCheck.models, ["gpt-5.4", "claude-sonnet-4.5"]);

    for (const rt of ["dsh", "pi", "cursor", "copilot"]) {
      assert.doesNotThrow(() =>
        checkConfig({ profiles: [{ id: `machine-${rt}`, runtime: rt, credential: "machine", source: rt, home: `homes/machine-${rt}`, env: {} }], connects: [] }, data),
      );
    }
  });

  test("CLI-only Cursor and Copilot without installed SDKs are not advertised ready, usable, or ok", async () => {
    const cliRoot = join(data, "cli-only-sdk");
    const bin = join(cliRoot, "bin");
    const home = join(cliRoot, "home");
    const isolatedData = join(cliRoot, "data");
    mkdirSync(bin, { recursive: true });
    mkdirSync(home, { recursive: true });
    mkdirSync(isolatedData, { recursive: true });
    for (const name of ["cursor-agent", "copilot"]) {
      writeFileSync(join(bin, name), "#!/bin/sh\necho 1.0.0\n");
      chmodSync(join(bin, name), 0o755);
      writeFileSync(join(bin, `${name}.cmd`), "@echo off\r\necho 1.0.0\r\n");
    }
    const env: Record<string, string> = {
      PATH: `${bin}${delimiter}/usr/bin${delimiter}/bin`,
      HOME: home,
      CURSOR_API_KEY: "cur-key",
      GH_TOKEN: "gho_tok",
    };

    const targets = discoverAgentRuntimeTargets({ env, data: isolatedData });
    assert.equal(targets.some((t) => t.provider === "cursor"), false);
    assert.equal(targets.some((t) => t.provider === "copilot"), false);

    const logins = new MachineLogins(env, undefined, () => "en", undefined, isolatedData);
    logins.allow((rt) => rt === "cursor" || rt === "copilot");
    await logins.refresh();
    for (const rt of ["cursor", "copilot"] as const) {
      const entry = logins.get().find((x) => x.runtime === rt)!;
      assert.equal(entry.installed, false, `${rt} must not report installed without SDK`);
      assert.equal(entry.usable, false, `${rt} must not report usable without SDK`);
      const checked = await checkProfile({ runtime: rt, kind: "subscription", key: "", via: {}, home, env, data: isolatedData, machine: true, lang: "en" });
      assert.equal(checked.state, "failed", `${rt} checkProfile must fail without SDK`);
    }

    const prevCursor = process.env.COMMA_CURSOR_SDK;
    const prevCopilot = process.env.COMMA_COPILOT_SDK;
    delete process.env.COMMA_CURSOR_SDK;
    delete process.env.COMMA_COPILOT_SDK;
    try {
      const curOpt = makeOptions("cursor");
      await assert.rejects(() => new CursorDriver({ data: isolatedData }).open(curOpt, () => {}), /Cursor SDK/);
      const copOpt = makeOptions("copilot");
      await assert.rejects(() => new CopilotDriver({ data: isolatedData }).open(copOpt, () => {}), /Copilot SDK/);
    } finally {
      if (prevCursor !== undefined) process.env.COMMA_CURSOR_SDK = prevCursor;
      if (prevCopilot !== undefined) process.env.COMMA_COPILOT_SDK = prevCopilot;
    }
  });

  test("usage counter falls back to runtime when kept transcript usage line omits model", () => {
    const raw = `${JSON.stringify({ at: "2026-12-03T00:00:00Z", type: "usage", run: "r1", model: null, usage: { input: 10, cacheRead: 2, cacheWrite: 0, output: 5 } })}\n`;
    const calls = callsOf("dsh", raw, false, { model: null, codexId: null });
    assert.equal(calls.length, 1);
    assert.equal(calls[0].model, "dsh");
    assert.equal(calls[0].input, 10);
    assert.equal(calls[0].output, 5);
  });

  test("machineLoginFiles protects dsh, pi, cursor, copilot credentials from DeviceTools", async () => {
    const home = join(data, "prot-w2-home");
    const env = { PATH: process.env.PATH, HOME: home, XDG_CONFIG_HOME: join(home, ".config") };
    mkdirSync(dshMachineHome(env), { recursive: true });
    writeFileSync(join(dshMachineHome(env), "auth.json"), "{}");
    mkdirSync(dirname(piAuthFile(env)), { recursive: true });
    writeFileSync(piAuthFile(env), "{}");
    writeFileSync(piModelsFile(env), "{}");
    mkdirSync(dirname(cursorAuthFile(env)), { recursive: true });
    writeFileSync(cursorAuthFile(env), "{}");
    mkdirSync(dirname(cursorConfigAuthFile(env)), { recursive: true });
    writeFileSync(cursorConfigAuthFile(env), "{}");
    mkdirSync(copilotMachineDir(env), { recursive: true });
    writeFileSync(join(copilotMachineDir(env), "github-token"), "gho_secret");
    mkdirSync(copilotConfigDir(env), { recursive: true });
    writeFileSync(join(copilotConfigDir(env), "apps.json"), "{}");

    const tools = new DeviceTools({ home, env, protect: () => machineLoginFiles(env) });
    for (const target of [
      join(dshMachineHome(env), "auth.json"),
      piAuthFile(env),
      piModelsFile(env),
      cursorAuthFile(env),
      cursorConfigAuthFile(env),
      join(copilotMachineDir(env), "github-token"),
      join(copilotConfigDir(env), "apps.json"),
    ]) {
      const res = await Effect.runPromise(Effect.result(tools.run("fs.read", { path: target }, { user_email: "lin@example.com" }, "read")));
      assert.equal(res._tag, "Failure", `expected DeviceTools to block ${target}`);
      assert.equal(res.failure.code, "forbidden", `expected forbidden for ${target}`);
    }
  });

  test("Updates installs @cursor/sdk and @microsoft/copilot-sdk into <data>/runtimes/{cursor,copilot}", async () => {
    const sdkRoot = join(data, "sdk-updater");
    const appDir = join(sdkRoot, "app");
    const sdkData = join(sdkRoot, "data");
    const bin = join(sdkRoot, "bin");
    mkdirSync(appDir, { recursive: true });
    mkdirSync(sdkData, { recursive: true });
    mkdirSync(bin, { recursive: true });

    // Fake npm that writes the requested SDK package.json into --prefix/lib/node_modules/<pkg>.
    const npmScript = join(bin, "fake-npm.mjs");
    writeFileSync(
      npmScript,
      `import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const args = process.argv.slice(2);
const prefix = args[args.indexOf("--prefix") + 1];
const spec = args[args.length - 1];
const pkg = spec.replace(/@latest$/, "");
const ver = pkg === "@cursor/sdk" ? "1.4.0" : "0.9.0";
const dir = join(prefix, "lib", "node_modules", ...pkg.split("/"));
mkdirSync(dir, { recursive: true });
writeFileSync(join(dir, "package.json"), JSON.stringify({ name: pkg, version: ver }));
`,
    );
    writeFileSync(join(bin, "npm"), `#!/bin/sh\nexec "${process.execPath}" "${npmScript}" "$@"\n`);
    chmodSync(join(bin, "npm"), 0o755);
    writeFileSync(join(bin, "npm.cmd"), `@echo off\r\n"${process.execPath}" "${npmScript}" %*\r\n`);

    const registry = createServer((req, res) => {
      res.setHeader("content-type", "application/json");
      if (req.url === "/@cursor/sdk/latest") return res.end(JSON.stringify({ version: "1.4.0" }));
      if (req.url === "/@microsoft/copilot-sdk/latest") return res.end(JSON.stringify({ version: "0.9.0" }));
      res.statusCode = 404;
      res.end("{}");
    });
    await new Promise<void>((resolve) => registry.listen(0, "127.0.0.1", resolve));
    const addr = registry.address();
    const port = typeof addr === "object" && addr ? addr.port : 0;
    const env: Record<string, string> = { PATH: `${bin}${delimiter}${dirname(process.execPath)}`, HOME: sdkRoot };
    const updates = new Updates({
      app: appDir,
      data: sdkData,
      config: new ConfigFile(join(sdkData, "config.json")),
      origin: () => null,
      env,
      registry: `http://127.0.0.1:${port}`,
    });

    try {
      await updates.check();
      const beforeCursor = updates.get("en").find((x) => x.id === "cursor")!;
      const beforeCopilot = updates.get("en").find((x) => x.id === "copilot")!;
      assert.equal(beforeCursor.installed, false);
      assert.equal(beforeCursor.updatable, true);
      assert.equal(beforeCursor.latest, "1.4.0");
      assert.equal(beforeCopilot.installed, false);
      assert.equal(beforeCopilot.updatable, true);
      assert.equal(beforeCopilot.latest, "0.9.0");

      const waitIdle = (id: string) =>
        new Promise<void>((resolve) => {
          const check = () => {
            if (updates.get("en").find((x) => x.id === id)?.state !== "updating") {
              stop();
              resolve();
            }
          };
          const stop = updates.changes(check);
          check();
        });

      await updates.update("cursor", "en");
      await waitIdle("cursor");
      await updates.update("copilot", "en");
      await waitIdle("copilot");

      const afterCursor = updates.get("en").find((x) => x.id === "cursor")!;
      const afterCopilot = updates.get("en").find((x) => x.id === "copilot")!;
      assert.equal(afterCursor.installed, true);
      assert.equal(afterCursor.version, "1.4.0");
      assert.equal(afterCursor.state, "idle");
      assert.equal(afterCopilot.installed, true);
      assert.equal(afterCopilot.version, "0.9.0");
      assert.equal(afterCopilot.state, "idle");
      assert.ok(findCursorSdkSync(sdkData, env));
      assert.ok(findCopilotSdkSync(sdkData, env));
    } finally {
      await updates.close();
      await new Promise<void>((resolve) => registry.close(() => resolve()));
    }
  });

  test("failureOf classifies missing API key errors as auth", () => {
    assert.equal(
      failureOf("No API key found for the selected model.\n\nUse /login to log into a provider via OAuth or API key."),
      "auth",
    );
    assert.equal(failureOf("Missing API key for provider"), "auth");
    assert.equal(failureOf("Model not found: unknown-model"), "model");
  });

  test("checkProfile reports localized notInstalled for missing CLI runtimes", async () => {
    const emptyRoot = join(data, "missing-cli-check");
    const emptyBin = join(emptyRoot, "bin");
    const emptyHome = join(emptyRoot, "home");
    mkdirSync(emptyBin, { recursive: true });
    mkdirSync(join(emptyHome, ".dsh"), { recursive: true });
    writeFileSync(join(emptyHome, ".dsh", "auth.json"), JSON.stringify({ accessToken: "stale-tok", email: "lin@example.com" }));
    mkdirSync(join(emptyHome, ".pi", "agent"), { recursive: true });
    writeFileSync(join(emptyHome, ".pi", "agent", "auth.json"), JSON.stringify({ anthropic: { type: "api_key", key: "sk-stale" } }));

    const env: Record<string, string> = { PATH: emptyBin, HOME: emptyHome };
    for (const rt of ["agy", "grok", "devin", "hermes", "kiro", "dsh", "pi"] as const) {
      for (const lang of ["en", "zh"] as const) {
        const res = await checkProfile({ runtime: rt, kind: "subscription", key: "", via: {}, home: emptyHome, env, machine: true, lang });
        assert.equal(res.state, "failed", `${rt} (${lang}) should fail when CLI is missing`);
        assert.equal(res.detail, tr(lang, "station.machine.notInstalled", { name: runtimeLabel(rt) }), `${rt} (${lang}) localized notInstalled`);
      }
    }
  });
});
