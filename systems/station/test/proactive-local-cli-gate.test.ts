// REQ-GOV-05 at the station (src/tasks/proactive-local-cli.ts): a proactive Task's task.invite starts a local CLI
// Session only as the person allowed (their switch here) and confirmed (one generation, its binding) on this computer.
// Every other invite is refused before anything is written: no Session, no thread, no agent process.
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { createServer, request } from "node:http";
import { join } from "node:path";
import { test } from "node:test";
import { localAdminHandler } from "../src/accounts/local-admin.ts";
import { agySignedIn } from "../src/agents/agy.ts";
import {
  ASYNC_SIGN_IN_FRESH_MS,
  ASYNC_SIGN_IN_WAIT_MS,
  AsyncSignIn,
  LOCAL_CLI_CONSENT_REQUIRED,
  LOCAL_CLI_RUNTIMES,
  LocalCliConsent,
  LocalCliRefusal,
  localCliRunsHere,
  realDirectory,
  SHOW_RUNNABLE,
} from "../src/tasks/proactive-local-cli.ts";
import { INVITE, LEAVE, PUT, Tasks } from "../src/tasks/tasks.ts";
import { Rig, settle, testClock, type Setup } from "./hub-fakes.ts";

type Json = any;

const USER = "user_ada";
const WORKSPACE = "ws_personal";
const DEVICE = "dev_mac_1";
const PEER = "salix";

/// A grant as the desktop app makes it: against the scope's revision it last saw (here, the current one).
function granted(lc: LocalCliConsent, input: Json): Json {
  return { ...input, revision: lc.revision({ user_id: input.user_id, workspace_id: input.workspace_id, device_id: input.device_id }) };
}

function station(setup: Setup = {}) {
  const clock = testClock();
  const rig = new Rig({ ...setup, clock: clock.clock });
  const tasks = new Tasks(rig.hub, () => null);
  rig.hub.setTasks(tasks);
  const project = join(rig.dir, "project");
  const other = join(rig.dir, "other");
  mkdirSync(project, { recursive: true });
  mkdirSync(other, { recursive: true });
  const binding = (over: Json = {}) => ({ user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE, runtime: "claude", target_dir: project, ...over });
  const enable = (over: Json = {}, enabled = true) =>
    tasks.localCli.setPreference(granted(tasks.localCli, { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE, runtime: "claude", enabled, ...over }));
  const confirm = (generation: string, over: Json = {}, ttlMs = 60_000) =>
    tasks.localCli.recordConfirmation({ action_generation: generation, expires_at_ms: rig.hub.now() + ttlMs, binding: binding(over) }, false);
  const invite = (task: string, gate: Json | undefined, start: Json = {}, inviteId?: string) =>
    tasks.handle(PEER, {
      method: INVITE,
      task,
      ...(inviteId ? { invite_id: inviteId } : {}),
      start: {
        requester: "ada@example.com",
        title: "proposal",
        proactive: true,
        ...(gate === undefined ? {} : { proactive_local_cli: gate }),
        ...start,
      },
    });
  const gate = (generation: string, over: Json = {}) => ({ ...binding(over), action_generation: generation });
  /// What was made: Sessions in the store, and agent processes started.
  const made = () => ({ sessions: rig.store.listSessions().length, processes: rig.claude.sessions.length + rig.codex.sessions.length + rig.dsh.sessions.length });
  return { clock, rig, tasks, project, other, binding, enable, confirm, invite, gate, made, close: () => rig.close() };
}

async function refused(promise: Promise<Json>, why: RegExp) {
  await assert.rejects(promise, (e: Error) => {
    assert.ok(e.message.startsWith(LOCAL_CLI_CONSENT_REQUIRED), e.message);
    assert.match(e.message, why);
    return true;
  });
}

test("a confirmed launch with the switch on starts one Session in the confirmed directory; the same invite again is the same Session", async () => {
  const s = station();
  s.enable();
  s.confirm("gen-1");
  const first = await s.invite("task-1", s.gate("gen-1"));
  const row = s.rig.store.getSession(first.session)!;
  assert.equal(row.runtime, "claude");
  assert.equal(row.cwd, realpathSync(s.project));
  // Salix asks again (its answer was lost): admitted, and nothing new is made.
  const again = await s.invite("task-1", s.gate("gen-1"));
  assert.equal(again.session, first.session);
  assert.deepEqual(s.made(), { sessions: 1, processes: 0 });
  await s.close();
});

test("with the switch off (never set, or turned off after confirming) nothing starts", async () => {
  const s = station();
  await refused(s.invite("task-1", s.gate("gen-1")), /not allowed/);
  s.enable();
  s.confirm("gen-2");
  s.enable({}, false);
  await refused(s.invite("task-2", s.gate("gen-2")), /not allowed|not confirmed/);
  assert.deepEqual(s.made(), { sessions: 0, processes: 0 });
  await s.close();
});

test("a proactive Task without the launch binding, or without a generation, is refused", async () => {
  const s = station();
  s.enable();
  await refused(s.invite("task-1", undefined), /not confirmed/);
  await refused(s.invite("task-2", { ...s.binding() }), /no action generation/);
  await refused(s.invite("task-3", s.gate("never-confirmed")), /not confirmed on this computer/);
  assert.deepEqual(s.made(), { sessions: 0, processes: 0 });
  await s.close();
});

test("a confirmation is for its directory, runtime and account: another directory, runtime or user on a shared Mac is refused", async () => {
  const s = station();
  s.enable();
  s.enable({ runtime: "codex" });
  s.confirm("gen-1");
  await refused(s.invite("task-1", s.gate("gen-1", { target_dir: s.other })), /differs/);
  await refused(s.invite("task-2", s.gate("gen-1", { runtime: "codex" })), /differs/);
  await refused(s.invite("task-3", s.gate("gen-1"), { runtime: "codex" }), /runtime differs/);
  await refused(s.invite("task-4", s.gate("gen-1"), { cwd: s.other }), /working directory differs/);
  // Another account of this Mac has no switch of its own: Ada's confirmation is not its.
  await refused(s.invite("task-5", s.gate("gen-1", { user_id: "user_bob" })), /not allowed/);
  s.enable({ user_id: "user_bob" });
  await refused(s.invite("task-6", s.gate("gen-1", { user_id: "user_bob" })), /differs/);
  assert.deepEqual(s.made(), { sessions: 0, processes: 0 });
  // The confirmation was not used by any of them: the right launch still starts.
  await s.invite("task-7", s.gate("gen-1"));
  assert.deepEqual(s.made(), { sessions: 1, processes: 0 });
  await s.close();
});

test("a directory reached through a link is the directory it resolves to", async () => {
  const s = station();
  const link = join(s.rig.dir, "link-to-project");
  symlinkSync(s.project, link);
  s.enable();
  s.confirm("gen-1", { target_dir: link });
  const made = await s.invite("task-1", s.gate("gen-1"));
  assert.equal(s.rig.store.getSession(made.session)!.cwd, realpathSync(s.project));
  await s.close();
});

test("a used generation never starts another Task, nor the same Task from another peer", async () => {
  const s = station();
  s.enable();
  s.confirm("gen-1");
  await s.invite("task-1", s.gate("gen-1"));
  await refused(s.invite("task-2", s.gate("gen-1")), /used for another launch/);
  await refused(
    s.tasks.handle("salix:other", { method: INVITE, task: "task-1", start: { requester: "ada@example.com", proactive: true, proactive_local_cli: s.gate("gen-1") } }),
    /used for another launch/,
  );
  // Confirming the used generation again does not make it new.
  assert.throws(
    () => s.confirm("gen-1"),
    (e: unknown) => e instanceof LocalCliRefusal && e.code === "generation_used",
  );
  await refused(s.invite("task-3", s.gate("gen-1")), /used for another launch/);
  assert.deepEqual(s.made(), { sessions: 1, processes: 0 });
  await s.close();
});

test("a confirmation that has ended starts nothing", async () => {
  const s = station();
  s.enable();
  s.confirm("gen-1", {}, 30_000);
  await s.clock.adjust(30_000);
  await refused(s.invite("task-1", s.gate("gen-1")), /ended|not confirmed/);
  assert.throws(
    () => s.confirm("gen-2", {}, 0),
    (e: unknown) => e instanceof LocalCliRefusal && e.code === "expired",
  );
  assert.deepEqual(s.made(), { sessions: 0, processes: 0 });
  await s.close();
});

test("a refusal is kept by invite id: the same invite asked again after the switch is turned on is still refused", async () => {
  const s = station();
  await refused(s.invite("task-1", s.gate("gen-1"), {}, "invite-1"), /not allowed/);
  s.enable();
  s.confirm("gen-1");
  await assert.rejects(s.invite("task-1", s.gate("gen-1"), {}, "invite-1"), new RegExp(LOCAL_CLI_CONSENT_REQUIRED));
  assert.deepEqual(s.made(), { sessions: 0, processes: 0 });
  await s.close();
});

test("a confirmation is recorded only while the switch is on and for a directory that exists", async () => {
  const s = station();
  assert.throws(
    () => s.confirm("gen-1"),
    (e: unknown) => e instanceof LocalCliRefusal && e.code === "local_cli_preference_disabled",
  );
  s.enable();
  assert.throws(
    () => s.confirm("gen-2", { target_dir: join(s.rig.dir, "missing") }),
    (e: unknown) => e instanceof LocalCliRefusal && e.code === "target_dir_missing",
  );
  assert.deepEqual(
    s.tasks.localCli.preferences(USER, WORKSPACE, DEVICE).map((p) => [p.runtime, p.enabled]),
    [
      ["claude", true],
      ["codex", false],
      ["cursor", false],
      ["dsh", false],
      ["agy", false],
    ],
  );
  await s.close();
});

test("an invite that is not a proactive local launch is not this gate's", async () => {
  const s = station();
  const made = await s.tasks.handle(PEER, { method: INVITE, task: "task-1", start: { requester: "ada@example.com", title: "plain", runtime: "claude" } });
  assert.equal(s.rig.store.getSession(made.session)!.cwd, null);
  await s.close();
});

test("a launch whose Session was never made used nothing: asked again after the switch is turned off, it is refused", async () => {
  const s = station();
  // This station has no Cursor account: the Session cannot be made, after the gate admitted the launch.
  s.enable({ runtime: "cursor" });
  s.confirm("gen-1", { runtime: "cursor" });
  await assert.rejects(s.invite("task-1", s.gate("gen-1", { runtime: "cursor" })), /no cursor profile/);
  assert.deepEqual(s.made(), { sessions: 0, processes: 0 });
  s.enable({ runtime: "cursor" }, false);
  await refused(s.invite("task-1", s.gate("gen-1", { runtime: "cursor" })), /not allowed/);
  assert.deepEqual(s.made(), { sessions: 0, processes: 0 });
  await s.close();
});

test("a launch whose Session is here is the same Session when asked again, even after the switch is turned off", async () => {
  const s = station();
  s.enable();
  s.confirm("gen-1");
  const first = await s.invite("task-1", s.gate("gen-1"));
  s.enable({}, false);
  const again = await s.invite("task-1", s.gate("gen-1"));
  assert.equal(again.session, first.session);
  assert.deepEqual(s.made(), { sessions: 1, processes: 0 });
  // A new launch is not a replay: it needs the switch.
  await refused(s.invite("task-2", s.gate("gen-1")), /used for another launch/);
  await s.close();
});

test("asked again, a launch answers only with the Session it made; once that Session is gone its generation is spent", async () => {
  const s = station();
  s.enable();
  s.confirm("gen-1");
  const first = await s.invite("task-1", s.gate("gen-1"));
  const again = await s.invite("task-1", s.gate("gen-1"));
  assert.equal(again.session, first.session);
  assert.deepEqual(s.made(), { sessions: 1, processes: 0 });
  // The Task left this station: its Session is no longer in the thread.
  await s.tasks.handle(PEER, { method: LEAVE, task: "task-1" });
  await refused(s.invite("task-1", s.gate("gen-1")), /Session is gone/);
  assert.deepEqual(s.made(), { sessions: 1, processes: 0 });
  // A new confirmation starts it anew.
  s.confirm("gen-2");
  const fresh = await s.invite("task-1", s.gate("gen-2"));
  assert.notEqual(fresh.session, first.session);
  await s.close();
});

test("a Session here not of the confirmed launch is refused before anything of the reuse is written, and the generation stays unused", async () => {
  const s = station();
  // The Task already has a Session here, started without a local launch (no confirmed directory).
  await s.tasks.handle(PEER, { method: INVITE, task: "task-1", start: { requester: "ada@example.com", title: "plain", runtime: "claude" } });
  s.enable();
  s.confirm("gen-1");
  await refused(
    s.tasks.handle(PEER, {
      method: INVITE,
      task: "task-1",
      claim_token: "claim-1",
      answered: 3,
      start: { requester: "ada@example.com", proactive: true, proactive_local_cli: s.gate("gen-1"), roster: [{ id: "worker" }] },
    }),
    /not the confirmed launch/,
  );
  const db = s.rig.store.db;
  assert.equal((db.prepare("SELECT roster FROM tasks_elsewhere").get() as { roster: string | null }).roster, null);
  assert.equal((db.prepare("SELECT count(*) AS n FROM task_session_claims").get() as { n: number }).n, 0);
  assert.equal((db.prepare("SELECT answered FROM task_session_slots WHERE slot = 'lead'").get() as { answered: number }).answered, 0);
  assert.equal((db.prepare("SELECT count(*) AS n FROM proactive_local_cli_consumed").get() as { n: number }).n, 0);
  assert.deepEqual(s.made(), { sessions: 1, processes: 0 });
  // The confirmation is still the person's to use.
  await s.invite("task-2", s.gate("gen-1"));
  assert.deepEqual(s.made(), { sessions: 2, processes: 0 });
  await s.close();
});

test("a remembered choice holds while its switch is on and its directory is there, for its own account only", async () => {
  const s = station();
  const lc = s.tasks.localCli;
  s.enable();
  const chosen = lc.setChoice(granted(lc, { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE, runtime: "claude", target_dir: s.project }));
  assert.deepEqual(chosen, { runtime: "claude", target_dir: realpathSync(s.project) });
  assert.deepEqual(lc.choice(USER, WORKSPACE, DEVICE), chosen);
  // Another account of this Mac reads none.
  assert.equal(lc.choice("user_bob", WORKSPACE, DEVICE), null);
  // Its switch off: it does not hold (and comes back with the switch).
  s.enable({}, false);
  assert.equal(lc.choice(USER, WORKSPACE, DEVICE), null);
  s.enable();
  assert.deepEqual(lc.choice(USER, WORKSPACE, DEVICE), chosen);
  // Another directory replaces it.
  assert.deepEqual(lc.setChoice(granted(lc, { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE, runtime: "claude", target_dir: s.other })), {
    runtime: "claude",
    target_dir: realpathSync(s.other),
  });
  // Its directory gone: it does not hold.
  rmSync(s.other, { recursive: true });
  assert.equal(lc.choice(USER, WORKSPACE, DEVICE), null);
  // Cleared: every launch asks again.
  lc.setChoice(granted(lc, { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE, runtime: "claude", target_dir: s.project }));
  lc.clearChoice(USER, WORKSPACE, DEVICE);
  assert.equal(lc.choice(USER, WORKSPACE, DEVICE), null);
  await s.close();
});

test("a remembered choice alone starts nothing: each launch still needs its own recorded one-time generation", async () => {
  const s = station();
  s.enable();
  s.tasks.localCli.setChoice(granted(s.tasks.localCli, { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE, runtime: "claude", target_dir: s.project }));
  await refused(s.invite("task-1", s.gate("gen-unrecorded")), /not confirmed on this computer/);
  assert.deepEqual(s.made(), { sessions: 0, processes: 0 });
  // The desktop app records the launch from the remembered choice (no dialog): admitted, once.
  s.confirm("gen-1");
  await s.invite("task-1", s.gate("gen-1"));
  await refused(s.invite("task-2", s.gate("gen-1")), /used for another launch/);
  assert.deepEqual(s.made(), { sessions: 1, processes: 0 });
  await s.close();
});

test("DeepSeek Harness is allowed, confirmed and admitted as the others are: its Session runs dsh in the confirmed directory", async () => {
  const s = station({ dsh: true });
  const dsh = { runtime: "dsh" };
  // Its switch off: refused, and nothing is made or started.
  await refused(s.invite("task-0", s.gate("gen-0", dsh)), /not allowed/);
  assert.throws(
    () => s.confirm("gen-0", dsh),
    (e: unknown) => e instanceof LocalCliRefusal && e.code === "local_cli_preference_disabled",
  );
  assert.deepEqual(s.made(), { sessions: 0, processes: 0 });
  s.enable(dsh);
  s.confirm("gen-1", dsh);
  // Confirmed for DeepSeek Harness: not for another runtime.
  s.enable();
  await refused(s.invite("task-1", s.gate("gen-1")), /differs from the confirmed one/);
  const { session } = await s.invite("task-1", s.gate("gen-1", dsh));
  const row = s.rig.store.getSession(session)!;
  assert.equal(row.runtime, "dsh");
  assert.equal(row.cwd, realpathSync(s.project));
  // Its first message starts the DeepSeek Harness agent there, and no other.
  await s.tasks.handle(PEER, {
    method: PUT,
    task: "task-1",
    messages: [{ seq: 1, author: { kind: "person", id: "ada@example.com" }, text: "write the PRD", declared: null, at: 0 }],
    through: 1,
  });
  await settle();
  assert.equal(s.rig.dsh.sessions.length, 1);
  assert.equal(s.rig.dsh.last().options.cwd, realpathSync(s.project));
  assert.deepEqual(s.made(), { sessions: 1, processes: 1 });
  s.rig.dsh.last().complete();
  await settle();
  await s.close();
});

test("each switch says whether its runtime could run here and on whose account, and a remembered choice of one that cannot holds no more", async () => {
  const s = station();
  const runs = new Map<string, "workspace" | "local_cli">([
    ["claude", "workspace"],
    ["codex", "workspace"],
    ["cursor", "local_cli"],
  ]);
  const lc = new LocalCliConsent(s.rig.store.db, () => s.rig.hub.now(), undefined, (workspace, runtime) => {
    const source = workspace === WORKSPACE ? runs.get(runtime) : undefined;
    return source ? { available: true, account_source: source } : { available: false, account_source: null };
  });
  const ids = { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE };
  assert.deepEqual(
    lc.preferences(USER, WORKSPACE, DEVICE).map((p) => [p.runtime, p.available, p.account_source]),
    [
      ["claude", true, "workspace"],
      ["codex", true, "workspace"],
      ["cursor", true, "local_cli"],
      ["dsh", false, null],
      ["agy", false, null],
    ],
  );
  const set = lc.setPreference(granted(lc, { ...ids, runtime: "dsh", enabled: true }));
  assert.deepEqual([set.enabled, set.available], [true, false]);
  lc.setChoice(granted(lc, { ...ids, runtime: "dsh", target_dir: s.project }));
  assert.equal(lc.choice(USER, WORKSPACE, DEVICE), null);
  // The Workspace lends a DeepSeek Harness profile: available on its account, and the choice holds again.
  runs.set("dsh", "workspace");
  assert.deepEqual(
    lc.preferences(USER, WORKSPACE, DEVICE).filter((p) => p.runtime === "dsh").map((p) => [p.available, p.account_source]),
    [[true, "workspace"]],
  );
  assert.deepEqual(lc.choice(USER, WORKSPACE, DEVICE), { runtime: "dsh", target_dir: realpathSync(s.project) });
  await s.close();
});

test("a runtime runs here, installed, on a profile its Workspace lent, or on this computer's own sign-in only while it is signed in", () => {
  const signedIn = new Set<string>();
  const here = (installed: boolean) => ({ installed: () => installed, signedIn: (r: string) => signedIn.has(r) });
  const machine = { id: "machine-dsh", credential: "machine" };
  const lent = { id: "sh-1", credential: "env", share: { id: "sh-1", borrowed: true, host: "salix:i1" } };
  const off = { available: false, account_source: null };
  assert.deepEqual(localCliRunsHere([], "dsh", here(true), SHOW_RUNNABLE), off);
  // DeepSeek Harness on this computer's own sign-in: only with credentials here.
  assert.deepEqual(localCliRunsHere([machine], "dsh", here(true), SHOW_RUNNABLE), off);
  signedIn.add("dsh");
  assert.deepEqual(localCliRunsHere([machine], "dsh", here(true), SHOW_RUNNABLE), { available: true, account_source: "local_cli" });
  // A profile the Workspace lent: its account, with no sign-in here; the CLI must still be installed.
  signedIn.clear();
  assert.deepEqual(localCliRunsHere([lent], "dsh", here(true), SHOW_RUNNABLE), { available: true, account_source: "workspace" });
  assert.deepEqual(localCliRunsHere([lent], "dsh", here(false), SHOW_RUNNABLE), off);
  signedIn.add("dsh");
  assert.deepEqual(localCliRunsHere([lent, machine], "dsh", here(true), SHOW_RUNNABLE), { available: true, account_source: "mixed" });
});

test("a run with the remembered choice is recorded only while the station holds that same choice, read in the same step", async () => {
  const s = station();
  const lc = s.tasks.localCli;
  const scope = { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE };
  s.enable();
  lc.setChoice(granted(lc, { ...scope, runtime: "claude", target_dir: s.project }));
  const remembered = (generation: string, over: Json = {}) =>
    lc.recordConfirmation({ action_generation: generation, expires_at_ms: s.rig.hub.now() + 60_000, binding: s.binding(over), remembered: true }, false);
  const refusedAs = (call: () => unknown, code: string) => assert.throws(call, (e: LocalCliRefusal) => e.code === code);
  assert.deepEqual(remembered("gen-1"), { ok: true });
  // Another runtime or directory than the one held asks.
  refusedAs(() => remembered("gen-2", { target_dir: s.other }), "confirmation_required");
  // Forgotten, or its switch off: it asks, and nothing is recorded.
  lc.clearChoice(USER, WORKSPACE, DEVICE);
  refusedAs(() => remembered("gen-3"), "confirmation_required");
  lc.setChoice(granted(lc, { ...scope, runtime: "claude", target_dir: s.project }));
  s.enable({}, false);
  refusedAs(() => remembered("gen-4"), "confirmation_required");
  // On again: the choice the station kept holds again, and its whole state says so.
  s.enable();
  assert.deepEqual(lc.state(scope).choice, { runtime: "claude", target_dir: realpathSync(s.project) });
  assert.deepEqual(remembered("gen-5"), { ok: true });
  // Only the generations recorded start anything.
  s.confirm("gen-6");
  await refused(s.invite("task-3", s.gate("gen-3")), /not confirmed/);
  const ran = await s.invite("task-5", s.gate("gen-5"));
  assert.ok(ran.session);
  await s.close();
});


test("a run without a dialog whose remembered choice no longer holds as named, for any reason, asks again and records nothing", async () => {
  const s = station();
  const lc = s.tasks.localCli;
  const scope = { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE };
  const recorded = () =>
    (s.rig.store.db.prepare("SELECT COUNT(*) AS n FROM proactive_local_cli_confirmations").get() as { n: number }).n;
  let n = 0;
  const remembered = (over: Json = {}) =>
    assert.throws(
      () =>
        lc.recordConfirmation({
          action_generation: `gen-r-${++n}`,
          expires_at_ms: s.rig.hub.now() + 60_000,
          binding: s.binding(over),
          remembered: true,
        }, false),
      (e: LocalCliRefusal) => e.code === "confirmation_required",
    );
  s.enable();
  // None remembered.
  remembered();
  // Another one than the one held.
  lc.setChoice(granted(lc, { ...scope, runtime: "claude", target_dir: s.project }));
  remembered({ target_dir: s.other });
  // Its switch off.
  s.enable({}, false);
  remembered();
  // Its directory gone.
  s.enable();
  rmSync(s.project, { recursive: true });
  remembered();
  assert.equal(recorded(), 0);
  await s.close();
});

test("the two revokes after a run's confirmation was recorded: Forget leaves that run to start, a switch turned off stops it", async () => {
  const s = station();
  const lc = s.tasks.localCli;
  const scope = { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE };
  s.enable();
  lc.setChoice(granted(lc, { ...scope, runtime: "claude", target_dir: s.project }));
  const remembered = (generation: string) =>
    lc.recordConfirmation({ action_generation: generation, expires_at_ms: s.rig.hub.now() + 60_000, binding: s.binding(), remembered: true }, false);
  // Forget after the record: later runs ask; the recorded one starts.
  remembered("gen-forget");
  lc.clearChoice(USER, WORKSPACE, DEVICE);
  const started = await s.invite("task-1", s.gate("gen-forget"));
  assert.ok(started.session);
  // The switch turned off after the record: the recorded one is ended, and the gate asks the switch again.
  lc.setChoice(granted(lc, { ...scope, runtime: "claude", target_dir: s.project }));
  remembered("gen-off");
  s.enable({}, false);
  await refused(s.invite("task-2", s.gate("gen-off")), /not allowed/);
  await s.close();
});

test("a run without a dialog resolves its directory once: that one failing asks again; recorded, a directory moved elsewhere is refused at launch", async () => {
  const s = station();
  const link = join(s.rig.dir, "link-to-project");
  symlinkSync(s.project, link);
  let resolves = 0;
  let resolving = true;
  const lc = new LocalCliConsent(s.rig.store.db, () => s.rig.hub.now(), (path) => {
    resolves++;
    return resolving ? realDirectory(path) : null;
  });
  const scope = { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE };
  const recorded = () =>
    (s.rig.store.db.prepare("SELECT COUNT(*) AS n FROM proactive_local_cli_confirmations").get() as { n: number }).n;
  s.enable();
  lc.setChoice(granted(lc, { ...scope, runtime: "claude", target_dir: s.project }));
  const remembered = (generation: string) =>
    lc.recordConfirmation({
      action_generation: generation,
      expires_at_ms: s.rig.hub.now() + 60_000,
      binding: s.binding({ target_dir: link }),
      remembered: true,
    }, false);
  // One resolve for the whole record: the choice is compared with it, and it is what is recorded.
  resolves = 0;
  assert.deepEqual(remembered("gen-1"), { ok: true });
  assert.equal(resolves, 1);
  // That one resolve failing: the dialog asks (not target_dir_missing), and nothing is recorded.
  resolving = false;
  resolves = 0;
  assert.throws(() => remembered("gen-2"), (e: LocalCliRefusal) => e.code === "confirmation_required");
  assert.equal(resolves, 1);
  assert.equal(recorded(), 1);
  // Recorded, then its link points elsewhere: the launch resolves it again and is refused.
  rmSync(link);
  symlinkSync(s.other, link);
  await refused(s.invite("task-1", s.gate("gen-1", { target_dir: link })), /differs from the confirmed one/);
  assert.deepEqual(s.made(), { sessions: 0, processes: 0 });
  await s.close();
});

test("a grant names the revision it was made against: one a revoke followed is refused and keeps nothing, whatever came between, across a restart", async () => {
  const s = station();
  const lc = s.tasks.localCli;
  const scope = { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE };
  const stale = (call: () => unknown) => assert.throws(call, (e: LocalCliRefusal) => e.code === "stale_write");
  s.enable();
  // A Save made against this revision, which reaches the station only later.
  const save = { ...scope, runtime: "claude", target_dir: s.project, revision: lc.revision(scope) };
  // Forget first: it moves the revision though nothing was remembered.
  const before = lc.revision(scope);
  lc.clearChoice(USER, WORKSPACE, DEVICE);
  assert.equal(lc.revision(scope), before + 1);
  // Any number of writes of other scopes between: no capacity to run out of.
  for (let i = 0; i < 100; i++) lc.clearChoice(`user_${i}`, WORKSPACE, DEVICE);
  stale(() => lc.setChoice(save));
  assert.equal(lc.choice(USER, WORKSPACE, DEVICE), null);
  // A switch's late "on" after its "off" (off already: the "off" still moves the revision).
  s.enable({}, false);
  const on = { ...scope, runtime: "claude", enabled: true, revision: lc.revision(scope) };
  s.enable({}, false);
  stale(() => lc.setPreference(on));
  assert.equal(lc.preferences(USER, WORKSPACE, DEVICE).find((p) => p.runtime === "claude")?.enabled, false);
  // A station started again keeps the revision: the late grant is still refused.
  const restarted = new LocalCliConsent(s.rig.store.db, () => s.rig.hub.now());
  stale(() => restarted.setChoice(save));
  // A grant without a revision is a bad request; a revoke needs none.
  assert.throws(() => lc.setChoice({ ...scope, runtime: "claude", target_dir: s.project }), (e: LocalCliRefusal) => e.code === "bad_request");
  // The person grants again, against what they now see.
  s.enable();
  assert.deepEqual(lc.setChoice({ ...save, revision: lc.revision(scope) }), { runtime: "claude", target_dir: realpathSync(s.project) });
  assert.equal(lc.state(scope).revision, lc.revision(scope));
  await s.close();
});

test("Antigravity runs without a dialog only while its sign-in, read for that request, says so; an older read counts as none", async () => {
  const s = station();
  const scope = { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE };
  // This computer's own sign-in: what the station reads asynchronously from the OS keyring.
  let keyring = false;
  // Every read ends at once on the test's monotonic clock, which stays put; no request's wait ever ends.
  const agy = new AsyncSignIn(async () => keyring, () => s.rig.hub.now(), () => () => {}, () => 0);
  const lc = new LocalCliConsent(
    s.rig.hub.store.db,
    () => s.rig.hub.now(),
    realDirectory,
    (_workspace, runtime, use) =>
      localCliRunsHere([{ id: "machine", credential: "machine" }], runtime, { installed: () => true, signedIn: (r, u) => r !== "agy" || agy.signedIn(u) }, use),
    () => agy.refresh(),
  );
  lc.setPreference(granted(lc, { ...scope, runtime: "agy", enabled: true }));
  lc.setChoice(granted(lc, { ...scope, runtime: "agy", target_dir: s.project }));
  let n = 0;
  const remembered = (readInTime: boolean) =>
    lc.recordConfirmation(
      { action_generation: `gen-agy-${++n}`, expires_at_ms: s.rig.hub.now() + 60_000, binding: s.binding({ runtime: "agy" }), remembered: true },
      readInTime,
    );
  const asks = (readInTime: boolean) => assert.throws(() => remembered(readInTime), (e: LocalCliRefusal) => e.code === "confirmation_required");
  // Never read: not signed in, so the dialog asks.
  asks(false);
  // Read, not signed in: it asks.
  asks(await lc.refreshRunnable());
  assert.equal(lc.state(scope).choice, null);
  // Signed in, read for this request: it runs without a dialog.
  keyring = true;
  assert.deepEqual(remembered(await lc.refreshRunnable()), { ok: true });
  // The same read, too old by now: shown as not signed in, and it asks again until read anew.
  await s.clock.adjust(ASYNC_SIGN_IN_FRESH_MS + 1);
  assert.equal(lc.state(scope).choice, null);
  asks(false);
  assert.deepEqual(remembered(await lc.refreshRunnable()), { ok: true });
  await s.close();
});

test("Antigravity is allowed and confirmed as the others are: with its switch off, never set or turned off after confirming, nothing starts", async () => {
  const s = station();
  const agy = { runtime: "agy" };
  await refused(s.invite("task-0", s.gate("gen-0", agy)), /not allowed/);
  assert.throws(
    () => s.confirm("gen-0", agy),
    (e: unknown) => e instanceof LocalCliRefusal && e.code === "local_cli_preference_disabled",
  );
  s.enable(agy);
  s.confirm("gen-1", agy);
  // Confirmed for Antigravity: not for another runtime.
  s.enable();
  await refused(s.invite("task-1", s.gate("gen-1")), /differs from the confirmed one/);
  s.enable(agy, false);
  await refused(s.invite("task-1", s.gate("gen-1", agy)), /not allowed|not confirmed/);
  assert.deepEqual(s.made(), { sessions: 0, processes: 0 });
  await s.close();
});

/// The local admin routes over a socket of their own, as the desktop app reaches them.
async function localAdmin(dir: string, lc: LocalCliConsent) {
  const socketPath = join(dir, "local-admin-test.sock");
  const server = createServer(localAdminHandler({} as never, () => "token", lc));
  await new Promise<void>((resolve) => server.listen(socketPath, resolve));
  const call = (method: string, path: string, body?: Json, { openRuntimes = true }: { openRuntimes?: boolean } = {}) =>
    new Promise<{ status: number; body: Json }>((resolve, reject) => {
      const headers: Record<string, string> = { authorization: "Bearer token" };
      if (openRuntimes) headers["x-comma-open-runtimes"] = "1";
      const req = request({ socketPath, method, path, headers }, (res) => {
        const chunks: Buffer[] = [];
        res.on("data", (c: Buffer) => chunks.push(c));
        res.on("end", () => resolve({ status: res.statusCode ?? 0, body: JSON.parse(Buffer.concat(chunks).toString("utf8")) }));
      });
      req.on("error", reject);
      req.end(body === undefined ? undefined : JSON.stringify(body));
    });
  // A request left unanswered on purpose holds its connection open: closing ends it rather than waiting for it.
  return {
    call,
    close: () =>
      new Promise<void>((resolve) => {
        server.close(() => resolve());
        server.closeAllConnections();
      }),
  };
}

test("a revoke never waits for the OS keyring: with Antigravity's sign-in read stuck, a Forget and a switch turned off still answer at once", async () => {
  const s = station();
  const scope = { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE };
  // The keyring read never ends (a stuck `security`), and the request's own wait for it never ends either. Either one
  // being called says a request waits for the keyring: that is the event each answer races against.
  let reads = 0;
  const waiting = Promise.withResolvers<"waits">();
  const agy = new AsyncSignIn(
    () => (reads++, waiting.resolve("waits"), new Promise<boolean>(() => {})),
    () => s.rig.hub.now(),
    () => (waiting.resolve("waits"), () => {}),
    () => 0,
  );
  const lc = new LocalCliConsent(s.rig.hub.store.db, () => s.rig.hub.now(), realDirectory, undefined, () => agy.refresh());
  lc.setPreference(granted(lc, { ...scope, runtime: "claude", enabled: true }));
  lc.setChoice(granted(lc, { ...scope, runtime: "claude", target_dir: s.project }));
  const admin = await localAdmin(s.rig.dir, lc);
  const query = new URLSearchParams(scope).toString();
  // A revoke answers before anything waits for the keyring.
  const atOnce = async <T>(answer: Promise<T>, what: string): Promise<T> => {
    const first = await Promise.race([answer, waiting.promise]);
    assert.ok(first !== "waits", `${what} waited for the keyring`);
    return first;
  };
  const forgot = await atOnce(admin.call("DELETE", `/local/proactive-cli/choice?${query}`), "Forget");
  assert.equal(forgot.status, 200);
  assert.equal(forgot.body.state.choice, null);
  const off = await atOnce(admin.call("PUT", "/local/proactive-cli/preferences", { ...scope, runtime: "claude", enabled: false }), "The switch turned off");
  assert.equal(off.status, 200);
  assert.equal(lc.preferences(USER, WORKSPACE, DEVICE).find((p) => p.runtime === "claude")?.enabled, false);
  assert.equal(reads, 0);
  // What widens what may run asks the keyring before it answers. Closing the server ends that request.
  const on = admin.call("PUT", "/local/proactive-cli/preferences", granted(lc, { ...scope, runtime: "claude", enabled: true }));
  on.catch(() => {});
  assert.equal(await Promise.race([on, waiting.promise]), "waits");
  await admin.close();
  await s.close();
});

test("a request waits at most a second for Antigravity's sign-in: a stuck keyring read then counts as not signed in, and is read once at a time", async () => {
  const s = station();
  const scope = { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE };
  // The keyring read never ends. The request's bounded wait is the test's: it ends when the test says the second has
  // passed, so no request answers before that, and every one answers then.
  let reads = 0;
  const waits: number[] = [];
  const elapsed = Promise.withResolvers<void>();
  const agy = new AsyncSignIn(
    () => (reads++, new Promise<boolean>(() => {})),
    () => s.rig.hub.now(),
    (ms, done) => (waits.push(ms), void elapsed.promise.then(done), () => {}),
    () => 0,
  );
  // Each request asks for the sign-in before it answers; once both have asked, both are waiting.
  let asked = 0;
  const both = Promise.withResolvers<void>();
  const lc = new LocalCliConsent(
    s.rig.hub.store.db,
    () => s.rig.hub.now(),
    realDirectory,
    (_workspace, runtime, use) =>
      localCliRunsHere([{ id: "machine", credential: "machine" }], runtime, { installed: () => true, signedIn: (r, u) => r !== "agy" || agy.signedIn(u) }, use),
    () => {
      const refreshed = agy.refresh();
      if (++asked === 2) both.resolve();
      return refreshed;
    },
  );
  const admin = await localAdmin(s.rig.dir, lc);
  const query = new URLSearchParams(scope).toString();
  let answered = 0;
  const get = () => admin.call("GET", `/local/proactive-cli/preferences?${query}`).finally(() => answered++);
  const answers = Promise.all([get(), get()]);
  // Both requests are at the keyring: each waits the bounded time, and the second for the read the first began.
  await both.promise;
  assert.equal(reads, 1);
  assert.deepEqual(waits, [ASYNC_SIGN_IN_WAIT_MS, ASYNC_SIGN_IN_WAIT_MS]);
  assert.equal(answered, 0);
  elapsed.resolve();
  for (const answer of await answers) {
    assert.equal(answer.status, 200);
    assert.deepEqual(
      answer.body.preferences.filter((p: Json) => p.runtime === "agy").map((p: Json) => [p.available, p.account_source]),
      [[false, null]],
    );
  }
  assert.equal(reads, 1);
  await admin.close();
  await s.close();
});

/// The time `AsyncSignIn` sets its deadlines on and waits by, moved by the test. `to` moves the clock alone, as a read
/// that holds up the event loop does: the waits that are due end only at `fire`.
function testTime() {
  let t = 0;
  const due: { at: number; done: () => void }[] = [];
  return {
    now: () => t,
    wait: (ms: number, done: () => void) => {
      const w = { at: t + ms, done };
      due.push(w);
      return () => void (due.includes(w) && due.splice(due.indexOf(w), 1));
    },
    waiting: () => due.length,
    to: (ms: number) => void (t = ms),
    fire: () => {
      for (const w of due.filter((w) => w.at <= t)) {
        due.splice(due.indexOf(w), 1);
        w.done();
      }
    },
  };
}

/// Antigravity on this computer's own sign-in, read as `AsyncSignIn` reads it (`read`, waiting as `wait` says, its
/// deadlines on `monotonicNow`), behind the local admin routes as the desktop app reaches them; its switch on and its
/// choice remembered.
async function agyStation(read: () => Promise<boolean>, wait: (ms: number, done: () => void) => () => void, monotonicNow: () => number = () => 0) {
  const s = station();
  const scope = { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE };
  const agy = new AsyncSignIn(read, () => s.rig.hub.now(), wait, monotonicNow);
  // How many requests have asked for the sign-in, and a wait for the nth.
  let refreshes = 0;
  let heard: { n: number; resolve: () => void }[] = [];
  const lc = new LocalCliConsent(
    s.rig.hub.store.db,
    () => s.rig.hub.now(),
    realDirectory,
    (_workspace, runtime, use) =>
      localCliRunsHere([{ id: "machine", credential: "machine" }], runtime, { installed: () => true, signedIn: (r, u) => r !== "agy" || agy.signedIn(u) }, use),
    () => {
      const refreshed = agy.refresh();
      refreshes++;
      for (const h of heard.filter((h) => h.n <= refreshes)) h.resolve();
      heard = heard.filter((h) => h.n > refreshes);
      return refreshed;
    },
  );
  lc.setPreference(granted(lc, { ...scope, runtime: "agy", enabled: true }));
  lc.setChoice(granted(lc, { ...scope, runtime: "agy", target_dir: s.project }));
  const admin = await localAdmin(s.rig.dir, lc);
  const query = new URLSearchParams(scope).toString();
  return {
    s,
    admin,
    agy,
    asked: (n: number) => (refreshes >= n ? Promise.resolve() : new Promise<void>((resolve) => heard.push({ n, resolve }))),
    recorded: () => (s.rig.store.db.prepare("SELECT COUNT(*) AS n FROM proactive_local_cli_confirmations").get() as { n: number }).n,
    shown: async () =>
      (await admin.call("GET", `/local/proactive-cli/preferences?${query}`)).body.state.preferences.find((p: Json) => p.runtime === "agy")?.available,
    confirm: (generation: string, remembered: boolean) =>
      admin.call("POST", "/local/proactive-cli/confirmations", {
        action_generation: generation,
        expires_at_ms: s.rig.hub.now() + 60_000,
        binding: s.binding({ runtime: "agy" }),
        ...(remembered ? { remembered: true } : {}),
      }),
    close: async () => {
      await admin.close();
      await s.close();
    },
  };
}

test("a run without a dialog counts only the Antigravity sign-in read for its own request: one not read in time is none, though an earlier read still shows", async () => {
  // The first keyring read says signed in; every later one never ends (a stuck `security`). Each request's wait for
  // it never ends until the test says so, then ends at once.
  let reads = 0;
  let waitEnds = false;
  const t = await agyStation(
    () => (reads++ === 0 ? Promise.resolve(true) : new Promise<boolean>(() => {})),
    (_ms, done) => (waitEnds && done(), () => {}),
  );
  assert.equal(await t.shown(), true);
  waitEnds = true;
  // This request's own read did not end in time: the dialog asks, and nothing is recorded.
  const asked = await t.confirm("gen-1", true);
  assert.deepEqual([asked.status, asked.body.error], [409, "confirmation_required"]);
  assert.equal(t.recorded(), 0);
  // The person's own Run in the same state is recorded.
  const run = await t.confirm("gen-2", false);
  assert.equal(run.status, 200);
  assert.equal(t.recorded(), 1);
  // Shown, the earlier read counts while it is fresh.
  assert.equal(await t.shown(), true);
  assert.equal(reads, 2);
  await t.close();
});

test("an empty Antigravity sign-in file is no sign-in: with no keyring item, a run without a dialog asks and nothing is recorded", { skip: process.platform !== "darwin" && process.platform !== "linux" }, async () => {
  const home = mkdtempSync(join(tmpdir(), "agy-home-"));
  const file = join(home, ".gemini", "antigravity-cli", "antigravity-oauth-token");
  mkdirSync(join(home, ".gemini", "antigravity-cli"), { recursive: true });
  writeFileSync(file, "");
  // The OS keyring as the station asks it here keeps no item of `agy`'s.
  const noItem = async (command: string) => (command === "python3" ? { ok: true, stdout: "0\n" } : { ok: false, stdout: "" });
  const t = await agyStation(async () => (await agySignedIn({ HOME: home, USERPROFILE: home }, noItem)) !== null, () => () => {});
  const asked = await t.confirm("gen-1", true);
  assert.deepEqual([asked.status, asked.body.error], [409, "confirmation_required"]);
  assert.equal(t.recorded(), 0);
  await t.close();
  rmSync(home, { recursive: true, force: true });
});

/// Where a sign-in file is asked for (its text is the test's), the time it is checked at, and a credential in it.
const AGY_ENV = { HOME: join(tmpdir(), "agy-home-never-made"), USERPROFILE: join(tmpdir(), "agy-home-never-made") };
const AGY_NOW = Date.UTC(2026, 11, 11, 10, 0, 0);
const agyFile = (token: Json) => JSON.stringify({ auth_method: "consumer", id_token_email: "lin@example.com", token: { token_type: "Bearer", ...token } });
/// The OS keyring as the station asks it here, keeping no item of `agy`'s; what it was asked.
function noKeyringItem() {
  const asked: string[] = [];
  const run = async (command: string) => (asked.push(command), command === "python3" ? { ok: true, stdout: "0\n" } : { ok: false, stdout: "" });
  return { asked, run };
}

test("a run without a dialog counts Antigravity's sign-in file only when this request's read of it ended strictly before its second: by 999 ms it runs; at 1,000 or 1,100 ms the dialog asks, nothing is recorded, and the read still shows", async () => {
  for (const [endsAt, runs] of [[0, true], [999, true], [1_000, false], [1_100, false]] as const) {
    const time = testTime();
    const file = Promise.withResolvers<string>();
    let reads = 0;
    const keyring = noKeyringItem();
    const readText = () => (reads++, file.promise);
    const t = await agyStation(async () => (await agySignedIn(AGY_ENV, keyring.run, readText, () => AGY_NOW)) !== null, time.wait, time.now);
    const answer = t.confirm(`gen-${endsAt}`, true);
    await t.asked(1);
    // The file is read by `endsAt`, and the request's wait has not ended by then (the event loop was held).
    time.to(endsAt);
    file.resolve(agyFile({ access_token: "a", refresh_token: "r" }));
    const got = await answer;
    if (runs) assert.equal(got.status, 200, `read by ${endsAt} ms`);
    else assert.deepEqual([got.status, got.body.error], [409, "confirmation_required"], `read by ${endsAt} ms`);
    assert.equal(t.recorded(), runs ? 1 : 0);
    assert.equal(reads, 1);
    assert.deepEqual(keyring.asked, []);
    // Its wait was called off when the read ended; the read, late or not, is what is shown now.
    assert.equal(time.waiting(), 0);
    assert.equal(t.agy.signedIn(SHOW_RUNNABLE), true);
    await t.close();
  }
});

test("two requests share one read of Antigravity's sign-in, each to its own deadline: the one asked at 0 ms asks for the dialog at 1 s, the one asked at 800 ms runs when the read ends at 1,100 ms", async () => {
  const time = testTime();
  const file = Promise.withResolvers<string>();
  let reads = 0;
  const readText = () => (reads++, file.promise);
  const t = await agyStation(async () => (await agySignedIn(AGY_ENV, noKeyringItem().run, readText, () => AGY_NOW)) !== null, time.wait, time.now);
  const a = t.confirm("gen-a", true);
  await t.asked(1);
  time.to(800);
  const b = t.confirm("gen-b", true);
  await t.asked(2);
  assert.equal(reads, 1);
  assert.equal(time.waiting(), 2);
  // A's second has passed with the read still under way: A asks, and nothing is recorded.
  time.to(1_000);
  time.fire();
  const first = await a;
  assert.deepEqual([first.status, first.body.error], [409, "confirmation_required"]);
  assert.equal(t.recorded(), 0);
  assert.equal(t.agy.signedIn(SHOW_RUNNABLE), false);
  // The same read ends within B's second: B runs, on that one read.
  time.to(1_100);
  file.resolve(agyFile({ access_token: "a", refresh_token: "r" }));
  const second = await b;
  assert.equal(second.status, 200);
  assert.equal(t.recorded(), 1);
  assert.equal(reads, 1);
  assert.equal(time.waiting(), 0);
  assert.equal(t.agy.signedIn(SHOW_RUNNABLE), true);
  await t.close();
});

test("a sign-in file counts for a run without a dialog only while its access token may still work: a blank one, or an expired, epoch or impossible expiry with nothing to renew it, asks (the keyring asked too) and records nothing", { skip: process.platform !== "darwin" && process.platform !== "linux" }, async () => {
  const cases: [string, Json, boolean][] = [
    ["blank access token", { access_token: "   " }, false],
    ["expired at the epoch, no refresh token", { access_token: "a", expiry: "1970-01-01T00:00:00Z" }, false],
    ["expired, no refresh token", { access_token: "a", expiry: "2026-12-11T09:59:59.999+00:00" }, false],
    ["a February 30th, no refresh token", { access_token: "a", expiry: "2027-02-30T00:00:00Z" }, false],
    ["Go's zero time (no expiry said), no refresh token", { access_token: "a", expiry: "0001-01-01T00:00:00Z" }, true],
    ["expired, with a refresh token", { access_token: "a", refresh_token: "r", expiry: "2026-01-01T00:00:00Z" }, true],
  ];
  for (const [what, token, runs] of cases) {
    const keyring = noKeyringItem();
    const t = await agyStation(async () => (await agySignedIn(AGY_ENV, keyring.run, async () => agyFile(token), () => AGY_NOW)) !== null, () => () => {});
    const got = await t.confirm("gen-1", true);
    if (runs) assert.equal(got.status, 200, what);
    else assert.deepEqual([got.status, got.body.error], [409, "confirmation_required"], what);
    assert.equal(t.recorded(), runs ? 1 : 0, what);
    assert.equal(keyring.asked.length > 0, !runs, what);
    await t.close();
  }
});

test("projects only the 4 legacy runtimes without x-comma-open-runtimes and returns all runtimes including Antigravity with it", async () => {
  const s = station();
  const scope = { user_id: USER, workspace_id: WORKSPACE, device_id: DEVICE };
  const lc = new LocalCliConsent(s.rig.hub.store.db, () => s.rig.hub.now(), realDirectory, () => ({ available: true, account_source: "workspace" }));
  lc.setPreference(granted(lc, { ...scope, runtime: "agy", enabled: true }));
  lc.setChoice(granted(lc, { ...scope, runtime: "agy", target_dir: s.project }));
  const admin = await localAdmin(s.rig.dir, lc);
  const who = new URLSearchParams(scope).toString();
  // Without header (legacy desktop): only the 4 legacy runtimes and agy choice projected to null.
  const legacyAnswers = [
    await admin.call("GET", `/local/proactive-cli/preferences?${who}`, undefined, { openRuntimes: false }),
    await admin.call("GET", `/local/proactive-cli/choice?${who}`, undefined, { openRuntimes: false }),
    await admin.call("PUT", "/local/proactive-cli/preferences", { ...scope, runtime: "codex", enabled: false }, { openRuntimes: false }),
    await admin.call("POST", "/local/proactive-cli/confirmations", { action_generation: "gen-legacy", expires_at_ms: s.rig.hub.now() + 60_000, binding: s.binding() }, { openRuntimes: false }),
  ];
  assert.deepEqual(legacyAnswers.map((a) => a.status), [200, 200, 200, 409]);
  assert.deepEqual(legacyAnswers[0]!.body.preferences.map((p: Json) => p.runtime), ["claude", "codex", "cursor", "dsh"]);
  assert.equal(legacyAnswers[1]!.body.choice, null);
  for (const answer of legacyAnswers) {
    assert.deepEqual(answer.body.state.preferences.map((p: Json) => p.runtime), ["claude", "codex", "cursor", "dsh"]);
    assert.equal(answer.body.state.choice, null);
  }

  // With x-comma-open-runtimes: 1 (new desktop): all runtimes including Antigravity and its choice.
  const openAnswers = [
    await admin.call("GET", `/local/proactive-cli/preferences?${who}`),
    await admin.call("GET", `/local/proactive-cli/choice?${who}`),
    await admin.call("PUT", "/local/proactive-cli/preferences", { ...scope, runtime: "codex", enabled: false }),
    await admin.call("POST", "/local/proactive-cli/confirmations", { action_generation: "gen-open", expires_at_ms: s.rig.hub.now() + 60_000, binding: s.binding() }),
  ];
  assert.deepEqual(openAnswers.map((a) => a.status), [200, 200, 200, 409]);
  for (const answer of openAnswers) {
    assert.deepEqual(answer.body.state.preferences.map((p: Json) => p.runtime), [...LOCAL_CLI_RUNTIMES]);
    assert.deepEqual(answer.body.state.choice, { runtime: "agy", target_dir: realpathSync(s.project) });
  }
  await admin.close();
  await s.close();
});
