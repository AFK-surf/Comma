import type { VoiceCallDelegation, VoiceCallValue } from "@comma/core/contract";
import { describe, expect, it, vi } from "vitest";
import type { QuickCuaCommand } from "../../quick-chat-host/messages";
import { QuickCua } from "../quick-cua";
import type { QuickCuaLocal } from "../quick-cua-local";
import { ManualMainClock } from "../test-clock";

vi.mock("electron-log/main", () => ({
  default: { warn: vi.fn(), info: vi.fn() },
}));

// Quick Control Computer's requests go to the Router as `call.command` on the desktop's call, and the delegations of
// those requests come back to the helper as steps. The core and the helper are stood in for: what Quick CUA calls,
// and what it tells.

const idle: VoiceCallValue = {
  available: true,
  phase: "idle",
  generation: null,
  callId: null,
  textOnly: false,
  workspace: null,
  muted: false,
  connectedAt: null,
  agentName: null,
  routerCall: null,
  callState: null,
  callMode: "voice",
  callDeviceId: null,
  transcripts: [],
  delegations: [],
  lastEnd: null,
};

const delegation = (
  id: string,
  status: VoiceCallDelegation["status"],
  summary: string | null = null,
  taskId: string | null = null,
  taskTitle: string | null = null
): VoiceCallDelegation => ({
  id,
  status,
  summary,
  taskId,
  taskTitle,
  // Salix names the request a `cmd_<n>` delegation was made for: here, the n-th request.
  clientRequestId: id.startsWith("cmd_")
    ? `request-${id.slice(4).padStart(10, "0")}`
    : null,
});

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>((done) => {
    resolve = done;
  });
  return { promise, resolve };
}

function setup(
  options: {
    failStart?: { code: string };
    holdStart?: Promise<void>;
    holdEnd?: Promise<void>;
    /** The call's start answers before the topic shows the call. */
    quietStart?: boolean;
    holdGroup?: Promise<void>;
    holdWithdraw?: Promise<void>;
    holdCancel?: Promise<void>;
    failCancel?: boolean;
    local?: QuickCuaLocal;
  } = {}
) {
  const clock = new ManualMainClock();
  const calls: { name: string; params: Record<string, unknown> }[] = [];
  const told: QuickCuaCommand[] = [];
  const opened: string[] = [];
  let listener: ((value: VoiceCallValue) => void) | undefined;
  let call = idle;
  let generations = 0;
  let focus = "wsp_1";
  /** Requests the core holds until the call is the Router's: their sends answer only then. */
  const held = new Map<
    string,
    { sent: () => void; withdrawn: (error: unknown) => void }
  >();
  const show = (next: Partial<VoiceCallValue>) => {
    call = { ...call, ...next };
    if (call.routerCall === true) {
      for (const { sent } of held.values()) sent();
      held.clear();
    }
    listener?.(call);
  };
  const quickCua = new QuickCua({
    clock,
    locale: "en",
    call: async (name, params) => {
      calls.push({ name, params });
      switch (name) {
        case "voiceCall.start": {
          await options.holdStart;
          if (options.failStart)
            throw Object.assign(new Error("refused"), options.failStart);
          // Team workspaces have no calls.
          if ((params.workspace as string).startsWith("team"))
            throw Object.assign(new Error("Team workspaces have no calls."), {
              code: "forbidden",
            });
          const generation = ++generations;
          if (!options.quietStart)
            show({
              phase: "calling",
              generation,
              workspace: params.workspace as string,
              textOnly: true,
            });
          return { generation };
        }
        case "voiceCall.sendCommand":
          if (call.routerCall === true) return null;
          return await new Promise((resolve, reject) =>
            held.set(params.id as string, {
              sent: () => resolve(null),
              withdrawn: reject,
            })
          );
        case "voiceCall.withdrawCommand": {
          await options.holdWithdraw;
          const waiting = held.get(params.id as string);
          held.delete(params.id as string);
          waiting?.withdrawn(
            Object.assign(new Error("Withdrawn."), { code: "cancelled" })
          );
          return waiting !== undefined;
        }
        case "voiceCall.end":
          await options.holdEnd;
          // As the core: a hang-up names its call's number, mode and workspace, or not.
          if (
            (["generation", "textOnly", "workspace"] as const).every(
              (k) => params[k] === undefined || params[k] === call[k]
            )
          )
            show({ ...idle });
          return null;
        case "tasks.cancel":
          await options.holdCancel;
          if (options.failCancel) throw new Error("refused");
          return null;
        case "chat.resolveWorkspaceChat":
          await options.holdGroup;
          return { status: "ready", groupId: "grp_1", workspaceId: params.workspaceId };
        default:
          return null;
      }
    },
    subscribeCall: (next) => {
      listener = next;
      next(call);
      return () => {
        listener = undefined;
      };
    },
    workspace: () => focus,
    deviceId: (workspace) => (workspace === "wsp_1" ? "dev_mac" : undefined),
    openTask: (workspace, group, task) => opened.push(`${workspace}/${group}/${task}`),
    tell: (command) => told.push(command),
    local: options.local,
  });
  return {
    clock,
    calls,
    told,
    opened,
    held,
    quickCua,
    show,
    focus: (workspace: string) => {
      focus = workspace;
    },
    settle: () => clock.advanceTo(clock.now()),
    names: () => calls.map((c) => c.name),
    statuses: () =>
      told.flatMap((c) =>
        c.type === "cuaStatus" ? [{ steps: c.steps, running: c.running }] : []
      ),
    results: () => told.filter((c) => c.type === "result"),
    /** The capsule's Task title in each status told. */
    titles: () =>
      told.flatMap((c) => (c.type === "cuaStatus" ? [c.taskTitle ?? null] : [])),
  };
}

/** What the call was told of cancelled Tasks. */
const taskCancelled = (t: ReturnType<typeof setup>) =>
  t.calls.filter((c) => c.name === "voiceCall.taskCancelled");

describe("Quick Control Computer", () => {
  it("dials a text-only cua call on this computer, answers once the Router took the request, and shows its steps", async () => {
    const t = setup();
    void t.quickCua.submit("request-0000000001", "Open Calendar");
    await t.clock.advanceTo(t.clock.now());
    expect(t.calls.slice(0, 2)).toEqual([
      {
        name: "voiceCall.start",
        params: { workspace: "wsp_1", initialMode: "cua", deviceId: "dev_mac" },
      },
      {
        name: "voiceCall.sendCommand",
        params: {
          text: "Open Calendar",
          id: "request-0000000001",
          generation: 1,
          deviceId: "dev_mac",
        },
      },
    ]);
    expect(t.results()).toEqual([]);
    expect(t.statuses().at(-1)).toEqual({ steps: [], running: 1 });

    t.show({
      phase: "connected",
      routerCall: true,
      delegations: [delegation("cmd_1", "started", "Open Calendar")],
    });
    expect(t.results()).toEqual([
      { type: "result", requestId: "request-0000000001", ok: true },
    ]);
    t.show({
      delegations: [delegation("cmd_1", "progress", "Opening Calendar", "task_1")],
    });
    t.show({
      delegations: [delegation("cmd_1", "done", "Calendar is open", "task_1")],
    });
    expect(t.statuses().at(-1)).toEqual({
      steps: [
        { text: "Opening Calendar", state: "past", taskId: "task_1" },
        { text: "Calendar is open", state: "done", taskId: "task_1" },
      ],
      running: 0,
    });

    // A step opens its Task; a second request goes on the same call.
    await t.quickCua.openTask("task_1");
    expect(t.opened).toEqual(["wsp_1/grp_1/task_1"]);
    await t.quickCua.submit("request-0000000002", "Add lunch at noon");
    expect(t.names().filter((n) => n === "voiceCall.start")).toHaveLength(1);
  });

  it("counts a request still waiting, so another's end does not end the run", async () => {
    const t = setup();
    t.show({ phase: "connected", generation: 7, workspace: "wsp_1", routerCall: true });
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    t.show({ delegations: [delegation("cmd_1", "started")] });
    await t.quickCua.submit("request-0000000002", "Then Mail");
    t.show({ delegations: [delegation("cmd_1", "done", "Opened", "task_1")] });
    expect(t.statuses().at(-1)).toEqual({
      steps: [{ text: "Opened", state: "done", taskId: "task_1" }],
      running: 1,
    });
  });

  it("never borrows a non-textOnly voice call in the same workspace: dials a fresh cua call instead", async () => {
    const t = setup();
    t.show({
      phase: "connected",
      generation: 7,
      workspace: "wsp_1",
      textOnly: false,
      routerCall: true,
      delegations: [delegation("dlg_voice", "progress", "Booking", "task_voice")],
    });
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    expect(t.calls[0]).toEqual({
      name: "voiceCall.start",
      params: { workspace: "wsp_1", initialMode: "cua", deviceId: "dev_mac" },
    });
    const sendCmd = t.calls.find((c) => c.name === "voiceCall.sendCommand");
    expect(sendCmd?.params.generation).toBe(1);
    expect(sendCmd?.params.generation).not.toBe(7);
    expect(t.names()).not.toContain("tasks.cancel");
  });

  it("sends nothing stopped while the call is made, withdraws what waits, and cancels a Task once it is known", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise });
    const submitted = t.quickCua.submit("request-0000000001", "Open Calendar");
    await t.quickCua.stop();
    start.resolve();
    await submitted;
    expect(t.names()).not.toContain("voiceCall.sendCommand");
    expect(t.statuses().at(-1)).toEqual({
      steps: [{ text: "Done", state: "done" }],
      running: 0,
    });
    t.quickCua.dismiss();

    // Waiting in the core for the call to be the Router's: withdrawn.
    void t.quickCua.submit("request-0000000002", "Open Mail");
    await t.clock.advanceTo(t.clock.now());
    expect(t.held.has("request-0000000002")).toBe(true);
    await t.quickCua.stop();
    expect(t.held.size).toBe(0);
    t.quickCua.dismiss();

    // Taken before its Task is known: cancelled when it is.
    t.show({ routerCall: true, phase: "connected" });
    await t.quickCua.submit("request-0000000003", "Open Notes");
    t.show({ delegations: [delegation("cmd_3", "started")] });
    await t.quickCua.stop();
    expect(t.names()).not.toContain("tasks.cancel");
    t.show({
      delegations: [delegation("cmd_3", "progress", "Opening Notes", "task_3")],
    });
    await t.clock.advanceTo(t.clock.now());
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toEqual([
      { name: "tasks.cancel", params: { group: "grp_1", conversation: "task_3" } },
    ]);
  });

  it("withdraws a request not taken in 15 s, and fails one refused in a team workspace", async () => {
    const t = setup();
    void t.quickCua.submit("request-0000000001", "Open Calendar");
    await t.clock.advanceTo(t.clock.now());
    t.show({ phase: "connected" });
    await t.clock.advanceTo(t.clock.now() + 15_000);
    expect(t.names()).toContain("voiceCall.withdrawCommand");
    expect(t.results()).toEqual([
      {
        type: "result",
        requestId: "request-0000000001",
        ok: false,
        message: "Comma didn’t take that. Try again.",
      },
    ]);

    const team = setup({ failStart: { code: "forbidden" } });
    await team.quickCua.submit("request-0000000003", "Open Calendar");
    expect(team.results()).toEqual([
      {
        type: "result",
        requestId: "request-0000000003",
        ok: false,
        message: "Quick Control Computer works in your personal workspace.",
      },
    ]);
    expect(team.names()).toEqual(["voiceCall.start"]);
  });

  it("hangs up its own call a minute after the overlay closed with nothing running", async () => {
    const t = setup();
    void t.quickCua.submit("request-0000000001", "Open Calendar");
    await t.clock.advanceTo(t.clock.now());
    t.show({
      phase: "connected",
      routerCall: true,
      delegations: [delegation("cmd_1", "progress", "Opening")],
    });
    t.quickCua.dismiss();
    // Still working at the minute: it waits another.
    await t.clock.advanceTo(t.clock.now() + 60_000);
    expect(t.names()).not.toContain("voiceCall.end");
    t.show({ delegations: [delegation("cmd_1", "done", "Opened")] });
    await t.clock.advanceTo(t.clock.now() + 60_000);
    expect(t.calls.at(-1)).toEqual({
      name: "voiceCall.end",
      params: { generation: 1, textOnly: true, workspace: "wsp_1" },
    });
  });

  it("never sends a request on another workspace's call: its own idle call is hung up first", async () => {
    const t = setup();
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    t.show({
      phase: "connected",
      routerCall: true,
      delegations: [delegation("cmd_1", "done", "Opened", "task_1")],
    });
    t.quickCua.dismiss();
    // Within the minute, the person moves to a team workspace and asks again.
    t.focus("team_b");
    await t.quickCua.submit("request-0000000002", "Open Mail");
    await t.settle();
    expect(t.calls.slice(-2)).toEqual([
      {
        name: "voiceCall.end",
        params: { generation: 1, textOnly: true, workspace: "wsp_1" },
      },
      {
        name: "voiceCall.start",
        params: { workspace: "team_b", initialMode: "cua" },
      },
    ]);
    expect(t.calls.filter((c) => c.name === "voiceCall.sendCommand")).toHaveLength(1);
    expect(t.results().at(-1)).toEqual({
      type: "result",
      requestId: "request-0000000002",
      ok: false,
      message: "Quick Control Computer works in your personal workspace.",
    });

    // Cross-workspace voice call active in wsp_2: Quick CUA in wsp_1 preempts it (never returns busy).
    const theirs = setup();
    theirs.show({
      phase: "connected",
      generation: 7,
      workspace: "wsp_2",
      textOnly: false,
      routerCall: true,
    });
    await theirs.quickCua.submit("request-0000000003", "Open Calendar");
    expect(theirs.calls[0]).toEqual({
      name: "voiceCall.start",
      params: { workspace: "wsp_1", initialMode: "cua", deviceId: "dev_mac" },
    });
    expect(theirs.names()).toContain("voiceCall.sendCommand");
  });

  it("sends requests in Return order while the call is made, and keeps who asked what after the overlay closed", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise });
    void t.quickCua.submit("request-0000000001", "First");
    void t.quickCua.submit("request-0000000002", "Second");
    await t.settle();
    start.resolve();
    await t.settle();
    t.show({ phase: "connected", routerCall: true });
    await t.settle();
    expect(
      t.calls
        .filter((c) => c.name === "voiceCall.sendCommand")
        .map((c) => c.params.text)
    ).toEqual(["First", "Second"]);

    // The overlay closes and opens again with a third request: the first's delegation is still the first's.
    t.quickCua.dismiss();
    await t.quickCua.submit("request-0000000003", "Third");
    t.show({
      delegations: [
        delegation("cmd_1", "progress", "First step", "task_1"),
        delegation("cmd_2", "progress", "Second step", "task_2"),
        delegation("cmd_3", "started"),
      ],
    });
    expect(t.results().map((r) => r.type === "result" && r.requestId)).toEqual([
      "request-0000000001",
      "request-0000000002",
      "request-0000000003",
    ]);
    // Stop reaches every running request, the ones asked before the overlay closed too.
    await t.quickCua.stop();
    t.show({
      delegations: [
        delegation("cmd_1", "progress", "First step", "task_1"),
        delegation("cmd_2", "progress", "Second step", "task_2"),
        delegation("cmd_3", "progress", "Third step", "task_3"),
      ],
    });
    await t.settle();
    expect(
      t.calls.filter((c) => c.name === "tasks.cancel").map((c) => c.params.conversation)
    ).toEqual(["task_1", "task_2", "task_3"]);
    // Asked to stop, they count no more and show no new step: the run ends done at once, and they are cancelled.
    expect(t.statuses().at(-1)).toMatchObject({
      running: 0,
      steps: expect.arrayContaining([{ text: "Done", state: "done" }]),
    });
    expect(JSON.stringify(t.statuses())).not.toMatch(/Third step/u);
  });

  it("keeps a stop through closing the overlay, and cancels the Task once it is known", async () => {
    const t = setup();
    t.show({ phase: "connected", generation: 7, workspace: "wsp_1", routerCall: true });
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    t.show({ delegations: [delegation("cmd_1", "started")] });
    await t.quickCua.stop();
    // Quick Chat opens: the overlay closes.
    t.quickCua.dismiss();
    t.show({ delegations: [delegation("cmd_1", "progress", "Opening", "task_1")] });
    await t.settle();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toEqual([
      { name: "tasks.cancel", params: { group: "grp_1", conversation: "task_1" } },
    ]);
  });

  it("hangs up a call dialled for a request stopped while it was made", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise });
    const submitted = t.quickCua.submit("request-0000000001", "Open Calendar");
    await t.settle();
    expect(t.names()).toEqual(["voiceCall.start"]);
    await t.quickCua.stop();
    t.quickCua.dismiss();
    start.resolve();
    await submitted;
    t.show({ phase: "connected", routerCall: true });
    expect(t.names()).not.toContain("voiceCall.sendCommand");
    // Further changes do not put the hang-up off.
    await t.clock.advanceTo(t.clock.now() + 30_000);
    t.show({ callState: "listening" });
    await t.clock.advanceTo(t.clock.now() + 30_000);
    expect(t.calls.at(-1)).toEqual({
      name: "voiceCall.end",
      params: { generation: 1, textOnly: true, workspace: "wsp_1" },
    });
  });

  it("shows a step again when only its state changes", async () => {
    const t = setup();
    t.show({ phase: "connected", generation: 7, workspace: "wsp_1", routerCall: true });
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    t.show({ delegations: [delegation("cmd_1", "progress", "Calendar", "task_1")] });
    t.show({ delegations: [delegation("cmd_1", "failed", "Calendar", "task_1")] });
    expect(t.statuses().at(-1)).toEqual({
      steps: [
        { text: "Calendar", state: "past", taskId: "task_1" },
        { text: "Calendar", state: "failed", taskId: "task_1" },
      ],
      running: 0,
    });
  });

  it("shows only the run of the workspace it listens in, while another's goes on unseen", async () => {
    const t = setup();
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    void t.quickCua.submit("request-0000000001", "Open Calendar", "wsp_1");
    await t.settle();
    t.show({
      phase: "connected",
      routerCall: true,
      delegations: [delegation("cmd_1", "started")],
    });
    expect(t.results()).toEqual([
      { type: "result", requestId: "request-0000000001", ok: true },
    ]);
    // The focus moves to B: A's overlay ends and B's listens; B's request cannot go there.
    t.focus("wsp_2");
    t.quickCua.dismiss();
    t.quickCua.listen(2, "wsp_2");
    await t.quickCua.submit("request-0000000002", "Open Mail", "wsp_2");
    await t.settle();
    t.show({
      delegations: [
        delegation("cmd_1", "progress", "A-only progress", "task_A", "A-only title"),
      ],
    });
    t.show({
      delegations: [delegation("cmd_1", "done", "Calendar is open", "task_A")],
    });
    const inB = t.told.filter((c) => c.type === "cuaStatus" && c.epoch === 2);
    expect(inB.length).toBeGreaterThan(0);
    // B's own request ran until it failed; A's never counts there, and none of A's steps shows.
    expect(inB.map((c) => (c.type === "cuaStatus" ? c.running : -1))).toEqual([
      0, 1, 0,
    ]);
    expect(JSON.stringify(inB)).not.toMatch(
      /A-only progress|A-only title|task_A|Calendar is open/u
    );
    // A ran to its end all the same.
    expect(t.told.filter((c) => c.type === "cuaStatus" && c.epoch === 1)).not.toEqual(
      []
    );
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toEqual([]);
  });

  it("never shows the person's own words as a step, whole or cut short", async () => {
    const t = setup();
    t.show({ phase: "connected", generation: 7, workspace: "wsp_1", routerCall: true });
    const said = "Put a design review on my calendar at three tomorrow afternoon";
    await t.quickCua.submit("request-0000000001", said);
    // A server may repeat them when it starts, in its 8 s progress, or again after a resume.
    t.show({ delegations: [delegation("cmd_1", "started", said)] });
    t.show({ delegations: [delegation("cmd_1", "progress", said)] });
    t.show({
      delegations: [delegation("cmd_1", "progress", "Put a design review on…")],
    });
    expect(t.statuses().at(-1)).toEqual({ steps: [], running: 1 });
    t.show({
      delegations: [delegation("cmd_1", "progress", "Opening Calendar", "task_1")],
    });
    // A failure that repeats them, or says nothing, shows the failure in its own words.
    t.show({ delegations: [delegation("cmd_1", "failed", ` ${said} `, "task_1")] });
    expect(t.statuses().at(-1)).toEqual({
      steps: [
        { text: "Opening Calendar", state: "past", taskId: "task_1" },
        { text: "Couldn’t finish.", state: "failed", taskId: "task_1" },
      ],
      running: 0,
    });

    const next = setup();
    next.show({
      phase: "connected",
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await next.quickCua.submit("request-0000000001", "Open Calendar");
    next.show({ delegations: [delegation("cmd_1", "started", "Open Calendar")] });
    next.show({ delegations: [delegation("cmd_1", "failed")] });
    expect(next.statuses().at(-1)).toEqual({
      steps: [{ text: "Couldn’t finish.", state: "failed" }],
      running: 0,
    });
  });

  it("shows the Task title of the newest running request, never the person's words, and none once all are over", async () => {
    const t = setup();
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    const said = "Reply to Lin about Friday";
    await t.quickCua.submit("request-0000000001", said);
    t.show({ delegations: [delegation("cmd_1", "started")] });
    // A title that repeats the words, whole, spaced otherwise, or cut short, is none.
    for (const title of [said, ` Reply to  Lin\nabout Friday `, "Reply to Lin…"])
      t.show({
        delegations: [delegation("cmd_1", "progress", "Opening Mail", "task_1", title)],
      });
    expect(t.titles().filter(Boolean)).toEqual([]);
    const first = delegation(
      "cmd_1",
      "progress",
      "Opening Mail",
      "task_1",
      "Lin · Friday dinner"
    );
    t.show({ delegations: [first] });
    expect(t.titles().at(-1)).toBe("Lin · Friday dinner");

    // A second request's Task is the newest; once it is over, the first's shows again; then none.
    await t.quickCua.submit("request-0000000002", "Book a table for two");
    const second = (status: VoiceCallDelegation["status"]) =>
      delegation("cmd_2", status, "Searching", "task_2", "Dinner for two at 7");
    t.show({ delegations: [first, second("progress")] });
    expect(t.titles().at(-1)).toBe("Dinner for two at 7");
    t.show({ delegations: [first, second("done")] });
    expect(t.titles().at(-1)).toBe("Lin · Friday dinner");
    t.show({
      delegations: [
        delegation("cmd_1", "done", "Sent", "task_1", "Lin · Friday dinner"),
        second("done"),
      ],
    });
    expect(t.statuses().at(-1)?.running).toBe(0);
    expect(t.titles().at(-1)).toBeNull();

    // One line, at most 120 characters.
    await t.quickCua.submit("request-0000000003", "Plan the offsite");
    const long = `Plan\nthe ${"offsite ".repeat(30)}`;
    t.show({
      delegations: [delegation("cmd_3", "progress", "Planning", "task_3", long)],
    });
    const title = t.titles().at(-1)!;
    expect(title).toHaveLength(120);
    expect(title).toMatch(/^Plan the offsite offsite .*…$/u);
  });

  it("shows a Task title only once the Task is named, never any asked words of that Task, cut at whole characters", async () => {
    const t = setup();
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin about Friday");
    // No Task named yet: no title, whatever the delegation says.
    t.show({
      delegations: [
        delegation("cmd_1", "progress", "Opening Mail", null, "Lin dinner"),
      ],
    });
    expect(t.titles().filter(Boolean)).toEqual([]);
    // Its start to the end of a word, or cut short with ... , is the person's words.
    for (const title of [
      "reply to lin",
      "Reply to Lin...",
      "Reply to Lin about Friday.",
    ])
      t.show({
        delegations: [delegation("cmd_1", "progress", "Opening Mail", "task_1", title)],
      });
    expect(t.titles().filter(Boolean)).toEqual([]);
    // A second request to the same Task: the first one's words are still the person's.
    await t.quickCua.submit("request-0000000002", "And book a table");
    t.show({
      delegations: [
        delegation(
          "cmd_1",
          "progress",
          "Opening Mail",
          "task_1",
          "Reply to Lin about Friday"
        ),
        delegation(
          "cmd_2",
          "progress",
          "Searching",
          "task_1",
          "Reply to Lin about Friday"
        ),
      ],
    });
    expect(t.titles().filter(Boolean)).toEqual([]);
    // At 120 characters, an emoji and its skin tone stay whole.
    const long = `${"a".repeat(118)}👍🏽bc`;
    t.show({
      delegations: [
        delegation("cmd_1", "progress", "Opening Mail", "task_1", long),
        delegation("cmd_2", "progress", "Searching", "task_1", long),
      ],
    });
    const title = t.titles().at(-1)!;
    expect(title).toBe(`${"a".repeat(118)}👍🏽…`);
    expect(title).not.toMatch(/\p{Cs}/u);
  });

  it("never takes another call's delegation for a request's, after a core restart reuses its number", async () => {
    for (const workspace of ["wsp_2", "wsp_1"]) {
      const t = setup();
      t.quickCua.listen(1, "wsp_1");
      t.show({
        phase: "connected",
        textOnly: true,
        generation: 1,
        workspace: "wsp_1",
        routerCall: true,
      });
      await t.quickCua.submit("request-0000000001", "Reply to Lin");
      t.show({
        delegations: [delegation("cmd_1", "progress", "A step", "task_a", "A title")],
      });
      expect(t.titles().at(-1)).toBe("A title");
      // Another call, number 1 again, whose cmd_1 is another request's.
      t.show({
        workspace,
        delegations: [
          {
            ...delegation("cmd_1", "progress", "B step", "task_b", "B title"),
            clientRequestId: "request-other",
          },
        ],
      });
      expect(t.statuses().at(-1)?.running).toBe(0);
      expect(t.titles().at(-1)).toBeNull();
      expect(JSON.stringify(t.told)).not.toMatch(/B step|B title|task_b/u);
    }
  });

  it("shows nothing of the last session's requests once the session changed", async () => {
    const t = setup();
    t.quickCua.listen(1, "wsp_1");
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    t.show({
      delegations: [delegation("cmd_1", "progress", "Opening Mail", "task_1", "Lin")],
    });
    expect(t.statuses().at(-1)?.running).toBe(1);
    t.quickCua.sessionEnded();
    t.quickCua.listen(2, "wsp_1");
    expect(t.statuses().at(-1)).toEqual({ steps: [], running: 0 });
    expect(t.titles().at(-1)).toBeNull();
  });

  it("ends the run done at once on stop, whatever ended before and whatever still waits to be withdrawn", async () => {
    const withdraw = deferred();
    const t = setup({ holdWithdraw: withdraw.promise });
    t.quickCua.listen(1, "wsp_1");
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    await t.quickCua.submit("request-0000000002", "Open Mail");
    t.show({
      delegations: [
        delegation("cmd_1", "progress", "Writing", "task_1", "Lin"),
        delegation("cmd_2", "failed", "No Mail account"),
      ],
    });
    // A third one the core holds, so it is withdrawn, slowly.
    t.show({ routerCall: false });
    void t.quickCua.submit("request-0000000003", "Open Notes");
    await t.settle();
    const stopped = t.quickCua.stop();
    // Done at once, after the failure too, with nothing running and no title.
    expect(t.statuses().at(-1)).toEqual({
      running: 0,
      steps: expect.arrayContaining([{ text: "Done", state: "done" }]),
    });
    expect(t.statuses().at(-1)?.steps.at(-1)).toEqual({ text: "Done", state: "done" });
    expect(t.titles().at(-1)).toBeNull();
    // The waiting withdrawal does not hold up the Task's cancel.
    await t.settle();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(1);
    withdraw.resolve();
    await stopped;
    // The next request starts a run of its own: nothing of the last one shows.
    t.show({ routerCall: true });
    await t.quickCua.submit("request-0000000004", "Open Calendar");
    expect(t.statuses().at(-1)).toEqual({ steps: [], running: 1 });
  });

  it("keeps a Task that a request asked after the stop runs too, and stops only what was there", async () => {
    const group = deferred();
    const t = setup({ holdGroup: group.promise });
    t.quickCua.listen(1, "wsp_1");
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    t.show({
      delegations: [delegation("cmd_1", "progress", "Writing", "task_1", "Lin")],
    });
    const stopped = t.quickCua.stop();
    // While the Group is read, the person asks more, and the Router gives it to the same Task.
    await t.quickCua.submit("request-0000000002", "And book a table");
    t.show({
      delegations: [
        delegation("cmd_1", "progress", "Writing", "task_1", "Lin"),
        delegation("cmd_2", "progress", "Searching tables", "task_1", "Lin"),
      ],
    });
    group.resolve();
    await stopped;
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toEqual([]);
    expect(t.statuses().at(-1)).toMatchObject({
      running: 1,
      steps: [{ text: "Searching tables", state: "working", taskId: "task_1" }],
    });
  });

  it("never ends a request asked after the stop with the Task the stop cancelled", async () => {
    const cancel = deferred();
    const t = setup({ holdCancel: cancel.promise });
    t.quickCua.listen(1, "wsp_1");
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    const first = delegation("cmd_1", "progress", "Writing", "task_1", "Lin");
    t.show({ delegations: [first] });
    const stopped = t.quickCua.stop();
    await t.settle();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(1);
    const after = t.told.length;
    // While the cancel goes, the person asks more, and the Router gives it to the same Task.
    await t.quickCua.submit("request-0000000002", "And book a table");
    const second = (status: VoiceCallDelegation["status"], summary: string) =>
      delegation("cmd_2", status, summary, "task_1", "Lin");
    t.show({ delegations: [first, second("progress", "Searching tables")] });
    cancel.resolve();
    await stopped;
    t.show({ delegations: [first, second("progress", "Booking at 7")] });
    expect(t.statuses().at(-1)?.running).toBe(1);
    t.show({ delegations: [first, second("done", "Booked for 7")] });
    expect(t.statuses().at(-1)).toEqual({
      running: 0,
      steps: [
        { text: "Searching tables", state: "past", taskId: "task_1" },
        { text: "Booking at 7", state: "past", taskId: "task_1" },
        { text: "Booked for 7", state: "done", taskId: "task_1" },
      ],
    });
    // Once the cancel answered too, a later request to that Task runs on its own word.
    await t.quickCua.submit("request-0000000003", "And tell Lin");
    t.show({
      delegations: [
        first,
        second("done", "Booked for 7"),
        delegation("cmd_3", "progress", "Writing to Lin", "task_1"),
      ],
    });
    expect(t.statuses().at(-1)?.running).toBe(1);
    expect(JSON.stringify(t.told.slice(after))).not.toMatch(/"failed"/u);
  });

  it("opens a web address here at once, with no call", async () => {
    const opened: string[] = [];
    const local: QuickCuaLocal = {
      match: async (text) =>
        text === "open github.com"
          ? { name: "github.com", path: "https://github.com/", url: true }
          : null,
      open: async (app) => {
        opened.push(app.path);
      },
    };
    const t = setup({ local });
    t.quickCua.listen(1, "wsp_1");
    await t.quickCua.submit("request-0000000001", "open github.com");
    await t.settle();
    expect(opened).toEqual(["https://github.com/"]);
    expect(t.results()).toEqual([
      { type: "result", requestId: "request-0000000001", ok: true },
    ]);
    expect(t.statuses().at(-1)).toMatchObject({
      running: 0,
      steps: [
        { text: "Opening github.com", state: "past" },
        { text: "Opened github.com", state: "done" },
      ],
    });
    expect(t.names()).not.toContain("voiceCall.sendCommand");
  });

  it("tells the stop as one status ending on done, with nothing failed on the way", async () => {
    const open = deferred();
    const local: QuickCuaLocal = {
      match: async (text) =>
        text === "Open Notes"
          ? { name: "Notes", path: "/System/Applications/Notes.app" }
          : null,
      open: () => open.promise,
    };
    const t = setup({ local });
    t.quickCua.listen(1, "wsp_1");
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    t.show({
      delegations: [delegation("cmd_1", "progress", "Writing", "task_1", "Lin")],
    });
    void t.quickCua.submit("request-0000000002", "Open Notes");
    await t.settle();
    const before = t.statuses().length;
    await t.quickCua.stop();
    open.resolve();
    await t.settle();
    const told = t.statuses().slice(before);
    expect(told).toHaveLength(1);
    expect(told[0]?.steps.at(-1)).toEqual({ text: "Done", state: "done" });
    expect(JSON.stringify(told)).not.toMatch(/"failed"/u);
  });

  it("cancels a Task once for one stop, also for its request that comes to the Task after the cancel", async () => {
    const t = setup();
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    await t.quickCua.submit("request-0000000002", "And book a table");
    const first = delegation("cmd_1", "progress", "Writing", "task_1");
    t.show({ delegations: [first] });
    await t.quickCua.stop();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(1);
    // The second request, stopped by the same stop, comes to the Task only now: it is over with it.
    t.show({
      delegations: [first, delegation("cmd_2", "progress", "Searching", "task_1")],
    });
    await t.settle();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(1);
    expect(t.statuses().at(-1)?.running).toBe(0);
    // Each frees its own place on the call.
    expect(taskCancelled(t).map((c) => c.params)).toEqual([
      { delegationId: "cmd_1", taskId: "task_1", generation: 7 },
      { delegationId: "cmd_2", taskId: "task_1", generation: 7 },
    ]);
  });

  it("cancels a Task again for a later stop of a request the Task runs again", async () => {
    const t = setup();
    t.quickCua.listen(1, "wsp_1");
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    const first = delegation("cmd_1", "progress", "Writing", "task_1");
    t.show({ delegations: [first] });
    await t.quickCua.stop();
    // The Router takes the next request on the same Task, which runs again.
    await t.quickCua.submit("request-0000000002", "And book a table");
    const second = delegation("cmd_2", "progress", "Searching", "task_1");
    t.show({ delegations: [first, second] });
    expect(t.statuses().at(-1)?.running).toBe(1);
    await t.quickCua.stop();
    expect(t.names().filter((n) => n === "chat.resolveWorkspaceChat")).toHaveLength(2);
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(2);
    expect(t.statuses().at(-1)?.running).toBe(0);
  });

  it("cancels a Task once more for a stop asked while its cancel went, and settles each stop by its own", async () => {
    const cancel = deferred();
    const t = setup({ holdCancel: cancel.promise });
    t.quickCua.listen(1, "wsp_1");
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    const first = delegation("cmd_1", "progress", "Writing", "task_1");
    t.show({ delegations: [first] });
    const firstStop = t.quickCua.stop();
    await t.settle();
    await t.quickCua.submit("request-0000000002", "And book a table");
    t.show({
      delegations: [first, delegation("cmd_2", "progress", "Searching", "task_1")],
    });
    // Stopped too, before the first cancel answered: that cancel is not this stop's.
    const secondStop = t.quickCua.stop();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(1);
    cancel.resolve();
    await Promise.all([firstStop, secondStop]);
    await t.settle();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(2);
    expect(t.statuses().at(-1)?.running).toBe(0);
  });

  it("cancels nothing for a stop whose request ended by itself while the Group was read, and still cancels for the next", async () => {
    const group = deferred();
    const t = setup({ holdGroup: group.promise });
    t.quickCua.listen(1, "wsp_1");
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    t.show({ delegations: [delegation("cmd_1", "progress", "Writing", "task_1")] });
    const firstStop = t.quickCua.stop();
    await t.settle();
    // The first request ends by itself; the next one comes to the same Task and is stopped too.
    await t.quickCua.submit("request-0000000002", "And book a table");
    t.show({
      delegations: [
        delegation("cmd_1", "done", "Sent", "task_1"),
        delegation("cmd_2", "progress", "Searching", "task_1"),
      ],
    });
    const secondStop = t.quickCua.stop();
    group.resolve();
    await Promise.all([firstStop, secondStop]);
    await t.settle();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(1);
    expect(t.statuses().at(-1)?.running).toBe(0);
  });

  it("runs a request again when its Task could not be cancelled, so stop can be tried again", async () => {
    const t = setup({ failCancel: true });
    t.quickCua.listen(1, "wsp_1");
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    t.show({
      delegations: [delegation("cmd_1", "progress", "Writing", "task_1", "Lin")],
    });
    await t.quickCua.stop();
    expect(t.statuses().at(-1)).toMatchObject({ running: 1 });
    expect(t.statuses().at(-1)?.steps.at(-1)).toEqual({
      text: "Couldn’t stop. Try again.",
      state: "failed",
    });
    expect(t.titles().at(-1)).toBe("Lin");
    // Not tried again by itself, only by another stop.
    t.show({
      delegations: [delegation("cmd_1", "progress", "Still writing", "task_1", "Lin")],
    });
    await t.settle();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(1);
    await t.quickCua.stop();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(2);
  });

  it("stops only the workspace it is asked for: another workspace's request and Task go on", async () => {
    const open = deferred();
    const local: QuickCuaLocal = {
      match: async (text) =>
        text === "Open Notes"
          ? { name: "Notes", path: "/System/Applications/Notes.app" }
          : null,
      open: () => open.promise,
    };
    const t = setup({ local });
    t.quickCua.listen(1, "wsp_1");
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    t.show({
      delegations: [delegation("cmd_1", "progress", "Writing", "task_A", "Lin")],
    });
    // The focus moves to B, where the overlay listens and opens an app here.
    t.focus("wsp_2");
    t.quickCua.dismiss();
    t.quickCua.listen(2, "wsp_2");
    void t.quickCua.submit("request-0000000002", "Open Notes", "wsp_2");
    await t.settle();
    // Stop (or Esc) in B: B's run ends; A's request and Task are untouched.
    await t.quickCua.stop("wsp_2");
    open.resolve();
    await t.settle();
    expect(t.names()).not.toContain("tasks.cancel");
    expect(t.names()).not.toContain("voiceCall.taskCancelled");
    const inB = t.told.flatMap((c) =>
      c.type === "cuaStatus" && c.epoch === 2 ? [c] : []
    );
    expect(inB.at(-1)?.running).toBe(0);
    expect(inB.at(-1)?.steps.at(-1)?.state).toBe("done");
    // A still runs: its Task is cancelled only by a stop of A.
    await t.quickCua.stop("wsp_1");
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toEqual([
      { name: "tasks.cancel", params: { group: "grp_1", conversation: "task_A" } },
    ]);
  });

  it("stops nothing for a listening without a workspace", async () => {
    const t = setup();
    t.show({ phase: "connected", generation: 7, workspace: "wsp_1", routerCall: true });
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    t.show({ delegations: [delegation("cmd_1", "progress", "Opening", "task_1")] });
    t.quickCua.listen(1, undefined);
    await t.quickCua.stop();
    await t.settle();
    expect(t.names()).not.toContain("tasks.cancel");
  });

  it("tells the call a cancelled Task only once its cancel succeeded on the same call", async () => {
    const ok = setup();
    ok.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await ok.quickCua.submit("request-0000000001", "Reply to Lin");
    ok.show({ delegations: [delegation("cmd_1", "progress", "Writing", "task_1")] });
    await ok.quickCua.stop();
    await ok.settle();
    expect(taskCancelled(ok)).toEqual([
      {
        name: "voiceCall.taskCancelled",
        params: { delegationId: "cmd_1", taskId: "task_1", generation: 7 },
      },
    ]);

    const failed = setup({ failCancel: true });
    failed.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await failed.quickCua.submit("request-0000000001", "Reply to Lin");
    failed.show({
      delegations: [delegation("cmd_1", "progress", "Writing", "task_1")],
    });
    await failed.quickCua.stop();
    await failed.settle();
    expect(failed.names()).toContain("tasks.cancel");
    expect(taskCancelled(failed)).toEqual([]);

    const hold = deferred();
    const moved = setup({ holdCancel: hold.promise });
    moved.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await moved.quickCua.submit("request-0000000001", "Reply to Lin");
    moved.show({ delegations: [delegation("cmd_1", "progress", "Writing", "task_1")] });
    const stopped = moved.quickCua.stop();
    await moved.settle();
    expect(moved.names()).toContain("tasks.cancel");
    // Another call comes while the cancel goes.
    moved.show({ generation: 8, delegations: [] });
    hold.resolve();
    await stopped;
    await moved.settle();
    expect(taskCancelled(moved)).toEqual([]);
  });

  it("frees only the stopped request's place when a request not stopped joins its Task while the cancel goes", async () => {
    const cancel = deferred();
    const t = setup({ holdCancel: cancel.promise });
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    const first = delegation("cmd_1", "progress", "Writing", "task_1");
    t.show({ delegations: [first] });
    const stopped = t.quickCua.stop();
    await t.settle();
    expect(t.names()).toContain("tasks.cancel");
    // Asked after the stop, B goes to the same Task while A's cancel goes.
    await t.quickCua.submit("request-0000000002", "And book a table");
    t.show({
      delegations: [first, delegation("cmd_2", "progress", "Searching", "task_1")],
    });
    cancel.resolve();
    await stopped;
    await t.settle();
    expect(taskCancelled(t).map((c) => c.params)).toEqual([
      { delegationId: "cmd_1", taskId: "task_1", generation: 7 },
    ]);
    expect(t.statuses().at(-1)?.running).toBe(1);
  });

  it("stops ten requests on one call one after another, telling the call each cancelled Task", async () => {
    const t = setup();
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    for (let n = 1; n <= 10; n += 1) {
      const id = `request-${String(n).padStart(10, "0")}`;
      await t.quickCua.submit(id, `Task ${n}`);
      t.show({
        delegations: [delegation(`cmd_${n}`, "progress", "Working", `task_${n}`)],
      });
      await t.quickCua.stop();
      await t.settle();
      expect(t.statuses().at(-1)?.running).toBe(0);
    }
    expect(
      t.calls.filter((c) => c.name === "tasks.cancel").map((c) => c.params.conversation)
    ).toEqual(Array.from({ length: 10 }, (_, i) => `task_${i + 1}`));
    expect(
      t.calls.filter((c) => c.name === "voiceCall.taskCancelled").map((c) => c.params)
    ).toEqual(
      Array.from({ length: 10 }, (_, i) => ({
        delegationId: `cmd_${i + 1}`,
        taskId: `task_${i + 1}`,
        generation: 7,
      }))
    );
  });

  it("never shows a step with words of another request of the same Task, nor a Chinese start of them", async () => {
    const t = setup();
    t.show({
      phase: "connected",
      textOnly: true,
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    await t.quickCua.submit("request-0000000001", "Reply to Lin");
    await t.quickCua.submit("request-0000000002", "Book a table");
    // One value: the first request's summary repeats the second's words.
    t.show({
      delegations: [
        delegation("cmd_1", "progress", "Book a table", "task_1"),
        delegation("cmd_2", "progress", "Searching", "task_1"),
      ],
    });
    expect(JSON.stringify(t.statuses())).not.toMatch(/Book a table/u);
    await t.quickCua.submit("request-0000000003", "把明天的会议改到 3 点");
    t.show({
      delegations: [
        delegation("cmd_1", "progress", "Book a table", "task_1"),
        delegation("cmd_2", "progress", "Searching", "task_1"),
        delegation("cmd_3", "progress", "Opening Calendar", "task_3", "把明天的会议"),
      ],
    });
    expect(t.titles().filter(Boolean)).toEqual([]);
  });

  it("sends a request only in the session and workspace of its Return", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise });
    void t.quickCua.submit("request-0000000001", "Open Calendar");
    await t.settle();
    // While A's call is made, the person moves to a team workspace, asks B, and comes back.
    t.focus("team_b");
    void t.quickCua.submit("request-0000000002", "Open Mail");
    t.focus("wsp_1");
    start.resolve();
    await t.settle();
    t.show({ phase: "connected", routerCall: true });
    await t.settle();
    expect(
      t.calls
        .filter((c) => c.name === "voiceCall.sendCommand")
        .map((c) => c.params.text)
    ).toEqual(["Open Calendar"]);
    expect(t.results()).toEqual([
      {
        type: "result",
        requestId: "request-0000000002",
        ok: false,
        message: "The workspace changed before this went. Try again.",
      },
    ]);

    // A new session: what waited never goes.
    const next = setup();
    next.show({ phase: "connected", generation: 7, workspace: "wsp_1" });
    void next.quickCua.submit("request-0000000001", "Open Calendar");
    await next.settle();
    expect(next.held.has("request-0000000001")).toBe(true);
    next.quickCua.sessionEnded();
    await next.settle();
    expect(next.held.size).toBe(0);
    expect(next.names()).toContain("voiceCall.withdrawCommand");
  });

  it("hangs up its own call a minute after a Stop cancelled the Task, even if the Router says no more", async () => {
    const t = setup();
    void t.quickCua.submit("request-0000000001", "Open Calendar");
    await t.settle();
    t.show({
      phase: "connected",
      routerCall: true,
      delegations: [delegation("cmd_1", "progress", "Opening", "task_1")],
    });
    await t.quickCua.stop();
    expect(t.statuses().at(-1)).toMatchObject({ running: 0 });
    t.quickCua.dismiss();
    await t.clock.advanceTo(t.clock.now() + 60_000);
    expect(t.calls.at(-1)).toEqual({
      name: "voiceCall.end",
      params: { generation: 1, textOnly: true, workspace: "wsp_1" },
    });
  });

  it("ends the run on a failure when the call ends with a request only started", async () => {
    const t = setup();
    t.show({ phase: "connected", generation: 7, workspace: "wsp_1", routerCall: true });
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    t.show({ delegations: [delegation("cmd_1", "started")] });
    t.show({ ...idle });
    expect(t.statuses().at(-1)).toEqual({
      steps: [{ text: "Couldn’t finish.", state: "failed" }],
      running: 0,
    });
  });

  it("stops only the requests it names, never one given up or the person's own", async () => {
    const t = setup();
    t.show({ phase: "connected", generation: 7, workspace: "wsp_1", routerCall: true });
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    // Not taken in 15 s: given up.
    await t.clock.advanceTo(t.clock.now() + 15_000);
    await t.quickCua.submit("request-0000000002", "Open Mail");
    // A resume replays both, in any order, with the person's own work.
    t.show({
      delegations: [
        delegation("cmd_2", "progress", "Mail", "task_b"),
        delegation("dlg_voice", "progress", "Booking", "task_voice"),
        delegation("cmd_1", "progress", "Calendar", "task_a"),
      ],
    });
    await t.quickCua.stop();
    await t.settle();
    expect(
      t.calls.filter((c) => c.name === "tasks.cancel").map((c) => c.params.conversation)
    ).toEqual(["task_b"]);
  });

  it("cancels its own Task on Stop without any shared-voice guard", async () => {
    const t = setup();
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    t.show({
      phase: "connected",
      routerCall: true,
      delegations: [delegation("cmd_1", "progress", "Opening Calendar", "task_1")],
    });
    await t.quickCua.stop();
    await t.settle();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toEqual([
      { name: "tasks.cancel", params: { group: "grp_1", conversation: "task_1" } },
    ]);
    expect(t.statuses().at(-1)).toMatchObject({ running: 0 });
  });

  it("cancels a Task its requests share once, and ends them all", async () => {
    const t = setup();
    t.show({ phase: "connected", generation: 7, workspace: "wsp_1", routerCall: true });
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    await t.quickCua.submit("request-0000000002", "Then add lunch");
    t.show({
      delegations: [
        delegation("cmd_1", "progress", "Opening Calendar", "task_1"),
        delegation("cmd_2", "progress", "Adding lunch", "task_1"),
      ],
    });
    await t.quickCua.stop();
    await t.settle();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toEqual([
      { name: "tasks.cancel", params: { group: "grp_1", conversation: "task_1" } },
    ]);
    expect(t.statuses().at(-1)).toMatchObject({ running: 0 });
  });

  it("ends a request that comes late to a Task already cancelled, and still hangs up on time", async () => {
    const t = setup();
    void t.quickCua.submit("request-0000000001", "Open Calendar");
    await t.settle();
    t.show({
      phase: "connected",
      routerCall: true,
      delegations: [delegation("cmd_1", "progress", "Opening", "task_1")],
    });
    await t.quickCua.submit("request-0000000002", "Then add lunch");
    await t.quickCua.stop();
    await t.settle();
    // The second request reaches the cancelled Task afterwards.
    t.show({
      delegations: [
        delegation("cmd_1", "progress", "Opening", "task_1"),
        delegation("cmd_2", "progress", "Adding lunch", "task_1"),
      ],
    });
    await t.settle();
    expect(t.calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(1);
    expect(t.statuses().at(-1)).toMatchObject({ running: 0 });
    t.quickCua.dismiss();
    await t.clock.advanceTo(t.clock.now() + 60_000);
    expect(t.calls.at(-1)).toEqual({
      name: "voiceCall.end",
      params: { generation: 1, textOnly: true, workspace: "wsp_1" },
    });
  });

  it("hangs up only its own call when turned off", async () => {
    const t = setup();
    void t.quickCua.submit("request-0000000001", "Open Calendar");
    await t.settle();
    t.show({ phase: "connected", routerCall: true });
    t.quickCua.shutDown();
    expect(t.calls.at(-1)).toEqual({
      name: "voiceCall.end",
      params: { generation: 1, textOnly: true, workspace: "wsp_1" },
    });

    const theirs = setup();
    theirs.show({
      phase: "connected",
      generation: 7,
      workspace: "wsp_1",
      routerCall: true,
    });
    theirs.quickCua.shutDown();
    expect(theirs.names()).not.toContain("voiceCall.end");
  });

  it("preempts active voice call on listen(), releases mic, and ignores late updates from the dying phone generation", async () => {
    const start = deferred();
    const end = deferred();
    const t = setup({ holdStart: start.promise, holdEnd: end.promise });
    t.show({
      phase: "connected",
      generation: 7,
      workspace: "wsp_2",
      textOnly: false,
      routerCall: true,
      delegations: [delegation("dlg_voice", "progress", "Phone task", "task_phone")],
    });
    t.quickCua.listen(1, "wsp_1");
    // Late topic update from the dying phone generation (7) arriving before hang-up settles must NOT close QCC.
    t.show({
      phase: "connected",
      generation: 7,
      workspace: "wsp_2",
      textOnly: false,
      routerCall: true,
    });
    expect(t.told.filter((c) => c.type === "cuaClose")).toEqual([]);
    end.resolve();
    start.resolve();
    await t.settle();
    // Immediately hangs up the non-textOnly voice call (generation 7) and pre-dials cua in wsp_1; never cancels phone Task.
    expect(t.calls).toEqual([
      { name: "voiceCall.end", params: { generation: 7, textOnly: false } },
      {
        name: "voiceCall.start",
        params: { workspace: "wsp_1", initialMode: "cua", deviceId: "dev_mac" },
      },
    ]);
    expect(t.names()).not.toContain("tasks.cancel");
  });

  it("closes QCC capsule, cancels queued requests, and preserves dispatched cloud Tasks when a phone call starts", async () => {
    const t = setup();
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    t.show({
      phase: "connected",
      generation: 1,
      workspace: "wsp_1",
      textOnly: true,
      routerCall: true,
      delegations: [delegation("cmd_1", "progress", "Opening Calendar", "task_1")],
    });
    // Also queue a local request that has not been sent yet (behind a held dial/send).
    const holdLocal = deferred();
    const t2 = setup({
      local: {
        match: async () => {
          await holdLocal.promise;
          return null;
        },
        open: async () => undefined,
      },
    });
    t2.quickCua.listen(1, "wsp_1");
    await t2.settle();
    void t2.quickCua.submit("request-0000000002", "Open Notes");
    // Phone call starts -> QCC closes capsule, forgets own call, cancels queued request, never cancels cloud Task.
    t.show({
      phase: "calling",
      generation: 2,
      workspace: "wsp_1",
      textOnly: false,
      routerCall: null,
      delegations: [],
    });
    expect(t.told).toContainEqual({ type: "cuaClose" });
    expect(t.names()).not.toContain("tasks.cancel");
    // Advancing past linger never sends voiceCall.end on the phone call.
    await t.clock.advanceTo(t.clock.now() + 120_000);
    expect(t.names()).not.toContain("voiceCall.end");

    t2.show({
      phase: "calling",
      generation: 2,
      workspace: "wsp_1",
      textOnly: false,
      routerCall: null,
    });
    expect(t2.told).toContainEqual({ type: "cuaClose" });
    holdLocal.resolve();
    await t2.settle();
    expect(t2.names()).not.toContain("voiceCall.sendCommand");
  });

  it("self-destructs a stale async #dial that resolves after a phone call preempted Quick CUA", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise, quietStart: true });
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    // Before #dial resolves, a phone call starts (generation 10).
    t.show({
      phase: "calling",
      generation: 10,
      workspace: "wsp_1",
      textOnly: false,
      routerCall: null,
    });
    expect(t.told).toContainEqual({ type: "cuaClose" });
    // Now the stale #dial resolves with generation 1 -> hangs up only stale textOnly generation 1, never phone gen 10.
    start.resolve();
    await t.settle();
    expect(t.calls.at(-1)).toEqual({
      name: "voiceCall.end",
      params: { generation: 1, textOnly: true, workspace: "wsp_1" },
    });
  });

  it("hangs up at once a call it made after being turned off", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise });
    void t.quickCua.submit("request-0000000001", "Open Calendar");
    await t.settle();
    t.quickCua.shutDown();
    start.resolve();
    await t.settle();
    expect(t.calls.at(-1)).toEqual({
      name: "voiceCall.end",
      params: { generation: 1, textOnly: true, workspace: "wsp_1" },
    });
    expect(t.names()).not.toContain("voiceCall.sendCommand");
    // No later hang-up is left waiting.
    await t.clock.advanceTo(t.clock.now() + 120_000);
    expect(t.names().filter((n) => n === "voiceCall.end")).toHaveLength(1);
  });

  it("dials ahead when the overlay opens, so Return sends at once on that call", async () => {
    const t = setup();
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    expect(t.calls).toEqual([
      {
        name: "voiceCall.start",
        params: { workspace: "wsp_1", initialMode: "cua", deviceId: "dev_mac" },
      },
    ]);
    await t.quickCua.submit("request-0000000001", "Open Calendar");
    expect(t.names()).toEqual(["voiceCall.start", "voiceCall.sendCommand"]);

    // Closed after a request went: hung up a minute later.
    t.show({
      phase: "connected",
      routerCall: true,
      delegations: [delegation("cmd_1", "done", "Calendar is open", "task_1")],
    });
    t.quickCua.dismiss();
    await t.clock.advanceTo(t.clock.now() + 59_999);
    expect(t.names()).not.toContain("voiceCall.end");
    await t.clock.advanceTo(t.clock.now() + 1);
    expect(t.names()).toContain("voiceCall.end");

    // Closed with nothing asked: hung up at once.
    const closed = setup();
    closed.quickCua.listen(1, "wsp_1");
    await closed.settle();
    closed.quickCua.dismiss();
    expect(closed.names()).toEqual(["voiceCall.start", "voiceCall.end"]);

    // Left open with nothing asked: hung up after 15 s.
    const open = setup();
    open.quickCua.listen(1, "wsp_1");
    await open.settle();
    await open.clock.advanceTo(open.clock.now() + 14_999);
    expect(open.names()).toEqual(["voiceCall.start"]);
    await open.clock.advanceTo(open.clock.now() + 1);
    expect(open.names()).toEqual(["voiceCall.start", "voiceCall.end"]);
  });

  it("never dials ahead without this computer's device, or over its own textOnly call", async () => {
    const t = setup();
    t.focus("wsp_2");
    t.quickCua.listen(1, "wsp_2");
    await t.settle();
    expect(t.calls).toEqual([]);
    // Once its own textOnly call is up, listen() does not dial a second one.
    t.focus("wsp_1");
    t.quickCua.listen(2, "wsp_1");
    await t.settle();
    expect(t.calls).toHaveLength(1);
    t.quickCua.listen(3, "wsp_1");
    await t.settle();
    expect(t.calls).toHaveLength(1);
  });

  it("hangs up a call dialled ahead when the session ends or Quick CUA is turned off meanwhile", async () => {
    for (const end of ["sessionEnded", "shutDown"] as const) {
      const start = deferred();
      const t = setup({ holdStart: start.promise });
      t.quickCua.listen(1, "wsp_1");
      await t.settle();
      t.quickCua[end]();
      start.resolve();
      await t.settle();
      expect(t.names()).toEqual(["voiceCall.start", "voiceCall.end"]);
    }
  });

  it("opens an app installed here with no call, and leaves anything more to the Router", async () => {
    const opened: string[] = [];
    const local: QuickCuaLocal = {
      match: async (text) =>
        text === "open Calculator"
          ? { name: "Calculator", path: "/System/Applications/Calculator.app" }
          : null,
      open: async (app) => {
        opened.push(app.path);
      },
    };
    const t = setup({ local });
    await t.quickCua.submit("request-0000000001", "open Calculator");
    expect(opened).toEqual(["/System/Applications/Calculator.app"]);
    expect(t.calls).toEqual([]);
    expect(t.results()).toEqual([
      { type: "result", requestId: "request-0000000001", ok: true },
    ]);
    expect(t.statuses().at(-1)).toEqual({
      steps: [
        { text: "Opening Calculator", state: "past" },
        { text: "Opened Calculator", state: "done" },
      ],
      running: 0,
    });
    // Opened here: no Task, so no title.
    expect(t.titles().filter(Boolean)).toEqual([]);

    await t.quickCua.submit("request-0000000002", "open Safari and search flights");
    expect(t.names()).toEqual(["voiceCall.start", "voiceCall.sendCommand"]);
    expect(opened).toHaveLength(1);

    // Stopped while it waited behind another: it never opens.
    const start = deferred();
    const queued = setup({ local, holdStart: start.promise });
    void queued.quickCua.submit("request-0000000003", "Open Mail");
    const behind = queued.quickCua.submit("request-0000000004", "open Calculator");
    await queued.quickCua.stop();
    start.resolve();
    await behind;
    expect(opened).toHaveLength(1);
  });

  it("ends the run on a failure when the app does not open", async () => {
    const t = setup({
      local: {
        match: async () => ({ name: "Calculator", path: "/x/Calculator.app" }),
        open: () => Promise.reject(new Error("LSOpen failed")),
      },
    });
    await t.quickCua.submit("request-0000000001", "open Calculator");
    expect(t.calls).toEqual([]);
    expect(t.statuses().at(-1)).toEqual({
      steps: [
        { text: "Opening Calculator", state: "past" },
        { text: "Couldn’t finish.", state: "failed" },
      ],
      running: 0,
    });
  });

  /** A local way whose match and open answer when told. */
  function heldLocal() {
    const matching = deferred();
    const opening = deferred();
    const opened: string[] = [];
    const local: QuickCuaLocal = {
      match: async (text) => {
        await matching.promise;
        return text === "open Calculator"
          ? { name: "Calculator", path: "/A/Calculator.app" }
          : null;
      },
      open: async (app) => {
        await opening.promise;
        opened.push(app.path);
      },
    };
    return { local, matching, opening, opened };
  }

  it("never takes the person's call for its own, even when a restarted core numbers it as its own was", async () => {
    const t = setup();
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    // The core restarts: its calls are numbered from 1 again, and the person speaks on theirs.
    t.show({ ...idle });
    t.show({ phase: "connected", generation: 1, workspace: "wsp_1", textOnly: false });
    await t.clock.advanceTo(t.clock.now() + 15_000);
    t.quickCua.dismiss();
    t.quickCua.shutDown();
    expect(t.names()).toEqual(["voiceCall.start"]);
  });

  it("opens an app at once while the call is still being dialled ahead", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise });
    const held = heldLocal();
    held.matching.resolve();
    held.opening.resolve();
    const quick = setup({ holdStart: start.promise, local: held.local });
    quick.quickCua.listen(1, "wsp_1");
    await quick.quickCua.submit("request-0000000001", "open Calculator");
    expect(held.opened).toEqual(["/A/Calculator.app"]);
    expect(quick.names()).toEqual(["voiceCall.start"]);

    // Closed before the call is made: hung up as soon as it is.
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    t.quickCua.dismiss();
    start.resolve();
    await t.settle();
    expect(t.names()).toEqual(["voiceCall.start", "voiceCall.end"]);
  });

  it("hangs up a call dialled ahead and never used 15 s on, even with the overlay open", async () => {
    const held = heldLocal();
    held.matching.resolve();
    held.opening.resolve();
    const t = setup({ local: held.local });
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    await t.quickCua.submit("request-0000000001", "open Calculator");
    await t.clock.advanceTo(t.clock.now() + 14_999);
    expect(t.names()).toEqual(["voiceCall.start"]);
    await t.clock.advanceTo(t.clock.now() + 1);
    expect(t.names()).toEqual(["voiceCall.start", "voiceCall.end"]);
  });

  it("opens nothing for a request whose workspace changed, or that was stopped, while its app was looked up", async () => {
    const moved = heldLocal();
    const t = setup({ local: moved.local });
    const submitted = t.quickCua.submit("request-0000000001", "open Calculator");
    t.focus("wsp_2");
    moved.matching.resolve();
    moved.opening.resolve();
    await submitted;
    expect(moved.opened).toEqual([]);
    expect(t.results()).toEqual([
      {
        type: "result",
        requestId: "request-0000000001",
        ok: false,
        message: "The workspace changed before this went. Try again.",
      },
    ]);

    const stopped = heldLocal();
    const s = setup({ local: stopped.local });
    const asked = s.quickCua.submit(
      "request-0000000001",
      "open Safari and search flights"
    );
    await s.quickCua.stop();
    stopped.matching.resolve();
    await asked;
    expect(s.calls).toEqual([]);
  });

  it("shows nothing late for an app still opening when the run was stopped or the session ended", async () => {
    for (const end of ["stop", "sessionEnded"] as const) {
      const held = heldLocal();
      held.matching.resolve();
      const t = setup({ local: held.local });
      const submitted = t.quickCua.submit("request-0000000001", "open Calculator");
      await t.settle();
      if (end === "stop") await t.quickCua.stop();
      else t.quickCua.sessionEnded();
      held.opening.resolve();
      await submitted;
      const texts = t
        .statuses()
        .flatMap((status) => status.steps.map((step) => step.text));
      expect(texts).not.toContain("Opened Calculator");
      expect(t.statuses().at(-1)?.running ?? 0).toBe(0);
    }
  });

  it("hangs up a call whose dialling another one followed, and keeps the newer as its own", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise });
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    t.focus("wsp_2");
    void t.quickCua.submit("request-0000000001", "Book a table");
    await t.settle();
    start.resolve();
    await t.settle();
    const ends = () =>
      t.calls.filter((c) => c.name === "voiceCall.end").map((c) => c.params.generation);
    expect(ends()).toEqual([1]);
    expect(
      t.calls.find((c) => c.name === "voiceCall.sendCommand")?.params.generation
    ).toBe(2);
    t.quickCua.shutDown();
    expect(ends()).toEqual([1, 2]);
  });

  it("hangs up when turned off a call made but not shown yet", async () => {
    const t = setup({ quietStart: true });
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    t.quickCua.shutDown();
    expect(t.names()).toEqual(["voiceCall.start", "voiceCall.end"]);
  });

  it("keeps a call used before its start answered for a minute after the overlay closes", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise, quietStart: true });
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    // The core shows the call it is making before its start answers.
    t.show({ phase: "calling", generation: 1, workspace: "wsp_1", textOnly: true });
    void t.quickCua.submit("request-0000000001", "Book a table");
    await t.settle();
    start.resolve();
    await t.settle();
    t.show({
      phase: "connected",
      routerCall: true,
      delegations: [delegation("cmd_1", "done", "Booked", "task_1")],
    });
    t.quickCua.dismiss();
    await t.clock.advanceTo(t.clock.now() + 59_999);
    expect(t.names()).not.toContain("voiceCall.end");
    await t.clock.advanceTo(t.clock.now() + 1);
    expect(t.names()).toContain("voiceCall.end");
  });

  it("sends nothing to a workspace left while its call was dialled", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise });
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    const submitted = t.quickCua.submit("request-0000000001", "Book a table");
    await t.settle();
    t.focus("wsp_2");
    start.resolve();
    await submitted;
    expect(t.names()).not.toContain("voiceCall.sendCommand");
    expect(t.results()).toEqual([
      {
        type: "result",
        requestId: "request-0000000001",
        ok: false,
        message: "The workspace changed before this went. Try again.",
      },
    ]);
  });

  it("never hangs up a call dialled ahead for a request another workspace could not make", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise, quietStart: true });
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    t.show({ phase: "calling", generation: 1, workspace: "wsp_1", textOnly: true });
    void t.quickCua.submit("request-0000000001", "Book a table");
    await t.settle();
    t.focus("wsp_2");
    await t.quickCua.submit("request-0000000002", "Open Mail");
    start.resolve();
    await t.settle();
    expect(t.names()).not.toContain("voiceCall.end");
    expect(
      t.calls.find((c) => c.name === "voiceCall.sendCommand")?.params.generation
    ).toBe(1);
    expect(t.results()).toEqual([
      {
        type: "result",
        requestId: "request-0000000002",
        ok: false,
        message: "Another call is in progress. Try again after it ends.",
      },
    ]);
  });

  it("never hangs up the person's call when turned off after its own call ended unseen", async () => {
    const start = deferred();
    const t = setup({ holdStart: start.promise, quietStart: true });
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    t.show({ phase: "calling", generation: 1, workspace: "wsp_1", textOnly: true });
    // Hung up elsewhere before its start answered; then a restarted core numbers the person's call 1.
    t.show({ ...idle });
    start.resolve();
    await t.settle();
    t.show({ phase: "connected", generation: 1, workspace: "wsp_2", textOnly: false });
    t.quickCua.shutDown();
    expect(t.names()).toEqual(["voiceCall.start"]);
  });

  it("forwards optional activeApp to voiceCall.sendCommand", async () => {
    const t = setup();
    t.quickCua.listen(1, "wsp_1");
    await t.settle();
    await t.quickCua.submit("request-0000000099", "Reply to thread", "wsp_1", "Slack");
    await t.settle();
    const cmd = t.calls.find((c) => c.name === "voiceCall.sendCommand");
    expect(cmd?.params).toMatchObject({
      text: "Reply to thread",
      id: "request-0000000099",
      activeApp: "Slack",
    });
  });

  it("stops Salix Tasks via tasks.setStatus (including 409 refresh retry, false refusal, terminal short-circuit) and station Tasks via tasks.cancel", async () => {
    const summaryQueue: Array<Record<string, unknown> | null> = [];
    const setStatusResults: Array<boolean | Error> = [];
    const calls: Array<{ name: string; params: Record<string, unknown> }> = [];
    const clock = new ManualMainClock();
    let listener: ((value: VoiceCallValue) => void) | undefined;
    let call: VoiceCallValue = {
      ...idle,
      phase: "connected",
      generation: 1,
      workspace: "wsp_1",
      textOnly: true,
      routerCall: true,
      delegations: [],
    };
    const quickCua = new QuickCua({
      clock,
      locale: "en",
      call: async (name, params) => {
        calls.push({ name, params });
        if (name === "chat.resolveWorkspaceChat")
          return { status: "ready", groupId: "grp_1", workspaceId: params.workspaceId };
        if (name === "tasks.setStatus") {
          const next = setStatusResults.shift();
          if (next instanceof Error) throw next;
          return next ?? true;
        }
        return null;
      },
      subscribeCall: (fn) => {
        listener = fn;
        fn(call);
        return () => undefined;
      },
      workspace: () => "wsp_1",
      deviceId: () => "dev_1",
      openTask: () => undefined,
      tell: () => undefined,
      taskSummary: async () => (summaryQueue.shift() ?? null) as never,
    });

    const sendAndTake = async (id: string, taskId: string) => {
      await quickCua.submit(id, "Do work", "wsp_1");
      call = {
        ...call,
        delegations: [
          {
            id: `del_${id}`,
            status: "progress",
            summary: null,
            taskId,
            taskTitle: "Work",
            clientRequestId: id,
          },
        ],
      };
      listener?.(call);
    };

    // 1. Salix Task: setStatus returns false -> stop fails and does NOT release delegation.
    await sendAndTake("req-salix-1", "tsk_salix_1");
    summaryQueue.push({
      id: "tsk_salix_1",
      group_id: "grp_1",
      kind: "agent_task",
      status: "active",
      title: "Work",
      updated_at: 10,
    });
    setStatusResults.push(false);
    await quickCua.stop("wsp_1");
    expect(calls.filter((c) => c.name === "tasks.setStatus")).toEqual([
      {
        name: "tasks.setStatus",
        params: {
          group: "grp_1",
          conversation: "tsk_salix_1",
          status: "cancelled",
          version: 10,
        },
      },
    ]);
    expect(calls.some((c) => c.name === "tasks.cancel")).toBe(false);
    expect(calls.some((c) => c.name === "voiceCall.taskCancelled")).toBe(false);

    // 2. Salix Task: 409 conflict refreshes summary and retries once with fresh version -> succeeds.
    summaryQueue.push(
      {
        id: "tsk_salix_1",
        group_id: "grp_1",
        kind: "agent_task",
        status: "active",
        title: "Work",
        updated_at: 10,
      },
      {
        id: "tsk_salix_1",
        group_id: "grp_1",
        kind: "agent_task",
        status: "active",
        title: "Work",
        updated_at: 19,
      }
    );
    setStatusResults.push(
      Object.assign(new Error("conflict"), { code: "conflict", status: 409 }),
      true
    );
    await quickCua.stop("wsp_1");
    expect(calls.some((c) => c.name === "tasks.refresh")).toBe(true);
    expect(
      calls.filter((c) => c.name === "tasks.setStatus").map((c) => c.params.version)
    ).toEqual([10, 10, 19]);
    expect(calls.some((c) => c.name === "voiceCall.taskCancelled")).toBe(true);

    // 3. Already-terminal Task short-circuits without calling setStatus or cancel.
    calls.length = 0;
    await sendAndTake("req-term-1", "tsk_term_1");
    summaryQueue.push({
      id: "tsk_term_1",
      group_id: "grp_1",
      kind: "agent_task",
      status: "completed",
      title: "Work",
      updated_at: 20,
    });
    await quickCua.stop("wsp_1");
    expect(calls.some((c) => c.name === "tasks.setStatus")).toBe(false);
    expect(calls.some((c) => c.name === "tasks.cancel")).toBe(false);
    expect(calls.some((c) => c.name === "voiceCall.taskCancelled")).toBe(true);

    // 4. Station-hosted Task (runs_on.kind === "stillfail") uses tasks.cancel.
    calls.length = 0;
    await sendAndTake("req-stn-1", "tsk_stn_1");
    summaryQueue.push({
      id: "tsk_stn_1",
      group_id: "grp_1",
      kind: "agent_task",
      status: "active",
      title: "Work",
      updated_at: 30,
      runs_on: { kind: "stillfail", device_id: "dev_1" },
    });
    await quickCua.stop("wsp_1");
    expect(calls.filter((c) => c.name === "tasks.cancel")).toHaveLength(1);
    expect(calls.some((c) => c.name === "tasks.setStatus")).toBe(false);
    quickCua.close();
  });

  it("aborts Salix stop without writing when another unstopped request takes over the same Task during taskSummary or 409 refresh", async () => {
    const calls: Array<{ name: string; params: Record<string, unknown> }> = [];
    const clock = new ManualMainClock();
    let listener: ((value: VoiceCallValue) => void) | undefined;
    let call: VoiceCallValue = {
      ...idle,
      phase: "connected",
      generation: 1,
      workspace: "wsp_1",
      textOnly: true,
      routerCall: true,
      delegations: [],
    };
    const pendingSummaries: Array<(value: Record<string, unknown> | null) => void> = [];
    const setStatusResults: Array<boolean | Error> = [];
    const quickCua = new QuickCua({
      clock,
      locale: "en",
      call: async (name, params) => {
        calls.push({ name, params });
        if (name === "chat.resolveWorkspaceChat")
          return { status: "ready", groupId: "grp_1", workspaceId: params.workspaceId };
        if (name === "tasks.setStatus") {
          const next = setStatusResults.shift();
          if (next instanceof Error) throw next;
          return next ?? true;
        }
        return null;
      },
      subscribeCall: (fn) => {
        listener = fn;
        fn(call);
        return () => undefined;
      },
      workspace: () => "wsp_1",
      deviceId: () => "dev_1",
      openTask: () => undefined,
      tell: () => undefined,
      taskSummary: async () =>
        (await new Promise<Record<string, unknown> | null>((resolve) => {
          pendingSummaries.push(resolve);
        })) as never,
    });

    // (a) A's taskSummary is pending while B takes over tsk_shared -> 0 tasks.setStatus calls.
    await quickCua.submit("req-a", "Step A", "wsp_1");
    call = {
      ...call,
      delegations: [
        {
          id: "del_a",
          status: "progress",
          summary: null,
          taskId: "tsk_shared",
          taskTitle: "Shared",
          clientRequestId: "req-a",
        },
      ],
    };
    listener?.(call);

    const stopA = quickCua.stop("wsp_1");
    await Promise.resolve();
    await Promise.resolve();
    expect(pendingSummaries).toHaveLength(1);

    // B arrives unstopped and is bound to the same Task before A's summary resolves.
    await quickCua.submit("req-b", "Step B", "wsp_1");
    call = {
      ...call,
      delegations: [
        ...call.delegations,
        {
          id: "del_b",
          status: "progress",
          summary: null,
          taskId: "tsk_shared",
          taskTitle: "Shared",
          clientRequestId: "req-b",
        },
      ],
    };
    listener?.(call);

    pendingSummaries.shift()!({
      id: "tsk_shared",
      group_id: "grp_1",
      kind: "agent_task",
      status: "active",
      title: "Shared",
      updated_at: 10,
    });
    await stopA;
    expect(calls.some((c) => c.name === "tasks.setStatus")).toBe(false);
    expect(calls.some((c) => c.name === "voiceCall.taskCancelled")).toBe(false);

    // (b) During 409 refresh retry for B, C takes over tsk_shared -> no second tasks.setStatus.
    calls.length = 0;
    setStatusResults.push(
      Object.assign(new Error("conflict"), { code: "conflict", status: 409 }),
      true
    );
    const stopB = quickCua.stop("wsp_1");
    await Promise.resolve();
    await Promise.resolve();
    pendingSummaries.shift()!({
      id: "tsk_shared",
      group_id: "grp_1",
      kind: "agent_task",
      status: "active",
      title: "Shared",
      updated_at: 10,
    });
    // Wait until first setStatus throws 409 and refresh's second taskSummary is pending.
    for (let i = 0; i < 6 && pendingSummaries.length === 0; i += 1) {
      await Promise.resolve();
    }
    expect(pendingSummaries).toHaveLength(1);

    // C arrives unstopped on tsk_shared before the refreshed summary resolves.
    await quickCua.submit("req-c", "Step C", "wsp_1");
    call = {
      ...call,
      delegations: [
        ...call.delegations,
        {
          id: "del_c",
          status: "progress",
          summary: null,
          taskId: "tsk_shared",
          taskTitle: "Shared",
          clientRequestId: "req-c",
        },
      ],
    };
    listener?.(call);

    pendingSummaries.shift()!({
      id: "tsk_shared",
      group_id: "grp_1",
      kind: "agent_task",
      status: "active",
      title: "Shared",
      updated_at: 19,
    });
    await stopB;
    expect(calls.filter((c) => c.name === "tasks.setStatus")).toHaveLength(1);
    expect(calls.some((c) => c.name === "voiceCall.taskCancelled")).toBe(false);
    quickCua.close();
  });
});
