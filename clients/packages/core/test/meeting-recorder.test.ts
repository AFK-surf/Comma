// Electron's meeting recorder in the core (meeting/recorder.ts, tasks.ts, outputs.ts): which meeting is offered, when
// capture starts and stops, and the meeting's Task, on a TestClock, against Main's meeting parts as the core sees them
// (testing/meeting.ts) and a Task API that follows the server's meeting plan.
import { CoreClient } from "@comma/core-kernel/client";
import { utf8 } from "@comma/core-kernel";
import * as messages from "@comma/i18n/messages";
import { describe, expect, it } from "vitest";
import type { MeetingRecorderValue } from "../src/contract.ts";
import type { MeetingCaptureState, MeetingPresenceMeeting } from "../src/host.ts";
import {
  MEETING_JOURNAL_KEY,
  localStorageWorkspaceIdFor,
} from "../src/meeting/tasks.ts";
import {
  FakeHost,
  FakeMeetingMain,
  inProcessOpener,
  json,
  meetingFixture,
  offline,
  signedIn,
  signedOut,
  startTestCore,
} from "../src/testing/index.ts";
import { comparable, replay } from "../src/testing/replay.ts";

const { meeting, recording, capture } = meetingFixture;
const groups = "/v1/comma/groups/group/meeting-tasks";

/** When a meeting entered at the TestClock's start started, as `locale` words it on this device. */
const started = (locale: string) =>
  new Intl.DateTimeFormat(locale, {
    month: "short",
    day: "numeric",
    hour: "numeric",
    minute: "2-digit",
  }).format(Date.UTC(2026, 0, 1));

type Receipt = {
  group_id: string;
  task_id: string;
  status: string;
  meeting: {
    occurrence_id: string;
    name: string;
    archive_date: string;
    started_at: number;
    phase: string;
    version: number;
  };
};

/** The Task API as the server plans meetings: one Task per occurrence, newer versions only, closed Tasks refuse. */
function taskServer(host: FakeHost) {
  const tasks = new Map<string, Receipt>();
  const commands: string[] = [];
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [{ id: "workspace", group_id: "group", name: "Main" }],
  });
  host.api.on("POST", "/v1/comma/me/bootstrap", {
    status: "ready",
    workspace: { id: "workspace", group_id: "group", name: "Main" },
  });
  host.api.on("POST", groups, (request) => {
    const entry = request.body as Receipt["meeting"];
    let task = tasks.get(entry.occurrence_id);
    if (!task) {
      task = {
        group_id: "group",
        task_id: `task-${tasks.size}`,
        status: "active",
        meeting: { ...entry, phase: "awaiting_recording", version: 0 },
      };
      tasks.set(entry.occurrence_id, task);
      commands.push(`enter ${task.task_id}`);
    }
    return json(200, task);
  });
  host.api.on("POST", `${groups}/*`, (request) => {
    const id = decodeURIComponent(request.path.split("/").at(-1)!);
    const command = request.body as {
      action: string;
      version: number;
      smart_summary?: boolean;
    };
    const task = tasks.get(id);
    if (!task) return json(404, { error: "not_found" });
    const received = `${task.task_id} ${command.action} v${command.version}`;
    if (command.version <= task.meeting.version) {
      commands.push(`${received} unchanged`);
      return json(200, task);
    }
    const closed =
      task.status === "archived" ||
      !["awaiting_recording", "recording", "paused"].includes(task.meeting.phase);
    if (closed) {
      commands.push(`${received} rejected`);
      return json(409, { error: "meeting_closed" });
    }
    // Mirrors systems/apps/salix_im/lib/salix_im/desktop_meeting.ex:32-33.
    if (command.action === "dismiss" && task.meeting.phase !== "awaiting_recording") {
      commands.push(`${received} rejected`);
      return json(409, { error: "A recorded meeting cannot be dismissed" });
    }
    commands.push(received);
    const phase =
      command.action === "finalize"
        ? command.smart_summary
          ? "processing"
          : "saved"
        : (({ dismiss: "dismissed", discard: "discarded" } as Record<string, string>)[
            command.action
          ] ?? command.action);
    const next = {
      ...task,
      status: phase === "dismissed" ? "archived" : task.status,
      meeting: { ...task.meeting, phase, version: command.version },
    };
    tasks.set(id, next);
    return json(200, next);
  });
  return { tasks, commands };
}

function setup(
  options: {
    initial?: MeetingPresenceMeeting[];
    /** Initial capture event sent at launch (`null` omits it so tests can send presence before capture). */
    initialCapture?: { state: MeetingCaptureState; meetingKey?: string } | null;
    /** Whether the detector can see meetings at launch. */
    available?: boolean;
    auto?: boolean;
    host?: FakeHost;
    main?: FakeMeetingMain;
    /** Omit initial sign-in so tests can replay Main's startup events before the vault sign-in finishes. */
    lateSignIn?: boolean;
  } = {}
) {
  const host = options.host ?? new FakeHost();
  const main = options.main ?? new FakeMeetingMain();
  host.meeting = main;
  const server = taskServer(host);
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  let value: MeetingRecorderValue | undefined;
  client.subscribe(
    { topic: "meetingRecorder" },
    (v) => (value = v as MeetingRecorderValue),
    () => undefined
  );
  if (!options.lateSignIn) core.observeSession(signedIn("alice"));
  const preferences = {
    meetingStartRecording: options.auto ? ("auto" as const) : ("reminder" as const),
    meetingHideRecorder: false,
    meetingSmartSummary: true,
  };
  main.emit({ kind: "preferences", preferences });
  main.emit({ kind: "clientVisible", visible: true });
  if (options.initialCapture !== null) {
    const cap = options.initialCapture ?? { state: { ...capture, status: "idle" } };
    main.emit({
      kind: "capture",
      state: cap.state,
      ...(cap.meetingKey ? { meetingKey: cap.meetingKey } : {}),
    });
  }
  let revision = 1;
  const present = (meetings: MeetingPresenceMeeting[]) =>
    main.emit({
      kind: "presence",
      state: { available: options.available ?? true, revision: ++revision, meetings },
    });
  present(options.initial ?? [meeting]);
  const time = host.time!;
  const state = () => value!;
  const act = async (
    action: "start" | "dismiss" | "pause" | "resume" | "stop" | "discard",
    key = meeting.key
  ) => {
    const done = client.call("meetingRecorder.action", {
      action,
      meetingKey: key,
      generation: state().generation,
    });
    await time.pass(100);
    return done;
  };
  const journal = () =>
    JSON.parse(new TextDecoder().decode(host.storage.get(MEETING_JOURNAL_KEY)!)) as {
      entry: { occurrence_id: string };
      version: number;
      final?: { recordingId: string };
      receipt?: Receipt;
    }[];
  return {
    host,
    main,
    core,
    client,
    server,
    time,
    state,
    act,
    present,
    preferences,
    journal,
    async settle(ms = 100) {
      await time.pass(ms);
    },
    setPreferences(patch: Partial<typeof preferences>) {
      Object.assign(preferences, patch);
      main.emit({ kind: "preferences", preferences: { ...preferences } });
    },
  };
}

describe("the meeting recorder", () => {
  it("prompts for a meeting present at launch and enters its Task, never recording until Start", async () => {
    const t = setup();
    await t.settle();
    expect(t.state()).toMatchObject({
      phase: "detected",
      meeting: { key: meeting.key },
      taskSync: {
        status: "synced",
        task: { groupId: "group", taskId: "task-0", workspaceId: "workspace" },
      },
    });
    expect(t.main.seen("start")).toEqual([]);
    await t.act("start");
    expect(t.main.seen("start")).toEqual([
      expect.objectContaining({
        meeting: expect.objectContaining({ key: meeting.key }),
      }),
    ]);
    expect(t.state().phase).toBe("recording");
    expect(t.server.commands).toEqual(["enter task-0", "task-0 recording v1"]);
  });

  it("names a meeting's Task by its platform and start, never by the browser it runs in", async () => {
    const titles = async (entered: MeetingPresenceMeeting, locale = "en") => {
      const t = setup({ initial: [] });
      await t.client.call("chat.locale", { locale });
      t.present([entered]);
      await t.settle();
      return [...t.server.tasks.values()].map((task) => task.meeting.name);
    };
    const chrome = { ...meeting, name: "Google Chrome", kind: "browser" as const };
    expect(await titles(chrome, "zh-CN")).toEqual([`会议 · ${started("zh-CN")}`]);
    expect(await titles(meeting)).toEqual([`Zoom meeting · ${started("en")}`]);
    // Comma's own browser knows its page's platform.
    const page = { ...chrome, name: "Google Meet", browserTabId: "meet" };
    expect(await titles(page)).toEqual([`Google Meet meeting · ${started("en")}`]);
  });

  it("starts a meeting joined after launch only in Auto, once, and not during another capture", async () => {
    const t = setup({ initial: [] });
    await t.settle();
    t.present([meeting]);
    await t.settle();
    expect(t.state().phase).toBe("detected");
    expect(t.main.seen("start")).toHaveLength(0);

    const auto = setup({ initial: [], auto: true });
    auto.present([meeting]);
    await auto.settle();
    auto.present([meeting]);
    await auto.settle();
    expect(auto.main.seen("start")).toHaveLength(1);
    expect(auto.state().phase).toBe("recording");

    const manual = setup({ initial: [], auto: true });
    manual.main.emit({ kind: "capture", state: { ...capture, status: "recording" } });
    manual.present([meeting]);
    await manual.settle();
    expect(manual.main.seen("start")).toHaveLength(0);
  });

  it("keeps the recording when another tab joins and offers the queued meeting after Stop", async () => {
    const first = { ...meeting, key: "tab-a:room", kind: "browser" as const };
    const second = { ...first, key: "tab-b:room" };
    const t = setup({ initial: [first] });
    await t.settle();
    await t.act("start", first.key);
    t.present([first, second]);
    await t.settle();
    expect(t.state().meeting?.key).toBe(first.key);
    await t.act("stop", first.key);
    expect(t.state()).toMatchObject({
      phase: "detected",
      meeting: { key: second.key },
    });
    expect(t.main.seen("start")).toHaveLength(1);
  });

  it("serializes Stop from two windows and shows one receipt once Drive saved it, then its Task", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    const release = t.main.hold("stop");
    const first = t.act("stop");
    await t.act("stop");
    expect(t.state()).toMatchObject({ phase: "saving", saved: null });
    release();
    await first;
    await t.settle();
    expect(t.main.seen("stop")).toHaveLength(1);
    expect(t.state()).toMatchObject({
      phase: "idle",
      saved: {
        recording,
        summary: "queued",
        task: { groupId: "group", taskId: "task-0", workspaceId: "workspace" },
      },
    });
    expect(t.server.commands.at(-1)).toBe("task-0 finalize v2");
    const finalize = t.host.api.seen("POST", `${groups}/*`).at(-1)!.body;
    expect(finalize).toMatchObject({
      action: "finalize",
      smart_summary: true,
      file: { localFileRef: `lfi1_${"a".repeat(43)}` },
      recording: { driveFile: recording.driveFile },
    });
    // The snapshot and registration happen before the finalize, for the same session.
    expect(t.main.calls.map((c) => c.op)).toEqual(
      expect.arrayContaining(["snapshot", "register", "markBound"])
    );
    await t.client.call("meetingRecorder.acknowledgeSaved", { receiptId: 99 });
    expect(t.state().saved).not.toBeNull();
    const ack = t.client.call("meetingRecorder.acknowledgeSaved", {
      receiptId: t.state().saved!.receiptId,
    });
    await t.settle();
    await ack;
    expect(t.state().saved).toBeNull();
  });

  it("does not request a summary when Smart summary is off, and pauses without stopping", async () => {
    const t = setup();
    t.setPreferences({ meetingSmartSummary: false, meetingHideRecorder: true });
    await t.settle();
    await t.act("start");
    expect(t.state()).toMatchObject({ phase: "recording", hideRecorder: true });
    await t.act("pause");
    expect(t.state().phase).toBe("paused");
    await t.act("resume");
    expect(t.state().phase).toBe("recording");
    t.main.on("pause", () => ({
      failure: { kind: "failed", reason: "Temporary pause failure" },
    }));
    await t.act("pause");
    expect(t.state()).toMatchObject({
      phase: "recording",
      error: "Temporary pause failure",
    });
    await t.act("stop");
    await t.settle();
    expect(t.host.api.seen("POST", `${groups}/*`).at(-1)!.body).toMatchObject({
      action: "finalize",
      smart_summary: false,
    });
    expect(t.server.commands).toEqual([
      "enter task-0",
      "task-0 recording v1",
      "task-0 paused v2",
      "task-0 recording v3",
      "task-0 finalize v4",
    ]);
  });

  it("dismisses or discards without a file, and does not offer that meeting again", async () => {
    for (const intent of ["dismiss", "discard"] as const) {
      const t = setup();
      await t.settle();
      if (intent === "discard") await t.act("start");
      await t.act(intent);
      t.present([meeting]);
      await t.settle();
      expect(t.state()).toMatchObject({ phase: "idle", saved: null });
      expect(t.main.seen("stop")).toEqual([]);
      expect(t.server.commands.at(-1)).toBe(
        intent === "dismiss" ? "task-0 dismiss v1" : "task-0 discard v2"
      );
    }
  });

  it("stops after the meeting's 5 s ending grace, and a capped capture once", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    t.present([{ ...meeting, status: "ending" }]);
    await t.time.pass(4_999);
    expect(t.main.seen("stop")).toHaveLength(0);
    await t.time.pass(1);
    await t.settle();
    expect(t.main.seen("stop")).toHaveLength(1);

    const capped = setup();
    await capped.settle();
    await capped.act("start");
    capped.main.emit({
      kind: "capture",
      state: { ...capture, status: "recording", capped: true },
    });
    await capped.settle();
    expect(capped.main.seen("stop")).toHaveLength(1);
  });

  it("cancels a start that completes after sign-out, and a failed start can be dismissed", async () => {
    const t = setup();
    await t.settle();
    const release = t.main.hold("start");
    const starting = t.client.call("meetingRecorder.action", {
      action: "start",
      meetingKey: meeting.key,
      generation: t.state().generation,
    });
    await t.settle();
    expect(t.main.seen("start")).toHaveLength(1);
    t.core.observeSession(signedIn("bob"));
    release();
    await t.settle();
    await starting;
    expect(t.main.seen("cancel")).toHaveLength(1);
    expect(t.state().phase).not.toBe("recording");

    // A detector that cannot see meetings ends none: the Task waits until it sees again.
    const seen = setup();
    await seen.settle();
    seen.core.close();
    const blind = setup({
      host: new FakeHost({ storage: seen.host.storage }),
      initial: [],
      available: false,
    });
    for (const [id, task] of seen.server.tasks) blind.server.tasks.set(id, task);
    await blind.settle();
    expect(blind.server.commands).toEqual([]);
    blind.main.emit({
      kind: "presence",
      state: { available: true, revision: 99, meetings: [] },
    });
    await blind.settle();
    expect(blind.server.commands).toEqual(["task-0 dismiss v1"]);

    const failed = setup();
    await failed.settle();
    failed.main.on("start", () => ({
      failure: { kind: "failed", reason: "Recorder window unavailable" },
    }));
    await failed.act("start");
    expect(failed.state()).toMatchObject({
      phase: "error",
      error: "Recorder window unavailable",
    });
    await failed.act("dismiss");
    expect(failed.state().phase).toBe("idle");
  });

  it("lets Stop end a pending microphone switch without reviving the saved capture", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    const release = t.main.hold("selectMicrophone");
    const selecting = t.client.call("meetingRecorder.selectMicrophone", {
      deviceId: "studio",
      meetingKey: meeting.key,
      generation: t.state().generation,
    });
    await t.settle();
    await t.act("stop");
    expect(t.main.seen("stop")).toHaveLength(1);
    expect(t.state().phase).toBe("idle");
    release();
    await t.settle();
    await selecting;
    expect(t.state().phase).toBe("idle");
    expect(t.state().saved).not.toBeNull();
  });

  it("adopts the capture Main kept for a meeting when the core starts again", async () => {
    const host = new FakeHost();
    const main = new FakeMeetingMain();
    const t = setup({ host, main });
    await t.settle();
    main.emit({
      kind: "capture",
      state: { ...capture, status: "recording" },
      meetingKey: meeting.key,
    });
    await t.settle();
    expect(t.state()).toMatchObject({
      phase: "recording",
      meeting: { key: meeting.key },
    });
    await t.act("stop");
    expect(main.seen("stop")).toHaveLength(1);
  });
});

describe("the meeting Task lane", () => {
  it("retries a refused registration twice after 5 s and 15 s with the same saved command", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    let registrations = 0;
    t.main.on("register", () => {
      registrations++;
      return { failure: { kind: "registration", retryable: true } };
    });
    await t.act("stop");
    await t.settle();
    expect(t.state().saved).toMatchObject({
      summary: "error",
      summaryError:
        "Meeting submission (register): The station or file registration is temporarily unavailable.",
    });
    await t.time.pass(5_000, 500);
    expect(registrations).toBe(2);
    await t.time.pass(15_000, 1_000);
    expect(registrations).toBe(3);
    await t.time.pass(60_000, 1_000);
    expect(registrations).toBe(3);
    expect(t.main.seen("snapshot")).toHaveLength(1);

    // A retry the person asks for goes; it reuses the same recording id and file.
    const saved = t.journal()[0]!;
    t.main.on("register", () => null);
    const retried = t.client.call("meetingRecorder.retryTaskSync", {});
    await t.settle();
    await retried;
    expect(t.state().saved).toMatchObject({ summary: "queued" });
    expect(t.journal()[0]!.final?.recordingId).toBe(saved.final?.recordingId);
    expect(t.server.commands.at(-1)).toBe("task-0 finalize v2");
  });

  it("stops retrying a failed finalize once the session it failed in ended", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    let registrations = 0;
    t.main.on("register", () => {
      registrations++;
      return { failure: { kind: "registration", retryable: true } };
    });
    await t.act("stop");
    await t.settle();
    expect(registrations).toBe(1);
    t.core.observeSession(signedOut());
    await t.time.pass(60_000, 1_000);
    expect(registrations).toBe(1);
  });

  it("does not retry a refused submission on its own, and words it without the server's body", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    t.host.api.on("POST", `${groups}/*`, (request) =>
      (request.body as { action: string }).action === "finalize"
        ? json(403, { error: "secret detail" })
        : json(200, { status: "x" })
    );
    await t.act("stop");
    await t.settle();
    await t.time.pass(60_000, 1_000);
    expect(t.state().saved?.summaryError).toBe(
      "Meeting submission (submit): HTTP 403."
    );
    expect(
      t.host.api
        .seen("POST", `${groups}/*`)
        .filter((r) => (r.body as { action: string }).action === "finalize")
    ).toHaveLength(1);
  });

  it("surfaces localized billing copy without leaking server prose when prepare returns 402", async () => {
    const host = new FakeHost();
    const t = setup({ host, initial: [] });
    await t.settle();
    host.api.on("POST", groups, () =>
      json(402, {
        error: "billing_unavailable",
        reason: "insufficient_credits",
        message: "secret detail",
      })
    );
    t.present([meeting]);
    await t.settle();
    expect(t.state().taskSync).toMatchObject({
      status: "error",
      error: messages.meeting_submission_insufficient_credits({}, { locale: "en" }),
    });
    expect(t.state().taskSync?.error).not.toContain("secret detail");
  });

  it("keeps the journal across a restart, asks about continuity and reuses the original Task", async () => {
    const t = setup();
    await t.settle();
    t.core.close();
    const host = new FakeHost({ storage: t.host.storage });
    const main = new FakeMeetingMain();
    const again = setup({ host, main, initial: [{ ...meeting, key: "zoom:restart" }] });
    // The server still has the Task the first run entered.
    for (const [id, task] of t.server.tasks) again.server.tasks.set(id, task);
    await again.settle();
    expect(main.seen("recover")).toEqual([{ name: "Zoom" }]);
    await again.act("start", "zoom:restart");
    expect(again.state().taskSync?.task?.taskId).toBe("task-0");
    expect(again.server.commands).toEqual(["task-0 recording v1"]);
  });

  it("dismisses an unrecorded Task whose meeting ended unseen: after a restart, a failed start or another account", async () => {
    const t = setup();
    await t.settle();
    t.core.close();
    const host = new FakeHost({ storage: t.host.storage });
    const main = new FakeMeetingMain();
    const again = setup({ host, main, initial: [] });
    for (const [id, task] of t.server.tasks) again.server.tasks.set(id, task);
    await again.settle();
    expect(main.seen("recover")).toEqual([]);
    expect(again.server.commands).toEqual(["task-0 dismiss v1"]);

    const failed = setup();
    await failed.settle();
    failed.main.on("start", () => ({
      failure: { kind: "failed", reason: "Recorder window unavailable" },
    }));
    await failed.act("start");
    expect(failed.state().phase).toBe("error");
    failed.present([]);
    await failed.settle();
    expect(failed.server.commands).toEqual(["enter task-0", "task-0 dismiss v1"]);

    const switched = setup();
    await switched.settle();
    switched.core.observeSession(signedIn("bob"));
    switched.present([]);
    await switched.settle();
    // Bob's own Task for the meeting ends with it; Alice's waits for Alice.
    const bob = ["enter task-0", "enter task-1", "task-1 dismiss v1"];
    expect(switched.server.commands).toEqual(bob);
    switched.core.observeSession(signedIn("alice"));
    await switched.settle();
    expect(switched.server.commands).toEqual([...bob, "task-0 dismiss v1"]);
  });

  it("carries Main's journal from before the core over once, its queued commands included", async () => {
    const host = new FakeHost();
    const main = new FakeMeetingMain();
    const legacy = [
      {
        account: "https://api.comma.test:alice",
        key: "zoom:old",
        app: "Zoom",
        entry: {
          occurrence_id: "occurrence-old",
          name: "Zoom",
          started_at: 1,
          archive_date: "2026-09-27",
        },
        workspace: { id: "workspace", group_id: "group" },
        receipt: {
          group_id: "group",
          task_id: "task-old",
          status: "active",
          meeting: {
            occurrence_id: "occurrence-old",
            name: "Zoom",
            archive_date: "2026-09-27",
            started_at: 1,
            phase: "recording",
            version: 1,
          },
        },
        outputs: [],
        version: 2,
        action: "paused",
      },
    ];
    main.on("legacy", () => JSON.stringify(legacy));
    const t = setup({ host, main, initial: [] });
    t.server.tasks.set("occurrence-old", legacy[0]!.receipt);
    await t.settle();
    expect(t.server.commands).toEqual(["task-old paused v2"]);
    expect(t.journal()[0]!.entry.occurrence_id).toBe("occurrence-old");
    // Once kept on the device, Main's file is not read again.
    t.core.close();
    const next = new FakeMeetingMain();
    next.on("legacy", () => {
      throw new Error("read again");
    });
    const again = setup({
      host: new FakeHost({ storage: host.storage }),
      main: next,
      initial: [],
    });
    await again.settle();
    expect(next.seen("legacy")).toEqual([]);
  });

  it("keeps an unreadable journal's bytes and records audio without a Task", async () => {
    const host = new FakeHost();
    host.storage.set(MEETING_JOURNAL_KEY, utf8("invalid journal"));
    const t = setup({ host });
    await t.settle();
    expect(t.state().taskSync).toMatchObject({
      status: "error",
      error: expect.stringContaining("Saved meeting sync data could not be read"),
    });
    await t.act("start");
    expect(t.state().phase).toBe("recording");
    expect(new TextDecoder().decode(host.storage.get(MEETING_JOURNAL_KEY))).toBe(
      "invalid journal"
    );
    expect(t.server.commands).toEqual([]);
  });

  it("sends a meeting offered again after dismissal to a new Task, never to the archived one", async () => {
    const t = setup();
    await t.settle();
    await t.act("dismiss");
    t.present([]);
    await t.settle();
    t.present([meeting]);
    await t.settle();
    await t.act("start");
    await t.act("stop");
    await t.settle();
    expect(t.server.commands).toEqual([
      "enter task-0",
      "task-0 dismiss v1",
      "enter task-1",
      "task-1 recording v1",
      "task-1 finalize v2",
    ]);
    expect(t.state().saved).toMatchObject({
      task: { taskId: "task-1" },
      summary: "queued",
    });
  });

  it("saves the agent's outputs next to the recording in Drive, only exact names, then says so", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    const conversation = "/v1/comma/groups/group/conversations/task-0";
    const files = ["transcript.txt", "transcript.json", "summary.md"];
    t.host.api.on("GET", conversation, {
      status: "ready_for_review",
      messages: [
        {
          message_id: "user",
          actor_type: "user",
          content: files.map((ext) => ({ type: "file", path: `/a/meeting.${ext}` })),
        },
        {
          message_id: "result",
          actor_type: "agent",
          content: [
            { type: "file", path: "/a/wrong.md" },
            ...files.map((ext) => ({ type: "file", path: `/a/meeting.${ext}` })),
          ],
        },
      ],
    });
    t.host.api.on("GET", `${conversation}/messages/result/attachments/*`, {
      status: 200,
      headers: [],
      body: utf8("output"),
    });
    await t.act("stop");
    await t.settle(1_000);
    expect(t.main.seen("write").map((w) => w.path)).toEqual([
      "recording/2026-09-09/meeting.transcript.txt",
      "recording/2026-09-09/meeting.transcript.json",
      "recording/2026-09-09/meeting.summary.md",
    ]);
    expect(
      t.host.api.requests
        .filter((r) => r.path.includes("/attachments/"))
        .map((r) => r.path.split("/").at(-1))
    ).toEqual(["1", "2", "3"]);
    expect(t.state().saved).toMatchObject({ archive: "done", summary: "queued" });
  });

  it("reads a Task still working again only after the messages it read", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    const conversation = "/v1/comma/groups/group/conversations/task-0";
    const events = "/v1/comma/groups/group/conversations/events";
    t.host.api.onStream(events);
    const files = ["transcript.txt", "transcript.json", "summary.md"];
    t.host.api.on("GET", conversation, (request) =>
      new URLSearchParams(request.path.split("?")[1]).get("after_seq") === "1"
        ? json(200, {
            status: "ready_for_review",
            messages: [
              {
                message_id: "result",
                seq: 2,
                actor_type: "agent",
                content: files.map((ext) => ({
                  type: "file",
                  file_name: `meeting.${ext}`,
                })),
              },
            ],
          })
        : json(200, {
            status: "running",
            messages: [{ message_id: "user", seq: 1, actor_type: "user", content: [] }],
          })
    );
    t.host.api.on("GET", `${conversation}/messages/result/attachments/*`, {
      status: 200,
      headers: [],
      body: utf8("output"),
    });
    await t.act("stop");
    await t.settle(1_000);
    t.host.api.open(events)!.event({ type: "conversation_list_invalidated" });
    await t.settle(1_000);
    expect(
      t.host.api
        .seen("GET", conversation)
        .map((r) => new URLSearchParams(r.path.split("?")[1]).get("after_seq"))
    ).toEqual([null, "1"]);
    expect(t.main.seen("write")).toHaveLength(3);
  });

  it("names the Task by its summary's heading, unless the person renamed it or it is archived", async () => {
    const renames = async (
      task: { title?: string; status?: string } = {},
      patchStatus = 200
    ) => {
      const t = setup();
      await t.settle();
      await t.act("start");
      const conversation = "/v1/comma/groups/group/conversations/task-0";
      t.host.api.on("GET", conversation, () =>
        json(200, {
          status: task.status ?? "ready_for_review",
          title: task.title ?? [...t.server.tasks.values()][0]!.meeting.name,
          messages: [
            {
              message_id: "result",
              actor_type: "agent",
              content: ["transcript.txt", "transcript.json", "summary.md"].map(
                (ext) => ({ type: "file", file_name: `meeting.${ext}` })
              ),
            },
          ],
        })
      );
      t.host.api.on("GET", `${conversation}/messages/result/attachments/*`, (r) => ({
        status: 200,
        headers: [],
        body: utf8(
          r.path.endsWith("/2") ? "# Q4 roadmap review\n\n- Ship the beta" : "output"
        ),
      }));
      t.host.api.on("PATCH", conversation, json(patchStatus, {}));
      await t.act("stop");
      await t.settle(1_000);
      expect(t.state().saved).toMatchObject({ archive: "done" });
      return t.host.api.seen("PATCH", conversation).map((r) => r.body);
    };
    expect(await renames()).toEqual([{ title: "Q4 roadmap review" }]);
    expect(await renames({ title: "Design sync" })).toEqual([]);
    expect(await renames({ status: "archived" })).toEqual([]);
    // A title the server refuses still leaves every output saved.
    expect(await renames({}, 409)).toEqual([{ title: "Q4 roadmap review" }]);
  });

  it("keeps waiting for the outputs when a read of the Task fails on the network", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    const conversation = "/v1/comma/groups/group/conversations/task-0";
    t.host.api.on("GET", conversation, offline());
    await t.act("stop");
    await t.settle(1_000);
    expect(t.state().saved).not.toHaveProperty("archive");
    t.host.api.on("GET", conversation, {
      status: "ready_for_review",
      messages: [
        {
          message_id: "result",
          actor_type: "agent",
          content: ["transcript.txt", "transcript.json", "summary.md"].map((ext) => ({
            type: "file",
            file_name: `meeting.${ext}`,
          })),
        },
      ],
    });
    t.host.api.on("GET", `${conversation}/messages/result/attachments/*`, {
      status: 200,
      headers: [],
      body: utf8("output"),
    });
    await t.settle(10_000);
    expect(t.state().saved).toMatchObject({ archive: "done" });
  });

  it("keeps a failed Drive write retryable without claiming the archive", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    const conversation = "/v1/comma/groups/group/conversations/task-0";
    t.host.api.on("GET", conversation, {
      status: "ready_for_review",
      messages: [
        {
          message_id: "result",
          actor_type: "agent",
          content: ["transcript.txt", "transcript.json", "summary.md"].map((ext) => ({
            type: "file",
            file_name: `meeting.${ext}`,
          })),
        },
      ],
    });
    t.host.api.on("GET", `${conversation}/messages/result/attachments/*`, offline());
    await t.act("stop");
    await t.settle(1_000);
    expect(t.state().saved).toMatchObject({ archive: "error" });
    t.host.api.on("GET", `${conversation}/messages/result/attachments/*`, {
      status: 200,
      headers: [],
      body: utf8("output"),
    });
    const retried = t.client.call("meetingRecorder.retryTaskSync", {});
    await t.settle(1_000);
    await retried;
    expect(t.state().saved).toMatchObject({ archive: "done" });
    expect(t.main.seen("write")).toHaveLength(3);
  });

  it("shows a Task that ended without outputs once, then archives them quietly once it attached them", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    const conversation = "/v1/comma/groups/group/conversations/task-0";
    const attach = (attached: boolean) =>
      t.host.api.on("GET", conversation, {
        status: "ready_for_review",
        messages: attached
          ? [
              {
                message_id: "result",
                actor_type: "agent",
                content: ["transcript.txt", "transcript.json", "summary.md"].map(
                  (ext) => ({ type: "file", file_name: `meeting.${ext}` })
                ),
              },
            ]
          : [],
      });
    attach(false);
    t.host.api.on("GET", `${conversation}/messages/result/attachments/*`, {
      status: 200,
      headers: [],
      body: utf8("output"),
    });
    await t.act("stop");
    await t.settle(1_000);
    const shown = t.state().saved;
    expect(shown).toMatchObject({ archive: "missing" });
    expect(t.main.seen("write")).toEqual([]);
    // Kept, so a launch knows it was shown.
    expect(t.journal()[0]).toMatchObject({ archiveFailureShown: true });

    // A later try (a new session, as at launch) with the Task still without outputs: read again, not shown again.
    t.core.observeSession(signedIn("alice"));
    await t.settle(1_000);
    expect(t.host.api.seen("GET", conversation)).toHaveLength(2);
    expect(t.state().saved).toBe(shown);
    // A person's Retry shows it again.
    const retried = t.client.call("meetingRecorder.retryTaskSync", {});
    await t.settle(1_000);
    await retried;
    expect(t.host.api.seen("GET", conversation)).toHaveLength(3);
    expect(t.state().saved).toMatchObject({ archive: "missing" });
    expect(t.state().saved?.receiptId).not.toBe(shown?.receiptId);

    // The person continued the Task and it attached its outputs: the next try saves them without a Retry.
    attach(true);
    t.core.observeSession(signedIn("alice"));
    await t.settle(1_000);
    expect(t.state().saved).toMatchObject({ archive: "done" });
    expect(t.main.seen("write")).toHaveLength(3);
    expect(t.journal()[0]).not.toHaveProperty("archiveFailureShown");
  });
});

async function startManual(t: ReturnType<typeof setup>) {
  const call = t.client.call("meetingRecorder.startManual", {
    generation: t.state().generation,
  });
  await t.time.pass(100);
  return call;
}

async function restartWithActiveManual(
  first: ReturnType<typeof setup>,
  key: string,
  options: { presenceBeforeCapture?: boolean } = {}
) {
  first.core.close();
  const main = new FakeMeetingMain();
  const host = new FakeHost({ storage: first.host.storage });
  host.randomBytes(new Uint8Array(64));
  const again = setup({
    host,
    main,
    initial: [],
    initialCapture: options.presenceBeforeCapture
      ? null
      : { state: { ...capture, status: "recording" }, meetingKey: key },
  });
  for (const [id, task] of first.server.tasks) again.server.tasks.set(id, task);
  if (options.presenceBeforeCapture) {
    await again.settle();
    main.emit({
      kind: "capture",
      meetingKey: key,
      state: { ...capture, status: "recording" },
    });
  }
  await again.settle();
  return again;
}

describe("manual recording start (startManual)", () => {
  it("starts a manual recording when idle, stays alive across presence updates, and finalizes to a Meeting Task without recovery prompt", async () => {
    const t = setup({ initial: [] });
    await t.settle();
    expect(t.state().phase).toBe("idle");
    expect(t.state().meeting).toBeNull();

    const startCall = t.client.call("meetingRecorder.startManual", {
      generation: t.state().generation,
    });
    await t.time.pass(100);
    await startCall;

    const manual = t.state().meeting;
    expect(manual).not.toBeNull();
    expect(manual!.kind).toBe("manual");
    expect(manual!.key).toMatch(/^manual:/);
    expect(t.state().phase).toBe("recording");
    expect(t.main.seen("start")).toHaveLength(1);

    // Presence snapshots with no active meetings must NOT auto-stop a manual recording.
    t.present([]);
    await t.time.pass(10_000);
    expect(t.state().phase).toBe("recording");
    expect(t.main.seen("stop")).toHaveLength(0);

    // Pause, resume, then stop and save.
    await t.act("pause", manual!.key);
    expect(t.state().phase).toBe("paused");
    await t.act("resume", manual!.key);
    expect(t.state().phase).toBe("recording");
    await t.act("stop", manual!.key);
    await t.settle(1_000);

    expect(t.state().phase).toBe("idle");
    expect(t.state().meeting).toBeNull();
    expect(t.state().saved).toMatchObject({
      summary: "queued",
      task: { taskId: "task-0" },
    });
    expect([...t.server.tasks.values()][0]?.meeting.name).toMatch(/^Meeting · /);
    expect(t.main.seen("recover")).toHaveLength(0);

    // Starting a second manual recording never triggers a recovery dialog.
    const startedAgain = t.client.call("meetingRecorder.startManual", {
      generation: t.state().generation,
    });
    await t.time.pass(100);
    await startedAgain;
    expect(t.state().phase).toBe("recording");
    expect(t.main.seen("recover")).toHaveLength(0);
  });

  it("starts the currently detected meeting instead of creating a separate manual session", async () => {
    const t = setup();
    await t.settle();
    expect(t.state().phase).toBe("detected");
    expect(t.state().meeting?.key).toBe(meeting.key);

    const startCall = t.client.call("meetingRecorder.startManual", {
      generation: t.state().generation,
    });
    await t.time.pass(100);
    await startCall;

    expect(t.state().phase).toBe("recording");
    expect(t.state().meeting?.key).toBe(meeting.key);
    expect(t.state().meeting?.kind).toBe("native");
  });

  it("reattaches an active manual recording after a core restart", async () => {
    const t = setup({ initial: [] });
    await t.settle();
    t.main.emit({
      kind: "capture",
      meetingKey: "manual:1700000000000:1",
      state: { ...capture, status: "recording" },
    });
    await t.time.pass(100);
    expect(t.state().phase).toBe("recording");
    expect(t.state().meeting).toMatchObject({
      key: "manual:1700000000000:1",
      kind: "manual",
    });
    // Still does not auto-stop on empty presence.
    t.present([]);
    await t.time.pass(10_000);
    expect(t.state().phase).toBe("recording");
  });

  it("fails cleanly with unavailable when audio capture is unavailable", async () => {
    const t = setup({ initial: [] });
    t.main.emit({
      kind: "capture",
      state: {
        ...capture,
        available: false,
        status: "unavailable",
        reason: "Audio capture requires macOS 14.4+.",
      },
    });
    await t.settle();
    const call = t.client.call("meetingRecorder.startManual", {
      generation: t.state().generation,
    });
    const rejection = call.then(
      () => null,
      (error: unknown) => error
    );
    await t.time.pass(100);
    const error = await rejection;
    expect(error).toBeInstanceOf(Error);
    expect((error as Error).message).toMatch(/macOS 14.4/);
  });

  it("finalizes the original Task when a manual recording adopted after a core restart stops", async () => {
    const first = setup({ initial: [] });
    await first.settle();
    await startManual(first);
    const key = first.state().meeting!.key;
    const again = await restartWithActiveManual(first, key);
    expect(again.state().phase).toBe("recording");
    await again.act("stop", key);
    await again.settle(60_000);
    expect(again.server.commands).toEqual(["task-0 finalize v2"]);
    expect(again.state().saved).toMatchObject({
      summary: "queued",
      task: { taskId: "task-0" },
    });
  });

  it("keeps one Task when a manual recording adopted after a core restart is paused, resumed and stopped (even if presence arrives before capture)", async () => {
    const first = setup({ initial: [] });
    await first.settle();
    await startManual(first);
    const key = first.state().meeting!.key;
    const again = await restartWithActiveManual(first, key, {
      presenceBeforeCapture: true,
    });
    await again.act("pause", key);
    await again.act("resume", key);
    await again.act("stop", key);
    await again.settle(60_000);
    expect([...again.server.tasks.values()].map((t) => t.task_id)).toEqual(["task-0"]);
    expect(again.server.tasks.values().next().value?.meeting.phase).toBe("processing");
  });

  it("does not leave the Task of a failed manual start open when the person starts again", async () => {
    const t = setup({ initial: [] });
    await t.settle();
    t.main.on("start", () => ({
      failure: { kind: "failed", reason: "Recorder window unavailable" },
    }));
    await startManual(t);
    expect(t.state().phase).toBe("error");
    t.main.on("start", () => (t.main.capture = { ...capture, status: "recording" }));
    await startManual(t);
    expect(t.state().phase).toBe("recording");
    await t.act("stop", t.state().meeting!.key);
    t.present([]);
    await t.settle(60_000);
    expect(
      [...t.server.tasks.values()].map((task) => [task.task_id, task.meeting.phase])
    ).toEqual([
      ["task-0", "dismissed"],
      ["task-1", "processing"],
    ]);
  });

  it("settles orphaned manual Tasks after an app restart without an active capture", async () => {
    // 1. Mid-recording crash/quit → discarded on relaunch.
    const recordingRun = setup({ initial: [] });
    await recordingRun.settle();
    await startManual(recordingRun);
    expect(recordingRun.state().phase).toBe("recording");
    recordingRun.core.close();

    const relaunched = setup({
      host: new FakeHost({ storage: recordingRun.host.storage }),
      main: new FakeMeetingMain(),
      initial: [],
    });
    for (const [id, task] of recordingRun.server.tasks)
      relaunched.server.tasks.set(id, task);
    await relaunched.settle();
    expect(relaunched.server.commands).toEqual(["task-0 discard v2"]);
    expect(relaunched.server.tasks.values().next().value?.meeting.phase).toBe(
      "discarded"
    );

    // 2. Failed start followed by quit → dismissed on relaunch.
    const failedRun = setup({ initial: [] });
    await failedRun.settle();
    failedRun.main.on("start", () => ({
      failure: { kind: "failed", reason: "Recorder window unavailable" },
    }));
    await startManual(failedRun);
    expect(failedRun.state().phase).toBe("error");
    failedRun.core.close();

    const relaunchedFailed = setup({
      host: new FakeHost({ storage: failedRun.host.storage }),
      main: new FakeMeetingMain(),
      initial: [],
    });
    for (const [id, task] of failedRun.server.tasks)
      relaunchedFailed.server.tasks.set(id, task);
    await relaunchedFailed.settle();
    expect(relaunchedFailed.server.commands).toEqual(["task-0 dismiss v1"]);
  });

  it("ignores startManual when capture is owned externally, busy, or generation is stale, and cleans up on discard or account switch", async () => {
    const t = setup({ initial: [] });
    await t.settle();

    // External capture (e.g. Composer voiceOwned recording) blocks startManual.
    t.main.emit({ kind: "capture", state: { ...capture, status: "recording" } });
    await t.settle();
    await startManual(t);
    expect(t.state().phase).toBe("idle");
    expect(t.main.seen("start")).toHaveLength(0);
    expect(t.server.commands).toEqual([]);

    // Back to idle, stale generation is a no-op.
    t.main.emit({ kind: "capture", state: { ...capture, status: "idle" } });
    await t.settle();
    const stale = t.client.call("meetingRecorder.startManual", {
      generation: t.state().generation + 99,
    });
    await t.time.pass(100);
    await stale;
    expect(t.state().phase).toBe("idle");
    expect(t.main.seen("start")).toHaveLength(0);

    // Discard transitions cleanly back to idle and allows starting again.
    await startManual(t);
    const firstKey = t.state().meeting!.key;
    expect(t.state().phase).toBe("recording");
    await t.act("discard", firstKey);
    await t.settle();
    expect(t.state().phase).toBe("idle");
    expect(t.state().meeting).toBeNull();
    expect(t.server.commands).toEqual([
      "enter task-0",
      "task-0 recording v1",
      "task-0 discard v2",
    ]);

    // Account switch mid-recording cancels capture and settles Alice's orphaned manual Task on return.
    await startManual(t);
    expect(t.state().phase).toBe("recording");
    t.core.observeSession(signedIn("bob"));
    await t.settle();
    expect(t.state().phase).toBe("idle");
    expect(t.main.seen("cancel")).toHaveLength(2);
    t.core.observeSession(signedIn("alice"));
    await t.settle();
    expect(t.server.commands).toContain("task-1 discard v2");
  });

  it("adopts a live manual recording and preserves its Task when Main replays events before vault sign-in (recording and paused)", async () => {
    const relaunchBeforeSignIn = (
      first: ReturnType<typeof setup>,
      key: string,
      status: "recording" | "paused"
    ) => {
      first.core.close();
      const main = new FakeMeetingMain();
      main.capture = { ...capture, status };
      const host = new FakeHost({ storage: first.host.storage });
      host.randomBytes(new Uint8Array(64));
      const again = setup({
        host,
        main,
        initial: [],
        lateSignIn: true,
        initialCapture: { state: { ...capture, status }, meetingKey: key },
      });
      for (const [id, task] of first.server.tasks) again.server.tasks.set(id, task);
      return again;
    };

    // 1. Recording: capture + presence arrive before sign-in, then a level report and stop.
    const rec = setup({ initial: [] });
    await rec.settle();
    await startManual(rec);
    const recKey = rec.state().meeting!.key;
    const recAgain = relaunchBeforeSignIn(rec, recKey, "recording");
    await recAgain.settle();
    recAgain.core.observeSession(signedIn("alice"));
    await recAgain.settle();
    expect(recAgain.state().phase).toBe("recording");
    expect(recAgain.state().meeting?.key).toBe(recKey);
    recAgain.main.emit({
      kind: "capture",
      meetingKey: recKey,
      state: { ...capture, status: "recording", revision: 2 },
    });
    await recAgain.settle();
    await recAgain.act("stop", recKey);
    await recAgain.settle(60_000);
    expect(
      [...recAgain.server.tasks.values()].map((t) => [t.task_id, t.meeting.phase])
    ).toEqual([["task-0", "processing"]]);

    // 2. Paused: no level reports follow; sign-in alone must adopt and preserve the paused Task.
    const paused = setup({ initial: [] });
    await paused.settle();
    await startManual(paused);
    const pausedKey = paused.state().meeting!.key;
    await paused.act("pause", pausedKey);
    const pausedAgain = relaunchBeforeSignIn(paused, pausedKey, "paused");
    await pausedAgain.settle();
    pausedAgain.core.observeSession(signedIn("alice"));
    await pausedAgain.settle(60_000);
    expect(pausedAgain.state().phase).toBe("paused");
    expect(pausedAgain.state().meeting?.key).toBe(pausedKey);
    expect(
      [...pausedAgain.server.tasks.values()].map((t) => [t.task_id, t.meeting.phase])
    ).toEqual([["task-0", "paused"]]);
    await pausedAgain.act("stop", pausedKey);
    await pausedAgain.settle(60_000);
    expect(
      [...pausedAgain.server.tasks.values()].map((t) => [t.task_id, t.meeting.phase])
    ).toEqual([["task-0", "processing"]]);
  });

  it("discards (rather than 409-dismissing) a recorded Task when retrying or dismissing after a failed stop", async () => {
    const t = setup({ initial: [] });
    await t.settle();
    await startManual(t);
    const firstKey = t.state().meeting!.key;
    t.main.on("stop", () => {
      t.main.capture = { ...capture, status: "idle" };
      t.main.emit({ kind: "capture", state: t.main.capture });
      return { status: "unavailable", reason: "The recording captured no audio." };
    });
    await t.act("stop", firstKey);
    expect(t.state().phase).toBe("error");

    t.main.on("stop", () => {
      t.main.capture = { ...capture, status: "idle" };
      t.main.emit({ kind: "capture", state: t.main.capture });
      return { status: "ready", recording, sourcePath: "/drive/recording/meeting.m4a" };
    });
    await startManual(t);
    expect(t.state().phase).toBe("recording");
    await t.act("stop", t.state().meeting!.key);
    t.present([]);
    await t.settle(60_000);
    t.core.observeSession(signedIn("alice", { generation: 2 }));
    t.present([]);
    await t.settle(60_000);
    expect(t.server.commands.filter((c) => c.includes("rejected"))).toEqual([]);
    expect(
      [...t.server.tasks.values()].map((x) => [x.task_id, x.meeting.phase])
    ).toEqual([
      ["task-0", "discarded"],
      ["task-1", "processing"],
    ]);

    // Dismissing the error banner directly after a failed stop also sends discard instead of 409 dismiss.
    const d = setup({ initial: [] });
    await d.settle();
    await startManual(d);
    const key = d.state().meeting!.key;
    d.main.on("stop", () => {
      d.main.capture = { ...capture, status: "idle" };
      d.main.emit({ kind: "capture", state: d.main.capture });
      return { status: "unavailable", reason: "The recording captured no audio." };
    });
    await d.act("stop", key);
    expect(d.state().phase).toBe("error");
    await d.act("dismiss", key);
    await d.settle();
    expect(d.state().phase).toBe("idle");
    expect(d.server.commands.filter((c) => c.includes("rejected"))).toEqual([]);
    expect(
      [...d.server.tasks.values()].map((x) => [x.task_id, x.meeting.phase])
    ).toEqual([["task-0", "discarded"]]);
  });

  it("settles orphaned manual Tasks on relaunch even when meeting presence detection is unavailable", async () => {
    const run = setup({ initial: [] });
    await run.settle();
    await startManual(run);
    run.core.close();

    const relaunched = setup({
      host: new FakeHost({ storage: run.host.storage }),
      main: new FakeMeetingMain(),
      initial: [],
      available: false,
    });
    for (const [id, task] of run.server.tasks) relaunched.server.tasks.set(id, task);
    await relaunched.settle(60_000);
    expect(relaunched.server.commands).toEqual(["task-0 discard v2"]);
    expect(relaunched.server.tasks.values().next().value?.meeting.phase).toBe(
      "discarded"
    );
  });

  it("does not adopt a previous account's capture during direct account switch (in-flight level report or late start answer)", async () => {
    // 1. In-flight level report arrives before cancel drains.
    const t = setup({ initial: [] });
    await t.settle();
    await startManual(t);
    const key = t.state().meeting!.key;
    const releaseCancel = t.main.hold("cancel");
    t.core.observeSession(signedIn("bob"));
    t.main.emit({
      kind: "capture",
      meetingKey: key,
      state: { ...capture, status: "recording", revision: 5 },
    });
    await t.settle();
    expect(t.state().phase).toBe("idle");
    releaseCancel();
    await t.settle(60_000);
    expect(t.server.commands.filter((c) => c.startsWith("enter"))).toEqual([
      "enter task-0",
    ]);

    // 2. Manual start answers after switching directly to another account.
    const late = setup({ initial: [] });
    await late.settle();
    const releaseStart = late.main.hold("start");
    const call = late.client.call("meetingRecorder.startManual", {
      generation: late.state().generation,
    });
    await late.time.pass(50);
    const lateKey = late.state().meeting!.key;
    late.main.emit({
      kind: "capture",
      meetingKey: lateKey,
      state: { ...capture, status: "recording", revision: 3 },
    });
    await late.settle();
    const releaseLateCancel = late.main.hold("cancel");
    late.core.observeSession(signedIn("bob"));
    await late.settle();
    releaseStart();
    await late.settle();
    await call.catch(() => undefined);
    late.present([]);
    await late.settle();
    expect(late.state().phase).toBe("idle");
    releaseLateCancel();
    await late.settle(60_000);
    expect(late.server.commands.filter((c) => c.startsWith("enter"))).toEqual([
      "enter task-0",
    ]);
  });

  it("keeps the active manual key when stop fails while Main is still capturing", async () => {
    const t = setup({ initial: [] });
    await t.settle();
    await startManual(t);
    const key = t.state().meeting!.key;
    // Simulate a stop failure (e.g. lease/owner mismatch) that leaves capture recording in Main.
    t.main.on("stop", () => ({
      failure: { kind: "failed", reason: "Capture owner mismatch" },
    }));
    await t.act("stop", key);
    expect(t.state().phase).toBe("error");
    // A presence settle before the next level report must not discard the still-live Task.
    t.present([]);
    await t.settle();
    expect(t.server.tasks.values().next().value?.meeting.phase).toBe("recording");
  });

  it("carries occurrenceKey only on accepted card-started manual recordings and guards manualOnly against detected or concurrent starts", async () => {
    // 1. Positive path: card-started manual recording keeps occurrenceKey through starting -> recording, then clears on stop.
    const pos = setup({ initial: [] });
    await pos.settle();
    const releaseStart = pos.main.hold("start");
    const cardStart = pos.client.call("meetingRecorder.startManual", {
      generation: pos.state().generation,
      manualOnly: true,
      occurrenceKey: "occ-b",
    });
    await pos.time.pass(50);
    expect(pos.state().phase).toBe("starting");
    expect(pos.state().occurrenceKey).toBe("occ-b");
    releaseStart();
    await pos.time.pass(100);
    await cardStart;
    expect(pos.state().phase).toBe("recording");
    expect(pos.state().occurrenceKey).toBe("occ-b");
    await pos.act("stop", pos.state().meeting!.key);
    await pos.settle(1_000);
    expect(pos.state().phase).toBe("idle");
    expect(pos.state().occurrenceKey).toBeUndefined();

    // 2. Detected meeting guard: manualOnly refuses to start detected A and does not taint a later independent manual start.
    const det = setup();
    await det.settle();
    expect(det.state().phase).toBe("detected");
    const refused = det.client.call("meetingRecorder.startManual", {
      generation: det.state().generation,
      manualOnly: true,
      occurrenceKey: "occ-b",
    });
    await det.time.pass(100);
    await refused;
    expect(det.state().phase).toBe("detected");
    expect(det.state().occurrenceKey).toBeUndefined();
    expect(det.main.seen("start")).toHaveLength(0);
    await det.act("dismiss", meeting.key);
    await det.settle();
    await startManual(det);
    expect(det.state().phase).toBe("recording");
    expect(det.state().occurrenceKey).toBeUndefined();

    // 3. Concurrent race: independent startManual arrives before card B's startManual; B must not claim ownership.
    const race = setup({ initial: [] });
    await race.settle();
    const holdRace = race.main.hold("start");
    const gen = race.state().generation;
    const extCall = race.client.call("meetingRecorder.startManual", {
      generation: gen,
    });
    await race.time.pass(10);
    const cardCall = race.client.call("meetingRecorder.startManual", {
      generation: gen,
      manualOnly: true,
      occurrenceKey: "occ-b",
    });
    await race.time.pass(50);
    holdRace();
    await race.time.pass(100);
    await Promise.all([extCall, cardCall]);
    expect(race.main.seen("start")).toHaveLength(1);
    expect(race.state().phase).toBe("recording");
    expect(race.state().occurrenceKey).toBeUndefined();
  });
});

describe("a run of the meeting recorder, recorded", () => {
  it("plays again to the same outputs, at the same times", async () => {
    const t = setup();
    await t.settle();
    await t.act("start");
    await t.act("pause");
    await t.act("stop");
    await t.settle(1_000);
    const recorded = t.core.recorder!;
    const again = await replay(recorded, { until: t.time.now() });
    expect(comparable(again.outputs)).toEqual(comparable(recorded.outputs));
  });
});

function audioBytes(size: number): Uint8Array {
  const out = new Uint8Array(size);
  for (let i = 0; i < size; i++) out[i] = (i * 31 + 7) & 0xff;
  return out;
}

describe("meeting recording multipart upload (P1)", () => {
  const UPLOAD_REF = `lfi1_${"a".repeat(43)}`;

  function attachUploadServer(
    host: FakeHost,
    options: {
      partSize?: number;
      failPartOnce?: number;
      failFinalizeWith503Once?: boolean;
      failFinalizeWithMissingUploadOnce?: boolean;
      failFinalizeWith400LegacyServer?: boolean;
      failPartWith400Once?: number;
    } = {}
  ) {
    const partSize = options.partSize ?? 2_000;
    let nextUpload = 1;
    let failedPartOnce = false;
    let failedFinalize503Once = false;
    let missingFinalizeOnce = false;
    let failedPart400Once = false;
    const uploads = new Map<
      string,
      { size: number; parts: Map<number, Uint8Array>; etags: Map<number, string> }
    >();
    const uploadedBlobs = new Map<string, Uint8Array>();
    const log: string[] = [];
    const finalizedFiles: Array<Record<string, unknown>> = [];

    host.api.on("POST", "/v1/comma/groups/group/uploads", (request) => {
      const body = request.body as { size: number };
      const uploadId = `upl-${nextUpload++}`;
      uploads.set(uploadId, { size: body.size, parts: new Map(), etags: new Map() });
      log.push(`begin ${uploadId}`);
      return json(201, { upload_id: uploadId, part_size: partSize });
    });

    host.api.on("PUT", "/v1/comma/groups/group/uploads/*", (request) => {
      const segs = request.path.split("/");
      const uploadId = segs[6]!;
      const partNum = Number(segs[8]!);
      log.push(`part ${uploadId} #${partNum}`);
      if (options.failPartOnce === partNum && !failedPartOnce) {
        failedPartOnce = true;
        return json(503, { error: "unavailable" });
      }
      if (options.failPartWith400Once === partNum && !failedPart400Once) {
        failedPart400Once = true;
        return json(400, { error: "invalid_part" });
      }
      const u = uploads.get(uploadId);
      if (!u) return json(404, { error: "not_found" });
      const bytes =
        request.body instanceof Uint8Array ? request.body : new Uint8Array();
      u.parts.set(partNum, bytes);
      const etag = `etag-${uploadId}-${partNum}`;
      u.etags.set(partNum, etag);
      return json(200, { etag });
    });

    host.api.on("POST", "/v1/comma/groups/group/uploads/*", (request) => {
      const segs = request.path.split("/");
      const uploadId = segs[6]!;
      const body = request.body as { name: string; etags: string[] };
      log.push(`complete ${uploadId}`);
      const u = uploads.get(uploadId);
      if (!u) return json(404, { error: "not_found" });
      const expectedParts = Math.ceil(u.size / partSize);
      if (body.etags.length !== expectedParts) return json(400, { error: "bad_etags" });
      const merged = new Uint8Array(u.size);
      let offset = 0;
      for (let i = 1; i <= expectedParts; i++) {
        if (u.etags.get(i) !== body.etags[i - 1])
          return json(400, { error: "etag_mismatch" });
        const chunk = u.parts.get(i)!;
        merged.set(chunk, offset);
        offset += chunk.byteLength;
      }
      const token = `${uploadId}${"X".repeat(22)}`.slice(0, 22);
      const path = `/uploads/${token}-${body.name}`;
      uploadedBlobs.set(path, merged);
      return json(201, { path, name: body.name, size: u.size });
    });

    const prevTasks = new Map<string, Receipt>();
    host.api.on("POST", `${groups}/*`, (request) => {
      const id = decodeURIComponent(request.path.split("/").at(-1)!);
      const command = request.body as {
        action: string;
        version: number;
        smart_summary?: boolean;
        file?: Record<string, unknown>;
      };
      if (command.action === "finalize" && command.file) {
        finalizedFiles.push(command.file);
        if (options.failFinalizeWith503Once && !failedFinalize503Once) {
          failedFinalize503Once = true;
          return json(503, { error: "unavailable" });
        }
        if (options.failFinalizeWithMissingUploadOnce && !missingFinalizeOnce) {
          missingFinalizeOnce = true;
          return json(404, { error: "task_upload_unavailable" });
        }
        if (options.failFinalizeWith400LegacyServer && "uploadedPath" in command.file) {
          return json(400, { error: "invalid_params" });
        }
      }
      let task = prevTasks.get(id);
      if (!task) {
        task = {
          group_id: "group",
          task_id: "task-0",
          status: "active",
          meeting: {
            occurrence_id: id,
            name: "Standup",
            archive_date: "2026-01-01",
            started_at: 1_767_225_600_000,
            phase: "awaiting_recording",
            version: 0,
          },
        };
      }
      if (command.version <= task.meeting.version) return json(200, task);
      const phase =
        command.action === "finalize"
          ? command.smart_summary
            ? "processing"
            : "saved"
          : (({ dismiss: "dismissed", discard: "discarded" } as Record<string, string>)[
              command.action
            ] ?? command.action);
      const next = {
        ...task,
        status: phase === "dismissed" ? "archived" : task.status,
        meeting: { ...task.meeting, phase, version: command.version },
      };
      prevTasks.set(id, next);
      return json(200, next);
    });

    return { log, uploadedBlobs, finalizedFiles };
  }

  it("uploads recording in parts via GroupFiles and finalizes with uploadedPath without Connector register/markBound", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    const bytes = audioBytes(5_000);
    host.localFiles.set(UPLOAD_REF, bytes);
    const main = new FakeMeetingMain();
    const ops: string[] = [];
    main.on("register", () => {
      ops.push("register");
      return null;
    });
    main.on("markBound", () => {
      ops.push("markBound");
      return null;
    });

    const t = setup({ host, main });
    const up = attachUploadServer(host, { partSize: 2_000 });
    await t.settle();
    await t.act("start");
    await t.act("stop");
    await t.settle(1_000);

    expect(ops).toEqual([]);
    expect(up.log).toEqual([
      "begin upl-1",
      "part upl-1 #1",
      "part upl-1 #2",
      "part upl-1 #3",
      "complete upl-1",
    ]);
    expect(up.finalizedFiles).toHaveLength(1);
    const sentFile = up.finalizedFiles[0]!;
    expect(typeof sentFile.uploadedPath).toBe("string");
    expect(sentFile.localFileRef).toBeUndefined();
    expect(sentFile.size).toBe(5_000);
    expect(up.uploadedBlobs.get(sentFile.uploadedPath as string)).toEqual(bytes);
    expect(t.state().saved).toMatchObject({ summary: "queued" });
  });

  it("resumes mid-upload from persisted journal checkpoint without re-uploading completed parts", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    const bytes = audioBytes(5_000);
    host.localFiles.set(UPLOAD_REF, bytes);

    const t = setup({ host });
    const up = attachUploadServer(host, { partSize: 2_000, failPartOnce: 2 });
    await t.settle();
    await t.act("start");
    await t.act("stop");
    await t.settle(1_000);

    // Part 1 succeeded and was checkpointed before part 2 returned 503.
    expect(t.state().saved).toMatchObject({ summary: "error" });
    const saved = JSON.parse(
      new TextDecoder().decode(host.storage.get(MEETING_JOURNAL_KEY)!)
    ) as Array<{ upload?: { uploadId: string; etags: string[] } }>;
    expect(saved[0]?.upload?.uploadId).toBe("upl-1");
    expect(saved[0]?.upload?.etags).toEqual(["etag-upl-1-1"]);

    // Advance TestClock past the 5 s automatic retry backoff: resumes at part 2.
    await t.settle(6_000);
    expect(t.state().saved).toMatchObject({ summary: "queued" });
    expect(up.log).toEqual([
      "begin upl-1",
      "part upl-1 #1",
      "part upl-1 #2",
      "part upl-1 #2",
      "part upl-1 #3",
      "complete upl-1",
    ]);
    expect(up.uploadedBlobs.get(up.finalizedFiles[0]!.uploadedPath as string)).toEqual(
      bytes
    );
  });

  it("restarts cleanly once when a resumed multipart upload expired (HTTP 404)", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    const bytes = audioBytes(5_000);
    host.localFiles.set(UPLOAD_REF, bytes);

    const t = setup({ host });
    const up = attachUploadServer(host, { partSize: 2_000 });
    let part2Calls = 0;
    host.api.on("PUT", "/v1/comma/groups/group/uploads/upl-1/parts/2", () => {
      part2Calls += 1;
      up.log.push(`part upl-1 #2 (call ${part2Calls})`);
      if (part2Calls === 1) return json(503, { error: "unavailable" });
      return json(404, { error: "not_found" });
    });

    await t.settle();
    await t.act("start");
    await t.act("stop");
    await t.settle(1_000);
    expect(t.state().saved).toMatchObject({ summary: "error" });

    await t.settle(6_000);
    expect(t.state().saved).toMatchObject({ summary: "queued" });
    expect(up.log).toContain("begin upl-2");
    expect(up.log).toContain("complete upl-2");
    expect(up.uploadedBlobs.get(up.finalizedFiles[0]!.uploadedPath as string)).toEqual(
      bytes
    );
  });

  it("reuses persisted uploadedPath when finalize fails transiently without re-uploading", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    const bytes = audioBytes(5_000);
    host.localFiles.set(UPLOAD_REF, bytes);

    const t = setup({ host });
    const up = attachUploadServer(host, {
      partSize: 2_500,
      failFinalizeWith503Once: true,
    });
    await t.settle();
    await t.act("start");
    await t.act("stop");
    await t.settle(1_000);
    expect(t.state().saved).toMatchObject({ summary: "error" });

    await t.settle(6_000);
    expect(t.state().saved).toMatchObject({ summary: "queued" });
    expect(up.finalizedFiles).toHaveLength(2);
    expect(up.finalizedFiles[0]!.uploadedPath).toBe(up.finalizedFiles[1]!.uploadedPath);
    expect(up.log).toEqual([
      "begin upl-1",
      "part upl-1 #1",
      "part upl-1 #2",
      "complete upl-1",
    ]);
  });

  it("re-uploads once cleanly when finalize returns 404 task_upload_unavailable", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    const bytes = audioBytes(5_000);
    host.localFiles.set(UPLOAD_REF, bytes);

    const t = setup({ host });
    const up = attachUploadServer(host, {
      partSize: 2_500,
      failFinalizeWithMissingUploadOnce: true,
    });
    await t.settle();
    await t.act("start");
    await t.act("stop");
    await t.settle(1_000);

    expect(t.state().saved).toMatchObject({ summary: "queued" });
    expect(up.finalizedFiles).toHaveLength(2);
    expect(up.finalizedFiles[0]!.uploadedPath).not.toBe(
      up.finalizedFiles[1]!.uploadedPath
    );
    expect(up.log).toEqual([
      "begin upl-1",
      "part upl-1 #1",
      "part upl-1 #2",
      "complete upl-1",
      "begin upl-2",
      "part upl-2 #1",
      "part upl-2 #2",
      "complete upl-2",
    ]);
  });

  it("fails non-retryably when local snapshot slice is shorter than expected", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    host.localFiles.set(UPLOAD_REF, audioBytes(1_000));

    const t = setup({ host });
    const up = attachUploadServer(host, { partSize: 2_000 });
    await t.settle();
    await t.act("start");
    await t.act("stop");
    await t.settle(1_000);

    expect(t.state().saved).toMatchObject({ summary: "error" });
    expect(t.state().saved?.summaryError).toContain("Meeting submission (upload)");
    expect(up.finalizedFiles).toHaveLength(0);
    const countBefore = up.log.length;
    await t.settle(30_000);
    expect(up.log.length).toBe(countBefore);
  });
  it("falls back once to legacy localFileRef when an older server rejects uploadedPath with 400", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    host.localFiles.set(UPLOAD_REF, audioBytes(5_000));

    const t = setup({ host });
    const up = attachUploadServer(host, {
      partSize: 2_500,
      failFinalizeWith400LegacyServer: true,
    });
    await t.settle();
    await t.act("start");
    await t.act("stop");
    await t.settle(1_000);

    expect(t.state().saved).toMatchObject({ summary: "queued" });
    expect(up.finalizedFiles).toHaveLength(2);
    expect(up.finalizedFiles[0]).toHaveProperty("uploadedPath");
    expect(up.finalizedFiles[1]).toMatchObject({ localFileRef: UPLOAD_REF });
  });

  it("discards a resumed upload session and restarts once when a resumed part returns 400", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    const bytes = audioBytes(5_000);
    host.localFiles.set(UPLOAD_REF, bytes);

    const t = setup({ host });
    const up = attachUploadServer(host, {
      partSize: 2_000,
      failPartOnce: 2,
      failPartWith400Once: 2,
    });
    await t.settle();
    await t.act("start");
    await t.act("stop");
    await t.settle(1_000);
    expect(t.state().saved).toMatchObject({ summary: "error" });

    // Retry resumes upl-1 at part 2, hits 400 invalid_part, resets upload, and completes upl-2 cleanly.
    await t.settle(6_000);
    expect(t.state().saved).toMatchObject({ summary: "queued" });
    expect(up.log).toEqual([
      "begin upl-1",
      "part upl-1 #1",
      "part upl-1 #2",
      "part upl-1 #2",
      "begin upl-2",
      "part upl-2 #1",
      "part upl-2 #2",
      "part upl-2 #3",
      "complete upl-2",
    ]);
  });

  it("re-snapshots once from sourcePath when a persisted draft snapshot expired before upload", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    const bytes = audioBytes(4_000);
    const freshRef = "lf_ref_fresh_snapshot";
    host.localFiles.set(freshRef, bytes);

    let snapshotCalls = 0;
    const main = new FakeMeetingMain();
    main.on("snapshot", () => {
      snapshotCalls += 1;
      return {
        localFileRef: snapshotCalls === 1 ? "lf_ref_expired_snapshot" : freshRef,
        name: "recording.m4a",
        mediaType: "audio/mp4",
        size: bytes.byteLength,
      };
    });
    const t = setup({ host, main });
    const up = attachUploadServer(host, { partSize: 2_000 });
    await t.settle();
    await t.act("start");
    await t.act("stop");
    await t.settle(1_000);

    expect(snapshotCalls).toBe(2);
    expect(t.state().saved).toMatchObject({ summary: "queued" });
    expect(up.finalizedFiles).toHaveLength(1);
    expect(up.finalizedFiles[0]).toMatchObject({ size: 4_000 });
  });

  it("exposes failed upload progress in pendingSyncs and removes it on discardPendingSync", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    const bytes = audioBytes(6_000);
    host.localFiles.set(UPLOAD_REF, bytes);
    const t = setup({ host });
    attachUploadServer(host, { partSize: 2_000, failPartOnce: 2 });
    // Also fail all retries of part 2 by overriding after first failure:
    host.api.on("PUT", "/v1/comma/groups/group/uploads/*/parts/2", () =>
      json(500, { error: "internal" })
    );
    await t.settle();
    await t.act("start");
    await t.act("stop");
    await t.settle(1_000);

    const pending = t.state().pendingSyncs ?? [];
    expect(pending).toHaveLength(1);
    expect(pending[0]).toMatchObject({
      status: "error",
      uploadProgress: { uploadedParts: 1, totalParts: 3 },
    });

    const discard = t.client.call("meetingRecorder.discardPendingSync", {
      occurrenceId: pending[0]!.occurrenceId,
    });
    await t.settle(100);
    await discard;
    expect(t.state().pendingSyncs).toBeUndefined();
  });

  it("routes desktop meeting Tasks and multipart uploads to the active Team Workspace, never /v1/comma/me/bootstrap", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    const bytes = audioBytes(5_000);
    host.localFiles.set(UPLOAD_REF, bytes);

    const personalWs = {
      id: "ws-personal",
      group_id: "grp-personal",
      name: "Personal",
      kind: "standard",
    };
    const teamWs = {
      id: "ws-team",
      group_id: "grp-team",
      name: "Acme",
      kind: "team",
      org_id: "org-1",
    };

    const t = setup({ host, initial: [] });
    host.api.on("GET", "/v1/comma/workspaces", { data: [personalWs, teamWs] });
    // Personal workspace has $0 credits and would 402 if wrongly hit.
    host.api.on("POST", "/v1/comma/groups/grp-personal/meeting-tasks", () =>
      json(402, { error: "billing_unavailable", reason: "insufficient_credits" })
    );
    host.api.on("POST", "/v1/comma/groups/grp-personal/uploads", () =>
      json(402, { error: "billing_unavailable", reason: "insufficient_credits" })
    );

    const teamTasks = new Map<string, Receipt>();
    const finalized: unknown[] = [];
    host.api.on("POST", "/v1/comma/groups/grp-team/meeting-tasks", (request) => {
      const entry = request.body as Receipt["meeting"];
      const task: Receipt = {
        group_id: "grp-team",
        task_id: `team-task-${teamTasks.size}`,
        status: "active",
        meeting: { ...entry, phase: "awaiting_recording", version: 0 },
      };
      teamTasks.set(entry.occurrence_id, task);
      return json(200, task);
    });
    host.api.on("POST", "/v1/comma/groups/grp-team/meeting-tasks/*", (request) => {
      const id = decodeURIComponent(request.path.split("/").at(-1)!);
      const task = teamTasks.get(id)!;
      const command = request.body as {
        action: string;
        version: number;
        smart_summary?: boolean;
        file?: unknown;
      };
      if (command.action === "finalize") finalized.push(command.file);
      const next: Receipt = {
        ...task,
        meeting: {
          ...task.meeting,
          phase:
            command.action === "finalize"
              ? command.smart_summary
                ? "processing"
                : "saved"
              : command.action,
          version: command.version,
        },
      };
      teamTasks.set(id, next);
      return json(200, next);
    });
    host.api.on("POST", "/v1/comma/groups/grp-team/uploads", () =>
      json(201, { upload_id: "up_team_1", part_size: 4_000 })
    );
    host.api.on("PUT", "/v1/comma/groups/grp-team/uploads/up_team_1/parts/*", () =>
      json(200, { etag: '"etag-1"' })
    );
    host.api.on("POST", "/v1/comma/groups/grp-team/uploads/up_team_1/complete", () =>
      json(201, {
        path: "/uploads/ABCDEFGHIJKLMNOPQRSTUV-recording.m4a",
        name: "recording.m4a",
        size: bytes.byteLength,
      })
    );

    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle(100);
    await t.client.call("workspace.select", { workspace: "ws-team" });
    await t.settle(100);

    t.present([meeting]);
    await t.settle(100);
    await t.act("start");
    // Switching to personal workspace mid-recording must keep the meeting bound to Team Workspace.
    await t.client.call("workspace.select", { workspace: "ws-personal" });
    await t.settle(100);
    await t.act("stop");
    await t.settle(500);

    expect(t.state().saved).toMatchObject({
      summary: "queued",
      task: { workspaceId: "ws-team", groupId: "grp-team", taskId: "team-task-0" },
    });
    expect(finalized).toHaveLength(1);
    expect(host.api.seen("POST", "/v1/comma/me/bootstrap")).toHaveLength(0);
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-personal/meeting-tasks")
    ).toHaveLength(0);
    expect(host.api.seen("POST", "/v1/comma/groups/grp-personal/uploads")).toHaveLength(
      0
    );
    expect(host.api.seen("POST", "/v1/comma/groups/grp-team/uploads")).toHaveLength(1);
    expect(t.main.seen("start").at(-1)).toMatchObject({
      localStorageWorkspaceId: "ws-team",
    });
  });

  it("rebinds an unrecorded detected meeting to the active workspace when Start is clicked after switching", async () => {
    const host = new FakeHost();
    const bytes = audioBytes(5_000);
    host.uploadsLocalFiles = true;
    host.localFiles.set(UPLOAD_REF, bytes);

    const personalWs = {
      id: "ws-personal",
      group_id: "grp-personal",
      name: "Personal",
      kind: "standard",
    };
    const teamWs = {
      id: "ws-team",
      group_id: "grp-team",
      name: "Acme",
      kind: "team",
      org_id: "org-1",
    };

    const t = setup({ host, initial: [] });
    host.api.on("GET", "/v1/comma/workspaces", { data: [personalWs, teamWs] });
    const personalTasks = new Map<string, Receipt>();
    const personalActions: string[] = [];
    host.api.on("POST", "/v1/comma/groups/grp-personal/meeting-tasks", (request) => {
      const entry = request.body as Receipt["meeting"];
      const task: Receipt = {
        group_id: "grp-personal",
        task_id: `personal-task-${personalTasks.size}`,
        status: "active",
        meeting: { ...entry, phase: "awaiting_recording", version: 0 },
      };
      personalTasks.set(entry.occurrence_id, task);
      return json(200, task);
    });
    host.api.on("POST", "/v1/comma/groups/grp-personal/meeting-tasks/*", (request) => {
      const id = decodeURIComponent(request.path.split("/").at(-1)!);
      const command = request.body as { action: string; version: number };
      const task = personalTasks.get(id)!;
      personalActions.push(command.action);
      const next: Receipt = {
        ...task,
        status: command.action === "dismiss" ? "archived" : task.status,
        meeting: {
          ...task.meeting,
          phase: command.action === "dismiss" ? "dismissed" : command.action,
          version: command.version,
        },
      };
      personalTasks.set(id, next);
      return json(200, next);
    });

    const teamTasks = new Map<string, Receipt>();
    host.api.on("POST", "/v1/comma/groups/grp-team/meeting-tasks", (request) => {
      const entry = request.body as Receipt["meeting"];
      const task: Receipt = {
        group_id: "grp-team",
        task_id: `team-task-${teamTasks.size}`,
        status: "active",
        meeting: { ...entry, phase: "awaiting_recording", version: 0 },
      };
      teamTasks.set(entry.occurrence_id, task);
      return json(200, task);
    });
    host.api.on("POST", "/v1/comma/groups/grp-team/meeting-tasks/*", (request) => {
      const id = decodeURIComponent(request.path.split("/").at(-1)!);
      const command = request.body as {
        action: string;
        version: number;
        smart_summary?: boolean;
      };
      const task = teamTasks.get(id)!;
      const next: Receipt = {
        ...task,
        meeting: {
          ...task.meeting,
          phase:
            command.action === "finalize"
              ? command.smart_summary
                ? "processing"
                : "saved"
              : command.action,
          version: command.version,
        },
      };
      teamTasks.set(id, next);
      return json(200, next);
    });
    host.api.on("POST", "/v1/comma/groups/grp-team/uploads", () =>
      json(201, { upload_id: "up_rebind_1", part_size: 4_000 })
    );
    host.api.on("PUT", "/v1/comma/groups/grp-team/uploads/up_rebind_1/parts/*", () =>
      json(200, { etag: '"etag-1"' })
    );
    host.api.on("POST", "/v1/comma/groups/grp-team/uploads/up_rebind_1/complete", () =>
      json(201, {
        path: "/uploads/ABCDEFGHIJKLMNOPQRSTUV-recording.m4a",
        name: "recording.m4a",
        size: bytes.byteLength,
      })
    );

    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle(100);

    // Meeting is detected while Personal Workspace is active.
    t.present([meeting]);
    await t.settle(100);
    expect(personalTasks.size).toBe(1);

    // User switches to Team Workspace before clicking Start recording.
    await t.client.call("workspace.select", { workspace: "ws-team" });
    await t.settle(100);

    await t.act("start");
    await t.settle(200);
    expect(personalActions).toEqual(["dismiss"]);
    expect(teamTasks.size).toBe(1);
    expect(t.main.seen("start").at(-1)).toMatchObject({
      localStorageWorkspaceId: "ws-team",
    });

    await t.act("stop");
    await t.settle(500);
    expect(t.state().saved).toMatchObject({
      summary: "queued",
      task: { workspaceId: "ws-team", groupId: "grp-team", taskId: "team-task-0" },
    });
    expect(host.api.seen("POST", "/v1/comma/groups/grp-personal/uploads")).toHaveLength(
      0
    );
    expect(host.api.seen("POST", "/v1/comma/groups/grp-team/uploads")).toHaveLength(1);
  });

  it("omits localStorageWorkspaceId for personal standard workspaces", async () => {
    const host = new FakeHost();
    const t = setup({ host, initial: [] });
    host.api.on("GET", "/v1/comma/workspaces", {
      data: [
        { id: "ws-personal", group_id: "group", name: "Personal", kind: "standard" },
      ],
    });
    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle(100);
    t.present([meeting]);
    await t.settle(100);
    await t.act("start");
    await t.settle(100);
    expect(t.main.seen("start").at(-1)?.localStorageWorkspaceId).toBeUndefined();
  });

  it("fails closed without falling back to personal workspace when the active Team Workspace is lost", async () => {
    const host = new FakeHost();
    const personalWs = {
      id: "ws-personal",
      group_id: "grp-personal",
      name: "Personal",
      kind: "standard",
    };
    const teamWs = {
      id: "ws-team",
      group_id: "grp-team",
      name: "Acme",
      kind: "team",
      org_id: "org-1",
    };

    const t = setup({ host, initial: [] });
    let list = [personalWs, teamWs];
    host.api.on("GET", "/v1/comma/workspaces", () => json(200, { data: list }));

    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle(100);
    await t.client.call("workspace.select", { workspace: "ws-team" });
    await t.settle(100);

    // Team Workspace disappears from the list -> lostWorkspace is recorded.
    list = [personalWs];
    await t.client.call("workspace.refresh", {});
    await t.settle(100);

    t.present([meeting]);
    await t.settle(100);

    expect(t.state().taskSync).toMatchObject({
      status: "error",
      error: messages.workspace_lost_title({}, { locale: "en" }),
    });
    expect(host.api.seen("POST", "/v1/comma/me/bootstrap")).toHaveLength(0);
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-personal/meeting-tasks")
    ).toHaveLength(0);
  });

  it("shows team member cap and org pool exhaustion copy on 402 instead of personal Add credits copy", async () => {
    const host = new FakeHost();
    const t = setup({ host, initial: [] });
    await t.settle();

    host.api.on("POST", groups, () =>
      json(402, {
        error: "billing_unavailable",
        reason: "insufficient_credits",
        exhaustion_scope: "team_member_cap",
      })
    );
    t.present([meeting]);
    await t.settle();
    expect(t.state().taskSync).toMatchObject({
      status: "error",
      error: messages.billing_team_member_cap_detail({}, { locale: "en" }),
    });

    const host2 = new FakeHost();
    const t2 = setup({ host: host2, initial: [] });
    await t2.settle();
    host2.api.on("POST", groups, () =>
      json(402, {
        error: "billing_unavailable",
        reason: "insufficient_credits",
        exhaustion_scope: "team_pool_exhausted",
      })
    );
    t2.present([meeting]);
    await t2.settle();
    expect(t2.state().taskSync).toMatchObject({
      status: "error",
      error: messages.billing_team_pool_exhausted_detail({}, { locale: "en" }),
    });
  });

  it("falls back to /v1/comma/me/bootstrap only when the account has no workspaces yet", async () => {
    const host = new FakeHost();
    const t = setup({ host, initial: [] });
    host.api.on("GET", "/v1/comma/workspaces", { data: [] });
    await t.settle();
    t.present([meeting]);
    await t.settle();
    expect(host.api.seen("POST", "/v1/comma/me/bootstrap")).toHaveLength(1);
    expect(t.state().taskSync?.task?.taskId).toBe("task-0");
  });

  it("exposes workspace metadata, retries only the chosen item, and explicitly rebinds a personal 402 entry to the active team workspace", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    const sampleBytes = new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8]);
    host.localFiles.set("ref-1", sampleBytes);
    host.localFiles.set("ref-2", sampleBytes);

    const personalWs = {
      id: "ws-personal",
      group_id: "grp-personal",
      name: "Personal",
      kind: "standard",
    };
    const teamWs = {
      id: "ws-team",
      group_id: "grp-team",
      name: "Acme",
      kind: "team",
      org_id: "org-1",
      org_name: "Acme Team",
    };

    const seedJournal = [
      {
        account: "https://api.comma.test:alice",
        key: "manual:stuck-1",
        app: "Manual",
        version: 1,
        action: "finalize",
        outputs: [],
        workspace: { id: "ws-personal", group_id: "grp-personal" },
        entry: {
          occurrence_id: "occ-stuck-1",
          name: "Stuck Personal 1",
          started_at: Date.UTC(2026, 0, 1, 9, 0),
          archive_date: "2026-01-01",
        },
        receipt: {
          group_id: "grp-personal",
          task_id: "task-old-1",
          status: "active",
          meeting: {
            occurrence_id: "occ-stuck-1",
            name: "Stuck Personal 1",
            archive_date: "2026-01-01",
            started_at: Date.UTC(2026, 0, 1, 9, 0),
            phase: "awaiting_recording",
            version: 0,
          },
        },
        file: {
          localFileRef: "ref-1",
          name: "stuck-1.m4a",
          mediaType: "audio/mp4",
          size: sampleBytes.byteLength,
          snapshotPath: "/tmp/stuck-1.m4a",
        },
        final: {
          recordingId: "rec-1",
          sourcePath: "/tmp/stuck-1.m4a",
          smartSummary: true,
          recording: {
            ...recording,
            driveFile: {
              space: "drive-personal",
              path: "recording/2026-01-01/stuck-1.m4a",
            },
          },
        },
      },
      {
        account: "https://api.comma.test:alice",
        key: "manual:stuck-2",
        app: "Manual",
        version: 1,
        action: "finalize",
        outputs: [],
        workspace: { id: "ws-personal", group_id: "grp-personal" },
        entry: {
          occurrence_id: "occ-stuck-2",
          name: "Stuck Personal 2",
          started_at: Date.UTC(2026, 0, 1, 8, 0),
          archive_date: "2026-01-01",
        },
        file: {
          localFileRef: "ref-2",
          name: "stuck-2.m4a",
          mediaType: "audio/mp4",
          size: sampleBytes.byteLength,
          snapshotPath: "/tmp/stuck-2.m4a",
        },
        final: {
          recordingId: "rec-2",
          sourcePath: "/tmp/stuck-2.m4a",
          smartSummary: true,
          recording: {
            ...recording,
            driveFile: {
              space: "drive-personal",
              path: "recording/2026-01-01/stuck-2.m4a",
            },
          },
        },
      },
    ];
    host.storage.set(MEETING_JOURNAL_KEY, utf8(JSON.stringify(seedJournal)));

    const t = setup({ host, initial: [], lateSignIn: true });
    host.api.on("GET", "/v1/comma/workspaces", {
      data: [personalWs, teamWs],
    });
    host.api.on("POST", "/v1/comma/groups/grp-personal/meeting-tasks", () =>
      json(402, { error: "billing_unavailable", reason: "insufficient_credits" })
    );
    host.api.on("POST", "/v1/comma/groups/grp-personal/uploads", () =>
      json(402, { error: "billing_unavailable", reason: "insufficient_credits" })
    );
    const oldDismissals: unknown[] = [];
    host.api.on(
      "POST",
      "/v1/comma/groups/grp-personal/meeting-tasks/occ-stuck-1",
      (req) => {
        oldDismissals.push(req.body);
        return json(200, {
          group_id: "grp-personal",
          task_id: "task-old-1",
          status: "archived",
          meeting: {
            occurrence_id: "occ-stuck-1",
            name: "Stuck Personal 1",
            archive_date: "2026-01-01",
            started_at: Date.UTC(2026, 0, 1, 9, 0),
            phase: "dismissed",
            version: 1,
          },
        });
      }
    );

    const teamTasks: Record<string, Receipt> = {};
    host.api.on("POST", "/v1/comma/groups/grp-team/meeting-tasks", (req) => {
      const body = req.body as Receipt["meeting"];
      const receipt: Receipt = {
        group_id: "grp-team",
        task_id: "task-team-1",
        status: "active",
        meeting: { ...body, phase: "awaiting_recording", version: 0 },
      };
      teamTasks[body.occurrence_id] = receipt;
      return json(200, receipt);
    });
    host.api.on("POST", "/v1/comma/groups/grp-team/uploads", () =>
      json(200, {
        upload_id: "up-team-1",
        part_size: 5_242_880,
        expires_at: "2026-01-02T00:00:00Z",
      })
    );
    host.api.on("PUT", "/v1/comma/groups/grp-team/uploads/up-team-1/parts/1", () =>
      json(200, { etag: "etag-1" })
    );
    host.api.on("POST", "/v1/comma/groups/grp-team/uploads/up-team-1/complete", () =>
      json(200, {
        path: "/uploads/team-stuck-1.m4a",
        name: "stuck-1.m4a",
        size: sampleBytes.byteLength,
      })
    );
    const teamFinalizes: unknown[] = [];
    host.api.on("POST", "/v1/comma/groups/grp-team/meeting-tasks/*", (req) => {
      const occId = decodeURIComponent(req.path.split("/").at(-1)!);
      teamFinalizes.push({ occId, body: req.body });
      const prev = teamTasks[occId]!;
      return json(200, {
        ...prev,
        meeting: { ...prev.meeting, phase: "saved", version: 1 },
      });
    });

    await t.settle(10);
    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle(10);
    t.core.observeSession(signedIn("alice"));
    await t.settle(100);
    const selectTeam = t.client.call("workspace.select", {
      workspace: "ws-team",
    });
    await t.settle(100);
    await selectTeam;

    // Startup auto-retry must NOT silently rebind across workspaces.
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-team/meeting-tasks")
    ).toHaveLength(0);
    const pendingBefore = t.state().pendingSyncs ?? [];
    expect(pendingBefore).toHaveLength(2);
    expect(pendingBefore[0]).toMatchObject({
      occurrenceId: "occ-stuck-1",
      status: "error",
      workspaceId: "ws-personal",
      workspaceName: "Personal",
    });

    // Per-item retry without rebindToActive retries ONLY occ-stuck-1 in grp-personal.
    const personalUploadsBefore = host.api.seen(
      "POST",
      "/v1/comma/groups/grp-personal/uploads"
    ).length;
    const personalTasksBefore = host.api.seen(
      "POST",
      "/v1/comma/groups/grp-personal/meeting-tasks"
    ).length;
    const retryOnly1 = t.client.call("meetingRecorder.retryTaskSync", {
      occurrenceId: "occ-stuck-1",
    });
    await t.settle(100);
    await retryOnly1;
    expect(host.api.seen("POST", "/v1/comma/groups/grp-personal/uploads").length).toBe(
      personalUploadsBefore + 1
    );
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-personal/meeting-tasks").length
    ).toBe(personalTasksBefore);
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-team/meeting-tasks")
    ).toHaveLength(0);

    // Bulk rebindToActive without occurrenceId must NOT rebind entries across workspaces.
    const bulkRebind = t.client.call("meetingRecorder.retryTaskSync", {
      rebindToActive: true,
    });
    await t.settle(100);
    await bulkRebind;
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-team/meeting-tasks")
    ).toHaveLength(0);

    // Explicit rebindToActive with occurrenceId moves ONLY occ-stuck-1 to ws-team with a fresh
    // occurrence_id, preserves the real audio driveFile pointer, and dismisses the old personal Task.
    const rebind1 = t.client.call("meetingRecorder.retryTaskSync", {
      occurrenceId: "occ-stuck-1",
      rebindToActive: true,
    });
    await t.settle(150);
    await rebind1;

    expect(oldDismissals).toEqual([{ action: "dismiss", version: 1 }]);
    expect(teamFinalizes).toHaveLength(1);
    const finalized = teamFinalizes[0] as {
      occId: string;
      body: { recording: { driveFile: { space: string } } };
    };
    expect(finalized.occId).not.toBe("occ-stuck-1");
    expect(finalized.body.recording.driveFile.space).toBe("drive-personal");

    // occ-stuck-2 remains untouched in personal workspace.
    const pendingAfter = t.state().pendingSyncs ?? [];
    expect(pendingAfter).toHaveLength(1);
    expect(pendingAfter[0]?.occurrenceId).toBe("occ-stuck-2");
    expect(pendingAfter[0]?.workspaceId).toBe("ws-personal");
  });

  it("binds a new recording to the target Team Workspace even while workspace.select is still preloading", async () => {
    const host = new FakeHost();
    const personalWs = {
      id: "ws-personal",
      group_id: "grp-personal",
      name: "Personal",
      kind: "standard",
    };
    const teamWs = {
      id: "ws-team",
      group_id: "grp-team",
      name: "Acme",
      kind: "team",
      org_id: "org-1",
    };

    const t = setup({ host, initial: [] });
    host.api.on("GET", "/v1/comma/workspaces", { data: [personalWs, teamWs] });
    // Keep team tasks list pending so workspace.select stays in #switching preload window (<1500ms).
    host.api.on(
      "GET",
      "/v1/comma/groups/grp-team/tasks*",
      () => new Promise(() => undefined)
    );
    host.api.on("POST", "/v1/comma/groups/grp-team/meeting-tasks", (req) => {
      const body = req.body as Receipt["meeting"];
      return json(200, {
        group_id: "grp-team",
        task_id: "task-team-preload",
        status: "active",
        meeting: { ...body, phase: "awaiting_recording", version: 0 },
      });
    });

    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    t.client.subscribe(
      { topic: "tasks", workspace: "" },
      () => undefined,
      () => undefined
    );
    await t.settle(100);

    // Initiate switch to ws-team without waiting the 1500ms SWITCH_PREPARE_MS preload timeout.
    await t.client.call("workspace.select", { workspace: "ws-team" });
    await t.client.call("meetingRecorder.startManual", {
      generation: t.state().generation,
    });
    await t.settle(100);

    expect(t.main.seen("start").at(-1)?.localStorageWorkspaceId).toBe("ws-team");
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-personal/meeting-tasks")
    ).toHaveLength(0);
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-team/meeting-tasks")
    ).toHaveLength(1);
  });

  it("never resumes a prior unfinalized meeting from another workspace and preserves declined recorded priors", async () => {
    const host = new FakeHost();
    const personalWs = {
      id: "ws-personal",
      group_id: "grp-personal",
      name: "Personal",
      kind: "standard",
    };
    const teamWs = {
      id: "ws-team",
      group_id: "grp-team",
      name: "Acme",
      kind: "team",
      org_id: "org-1",
    };
    const journal = [
      {
        account: "https://api.comma.test:alice",
        key: "meet:personal-prior",
        app: meeting.name,
        version: 1,
        action: "recording",
        outputs: [],
        workspace: { id: "ws-personal", group_id: "grp-personal" },
        entry: {
          occurrence_id: "occ-personal-prior",
          name: "Personal Prior",
          started_at: Date.UTC(2026, 0, 1, 8, 0),
          archive_date: "2026-01-01",
        },
        receipt: {
          group_id: "grp-personal",
          task_id: "task-personal-prior",
          status: "active",
          meeting: {
            occurrence_id: "occ-personal-prior",
            name: "Personal Prior",
            archive_date: "2026-01-01",
            started_at: Date.UTC(2026, 0, 1, 8, 0),
            phase: "recording",
            version: 1,
          },
        },
      },
      {
        account: "https://api.comma.test:alice",
        key: "meet:team-prior",
        app: meeting.name,
        version: 1,
        action: "recording",
        outputs: [],
        workspace: { id: "ws-team", group_id: "grp-team" },
        entry: {
          occurrence_id: "occ-team-prior",
          name: "Team Prior",
          started_at: Date.UTC(2026, 0, 1, 8, 30),
          archive_date: "2026-01-01",
        },
        receipt: {
          group_id: "grp-team",
          task_id: "task-team-prior",
          status: "active",
          meeting: {
            occurrence_id: "occ-team-prior",
            name: "Team Prior",
            archive_date: "2026-01-01",
            started_at: Date.UTC(2026, 0, 1, 8, 30),
            phase: "recording",
            version: 1,
          },
        },
      },
    ];
    host.storage.set(MEETING_JOURNAL_KEY, utf8(JSON.stringify(journal)));

    const t = setup({ host, initial: [] });
    t.main.on("recover", () => "new");
    host.api.on("GET", "/v1/comma/workspaces", {
      data: [personalWs, teamWs],
    });
    host.api.on("POST", "/v1/comma/groups/grp-team/meeting-tasks", (req) => {
      const body = req.body as Receipt["meeting"];
      return json(200, {
        group_id: "grp-team",
        task_id: "task-team-new",
        status: "active",
        meeting: { ...body, phase: "awaiting_recording", version: 0 },
      });
    });

    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle(100);
    await t.client.call("workspace.select", { workspace: "ws-team" });
    await t.settle(100);

    // Presence detects a new meeting while in ws-team:
    // - must only prompt about the same-workspace team prior (never personal prior),
    // - declining ("new") must NOT auto-discard an already-recorded server Task without confirmation.
    t.present([meeting]);
    await t.settle(100);

    expect(t.main.seen("recover")).toHaveLength(1);
    expect(
      host.api.seen(
        "POST",
        "/v1/comma/groups/grp-personal/meeting-tasks/occ-personal-prior"
      )
    ).toHaveLength(0);
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-team/meeting-tasks/occ-team-prior")
    ).toHaveLength(0);
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-team/meeting-tasks")
    ).toHaveLength(1);
    expect(t.state().taskSync?.task?.workspaceId).toBe("ws-team");
  });

  it("keeps provisioning Team recordings locked to local:team and never hijacks them to personal after switching", async () => {
    const host = new FakeHost();
    const personalWs = {
      id: "ws-personal",
      group_id: "grp-personal",
      name: "Personal",
      kind: "standard",
    };
    const provisioningTeam = {
      id: "ws-team-prov",
      group_id: "grp-team-prov",
      name: "Acme Prov",
      kind: "team",
      org_id: "org-1",
      status: "provisioning",
    };

    const t = setup({ host, initial: [] });
    host.api.on("GET", "/v1/comma/workspaces", {
      data: [personalWs, provisioningTeam],
    });
    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle(100);
    await t.client.call("workspace.select", { workspace: "ws-team-prov" });
    await t.settle(100);

    await t.client.call("meetingRecorder.startManual", {
      generation: t.state().generation,
    });
    await t.settle(100);
    expect(t.main.seen("start").at(-1)?.localStorageWorkspaceId).toBe("ws-team-prov");

    // Switch back to personal and retry: the recording must stay bound to ws-team-prov, never grp-personal.
    await t.client.call("workspace.select", { workspace: "ws-personal" });
    await t.settle(100);
    await t.client.call("meetingRecorder.retryTaskSync", {});
    await t.settle(100);

    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-personal/meeting-tasks")
    ).toHaveLength(0);
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-team-prov/meeting-tasks")
    ).toHaveLength(0);
  });

  it("fails closed on cold start for lost or team workspaces while keeping personal standard on Drive", () => {
    const unloadedWorkspaces = {
      list: () => null,
      lostTarget: () => null,
      targetForAccount: () => null,
    } as unknown as Parameters<typeof localStorageWorkspaceIdFor>[0];

    const cases: Array<{
      meta: Record<string, unknown>;
      entryWorkspaceId?: string;
      expected: string | undefined;
    }> = [
      // 1. Entry already bound to a workspace fails closed until capabilities load.
      { meta: {}, entryWorkspaceId: "ws-team", expected: "ws-team" },
      // 2. Persisted lost Team workspace fails closed.
      {
        meta: {
          lostWorkspace: { id: "ws-lost", name: "Lost", kind: "team" },
        },
        expected: "ws-lost",
      },
      // 3. Persisted Team selection fails closed.
      {
        meta: { activeWorkspace: "ws-team", activeWorkspaceKind: "team" },
        expected: "ws-team",
      },
      // 4. Persisted personal standard selection stays on personal Synchronicity Drive.
      {
        meta: {
          activeWorkspace: "ws-personal",
          activeWorkspaceKind: "standard",
        },
        expected: undefined,
      },
      // 5. Default unselected account stays on personal Synchronicity Drive (no orphan bucket).
      { meta: {}, expected: undefined },
    ];

    for (const c of cases) {
      const account = {
        meta: (key: string) => (key in c.meta ? c.meta[key] : null),
      } as unknown as Parameters<typeof localStorageWorkspaceIdFor>[1];
      expect(
        localStorageWorkspaceIdFor(unloadedWorkspaces, account, c.entryWorkspaceId)
      ).toBe(c.expected);
    }
  });

  it("starts local audio capture immediately without waiting for slow POST /meeting-tasks network sync", async () => {
    const host = new FakeHost();
    const personalWs = {
      id: "ws-personal",
      group_id: "grp-personal",
      name: "Personal",
      kind: "standard",
    };
    const teamWs = {
      id: "ws-team",
      group_id: "grp-team",
      name: "Acme",
      kind: "team",
      org_id: "org-1",
    };

    const t = setup({ host, initial: [] });
    host.api.on("GET", "/v1/comma/workspaces", { data: [personalWs, teamWs] });
    // Hang POST /meeting-tasks indefinitely to simulate offline / slow network.
    host.api.on(
      "POST",
      "/v1/comma/groups/grp-team/meeting-tasks",
      () => new Promise(() => undefined)
    );
    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle(100);
    await t.client.call("workspace.select", { workspace: "ws-team" });
    await t.settle(100);

    await t.client.call("meetingRecorder.startManual", {
      generation: t.state().generation,
    });
    await t.settle(50);

    // Local capture must already have started with the right workspace isolation while HTTP hangs.
    expect(t.main.seen("start")).toHaveLength(1);
    expect(t.main.seen("start")[0]?.localStorageWorkspaceId).toBe("ws-team");
    expect(
      host.api.seen("POST", "/v1/comma/groups/grp-team/meeting-tasks")
    ).toHaveLength(1);
  });

  it("skips legacy localFileRef fallback on Team finalize 400 and shows team copy when Team 402 lacks exhaustion_scope", async () => {
    const host = new FakeHost();
    host.uploadsLocalFiles = true;
    const sampleBytes = new Uint8Array([9, 8, 7, 6]);
    host.localFiles.set("ref-400", sampleBytes);
    host.localFiles.set("ref-402", sampleBytes);
    const personalWs = {
      id: "ws-personal",
      group_id: "grp-personal",
      name: "Personal",
      kind: "standard",
    };
    const teamWs = {
      id: "ws-team",
      group_id: "grp-team",
      name: "Acme",
      kind: "team",
      org_id: "org-1",
    };
    const journal = [
      {
        account: "https://api.comma.test:alice",
        key: "manual:team-400",
        app: "Manual",
        version: 1,
        action: "finalize",
        outputs: [],
        workspace: { id: "ws-team", group_id: "grp-team" },
        entry: {
          occurrence_id: "occ-team-400",
          name: "Team 400",
          started_at: Date.UTC(2026, 0, 1, 10, 0),
          archive_date: "2026-01-01",
        },
        file: {
          localFileRef: "ref-400",
          name: "team-400.m4a",
          mediaType: "audio/mp4",
          size: sampleBytes.byteLength,
          snapshotPath: "/tmp/team-400.m4a",
        },
        final: {
          recordingId: "rec-400",
          sourcePath: "/tmp/team-400.m4a",
          smartSummary: true,
          recording: {
            ...recording,
            driveFile: {
              space: "local:ws-team",
              path: "recording/2026-01-01/team-400.m4a",
            },
          },
        },
      },
      {
        account: "https://api.comma.test:alice",
        key: "manual:team-402-noscope",
        app: "Manual",
        version: 1,
        action: "finalize",
        outputs: [],
        workspace: { id: "ws-team", group_id: "grp-team" },
        entry: {
          occurrence_id: "occ-team-402-noscope",
          name: "Team 402 No Scope",
          started_at: Date.UTC(2026, 0, 1, 9, 30),
          archive_date: "2026-01-01",
        },
        file: {
          localFileRef: "ref-402",
          name: "team-400.m4a",
          mediaType: "audio/mp4",
          size: sampleBytes.byteLength,
          snapshotPath: "/tmp/team-400.m4a",
        },
        final: {
          recordingId: "rec-402",
          sourcePath: "/tmp/team-400.m4a",
          smartSummary: true,
          recording: {
            ...recording,
            driveFile: {
              space: "local:ws-team",
              path: "recording/2026-01-01/team-402.m4a",
            },
          },
        },
      },
    ];
    host.storage.set(MEETING_JOURNAL_KEY, utf8(JSON.stringify(journal)));

    const t = setup({ host, initial: [] });
    host.api.on("GET", "/v1/comma/workspaces", { data: [personalWs, teamWs] });
    host.api.on("POST", "/v1/comma/groups/grp-team/meeting-tasks", (req) => {
      const body = req.body as Receipt["meeting"];
      if (body.occurrence_id === "occ-team-402-noscope") {
        return json(402, {
          error: "billing_unavailable",
          reason: "insufficient_credits",
        });
      }
      return json(200, {
        group_id: "grp-team",
        task_id: "task-team-400",
        status: "active",
        meeting: { ...body, phase: "awaiting_recording", version: 0 },
      });
    });
    host.api.on("POST", "/v1/comma/groups/grp-team/uploads", () =>
      json(200, {
        upload_id: "up-400",
        part_size: 5_242_880,
        expires_at: "2026-01-02T00:00:00Z",
      })
    );
    host.api.on("PUT", "/v1/comma/groups/grp-team/uploads/up-400/parts/1", () =>
      json(200, { etag: "etag-400" })
    );
    host.api.on("POST", "/v1/comma/groups/grp-team/uploads/up-400/complete", () =>
      json(200, {
        path: "/uploads/team-400.m4a",
        name: "team-400.m4a",
        size: sampleBytes.byteLength,
      })
    );
    host.api.on("POST", "/v1/comma/groups/grp-team/meeting-tasks/occ-team-400", () =>
      json(400, { error: "invalid_attachment_size" })
    );

    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle(150);

    // Team finalize 400 must NOT invoke personal local-file registration fallback.
    expect(t.main.seen("register")).toHaveLength(0);
    // Team 402 without exhaustion_scope must show team billing copy, NOT personal top-up copy.
    const noScopeItem = (t.state().pendingSyncs ?? []).find(
      (i) => i.occurrenceId === "occ-team-402-noscope"
    );
    expect(noScopeItem?.error).toBe(
      messages.billing_team_out_of_credits_detail({}, { locale: "en" })
    );
  });

  it("keeps archive failure visible in pendingSyncs after restart even when archiveFailureShown is already persisted", async () => {
    const host = new FakeHost();
    const teamWs = {
      id: "ws-team",
      group_id: "grp-team",
      name: "Acme",
      kind: "team",
      org_id: "org-1",
    };
    const journal = [
      {
        account: "https://api.comma.test:alice",
        key: "manual:archive-fail",
        app: "Manual",
        version: 1,
        action: "finalize",
        outputs: [],
        archiveFailureShown: true,
        workspace: { id: "ws-team", group_id: "grp-team" },
        entry: {
          occurrence_id: "occ-archive-fail",
          name: "Archive Failed Before Restart",
          started_at: Date.UTC(2026, 0, 1, 11, 0),
          archive_date: "2026-01-01",
        },
        receipt: {
          group_id: "grp-team",
          task_id: "task-archive-1",
          status: "active",
          meeting: {
            occurrence_id: "occ-archive-fail",
            name: "Archive Failed Before Restart",
            archive_date: "2026-01-01",
            started_at: Date.UTC(2026, 0, 1, 11, 0),
            phase: "processing",
            version: 1,
          },
        },
        final: {
          recordingId: "rec-archive",
          sourcePath: "/tmp/archive.m4a",
          smartSummary: true,
          recording: {
            ...recording,
            driveFile: {
              space: "local:ws-team",
              path: "recording/2026-01-01/archive.m4a",
            },
          },
        },
      },
    ];
    host.storage.set(MEETING_JOURNAL_KEY, utf8(JSON.stringify(journal)));

    host.api.on("GET", "/v1/comma/workspaces", { data: [teamWs] });
    // Task conversation is settled with no outputs -> archive ends as "settled" (missing).
    host.api.on("GET", "/v1/comma/groups/grp-team/conversations/task-archive-1", () =>
      json(200, {
        status: "ready_for_review",
        messages: [],
      })
    );
    const t = setup({ host, initial: [], lateSignIn: true });
    await t.settle(10);
    t.core.observeSession(signedIn("alice"));
    await t.settle(1_000);

    // Must remain visible in pendingSyncs with structured archive stage + localized copy (never raw "Archive settled").
    const item = (t.state().pendingSyncs ?? []).find(
      (i) => i.occurrenceId === "occ-archive-fail"
    );
    expect(item).toMatchObject({
      occurrenceId: "occ-archive-fail",
      status: "error",
      archive: "missing",
      error:
        "The meeting Task has no summary files yet. Continue the Task, then retry.",
      workspaceId: "ws-team",
      task: {
        groupId: "grp-team",
        taskId: "task-archive-1",
        workspaceId: "ws-team",
      },
    });
    expect(item?.error).not.toContain("Archive settled");

    // Discarding an already-finalized archive failure clears it from pendingSyncs.
    await t.client.call("meetingRecorder.discardPendingSync", {
      occurrenceId: "occ-archive-fail",
    });
    await t.settle(50);
    expect(t.state().pendingSyncs).toBeUndefined();
  });

  it("localizes archive failures in zh-CN, distinguishes local write failures, and resolves legacy workspace by group_id", async () => {
    const host = new FakeHost();
    const teamWs = {
      id: "ws-team",
      group_id: "grp-team",
      name: "Acme",
      kind: "team",
      org_id: "org-1",
    };
    const journal = [
      {
        account: "https://api.comma.test:alice",
        key: "manual:zh-missing",
        app: "Manual",
        version: 1,
        action: "finalize",
        outputs: [],
        archiveFailureShown: true,
        workspace: { id: "ws-team", group_id: "grp-team" },
        entry: {
          occurrence_id: "occ-zh-missing",
          name: "Silent Meeting",
          started_at: Date.UTC(2026, 0, 1, 11, 0),
          archive_date: "2026-01-01",
        },
        receipt: {
          group_id: "grp-team",
          task_id: "task-zh-missing",
          status: "active",
          meeting: {
            occurrence_id: "occ-zh-missing",
            name: "Silent Meeting",
            archive_date: "2026-01-01",
            started_at: Date.UTC(2026, 0, 1, 11, 0),
            phase: "processing",
            version: 1,
          },
        },
        final: {
          recordingId: "rec-zh-missing",
          sourcePath: "/tmp/silent.m4a",
          smartSummary: true,
          recording: {
            ...recording,
            driveFile: {
              space: "comma-drive",
              path: "recording/2026-01-01/silent.m4a",
            },
          },
        },
      },
      {
        account: "https://api.comma.test:alice",
        key: "manual:local-write-err",
        app: "Manual",
        version: 1,
        action: "finalize",
        outputs: [],
        archiveFailureShown: true,
        workspace: { id: "ws-team", group_id: "grp-team" },
        entry: {
          occurrence_id: "occ-local-write-err",
          name: "Local Write Fail",
          started_at: Date.UTC(2026, 0, 1, 10, 0),
          archive_date: "2026-01-01",
        },
        receipt: {
          group_id: "grp-team",
          task_id: "task-local-write-err",
          status: "active",
          meeting: {
            occurrence_id: "occ-local-write-err",
            name: "Local Write Fail",
            archive_date: "2026-01-01",
            started_at: Date.UTC(2026, 0, 1, 10, 0),
            phase: "processing",
            version: 1,
          },
        },
        final: {
          recordingId: "rec-local-write-err",
          sourcePath: "/tmp/write-err.m4a",
          smartSummary: true,
          recording: {
            ...recording,
            driveFile: {
              space: "comma-drive",
              path: "recording/2026-01-01/write-err.m4a",
            },
          },
        },
      },
      {
        account: "https://api.comma.test:alice",
        key: "manual:legacy-group",
        app: "Manual",
        version: 2,
        action: "finalize",
        outputs: [],
        entry: {
          occurrence_id: "occ-legacy-group",
          name: "Legacy Entry",
          started_at: Date.UTC(2026, 0, 1, 9, 0),
          archive_date: "2026-01-01",
        },
        receipt: {
          group_id: "grp-team",
          task_id: "task-legacy-1",
          status: "active",
          meeting: {
            occurrence_id: "occ-legacy-group",
            name: "Legacy Entry",
            archive_date: "2026-01-01",
            started_at: Date.UTC(2026, 0, 1, 9, 0),
            phase: "saving",
            version: 1,
          },
        },
        final: {
          recordingId: "rec-legacy",
          sourcePath: "/tmp/legacy.m4a",
          smartSummary: true,
          recording: {
            ...recording,
            driveFile: {
              space: "comma-drive",
              path: "recording/2026-01-01/legacy.m4a",
            },
          },
        },
      },
    ];
    host.storage.set(MEETING_JOURNAL_KEY, utf8(JSON.stringify(journal)));

    const t = setup({ host, initial: [], lateSignIn: true });
    host.api.on("GET", "/v1/comma/workspaces", { data: [teamWs] });
    host.api.on("GET", "/v1/comma/groups/grp-team/conversations/task-zh-missing", () =>
      json(200, {
        status: "completed",
        messages: [],
      })
    );
    host.api.on(
      "GET",
      "/v1/comma/groups/grp-team/conversations/task-local-write-err",
      () => json(500, { error: "server_error" })
    );
    await t.settle(10);
    t.core.observeSession(signedIn("alice"));
    await t.settle(1_000);
    await t.client.call("chat.locale", { locale: "zh-CN" });
    await t.settle(100);

    const pending = t.state().pendingSyncs ?? [];
    const missingItem = pending.find((i) => i.occurrenceId === "occ-zh-missing");
    expect(missingItem).toMatchObject({
      occurrenceId: "occ-zh-missing",
      status: "error",
      archive: "missing",
      error: "会议 Task 还没有生成总结文件。请在 Task 中继续处理后重试。",
      workspaceId: "ws-team",
    });

    const errItem = pending.find((i) => i.occurrenceId === "occ-local-write-err");
    expect(errItem).toMatchObject({
      occurrenceId: "occ-local-write-err",
      status: "error",
      archive: "error",
      error: "会议文件未能保存到本机目录。你可以在会议 Task 中查看并重试。",
      workspaceId: "ws-team",
    });

    const legacyItem = pending.find((i) => i.occurrenceId === "occ-legacy-group");
    expect(legacyItem).toMatchObject({
      occurrenceId: "occ-legacy-group",
      workspaceId: "ws-team",
      workspaceName: "Acme",
      workspaceKind: "team",
    });
  });
});
