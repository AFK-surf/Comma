import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { TaskSummariesValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  offline,
  signedIn,
  startTestCore,
  type SeenRequest,
} from "../src/testing/index.ts";

const workspace = { group_id: "g", id: "wsp", name: "Work", status: "ready" };
const list = "/v1/comma/groups/g/conversations";
const events = "/v1/comma/groups/g/conversations/events";
const summaries = "/v1/comma/groups/g/task-summaries";

const task = (id: string, extra: Record<string, unknown> = {}) => ({
  group_id: "g",
  id,
  kind: "agent_task",
  status: "completed",
  title: `Task ${id}`,
  updated_at: 1,
  archive_availability: { allowed: true, reason: null },
  ...extra,
});
const idsOf = (request: SeenRequest) =>
  new URL(`https://x${request.path}`).searchParams.get("ids")!.split(",");
/** Answers each Task asked for with `extra`. */
const answering =
  (extra: Record<string, unknown> = {}) =>
  (request: SeenRequest) =>
    json(200, { data: idsOf(request).map((id) => task(id, extra)) });

/** No answer: the network is down. */
const unanswered = () => offline();

function setup(listed: unknown[] = []) {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", { data: [workspace] });
  host.api.on("GET", list, { data: listed });
  host.api.onStream(events);
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const stops = new Map<string, () => void>();
  const watch = (topic: Topic) => {
    const key = topicKey(topic);
    stops.set(
      key,
      client.subscribe(
        topic,
        (v) => values.set(key, v),
        () => undefined
      )
    );
    return () => values.get(key) as TaskSummariesValue | undefined;
  };
  const unwatch = (topic: Topic) => stops.get(topicKey(topic))?.();
  core.observeSession(signedIn());
  return { host, core, client, time: host.time!, api: host.api, watch, unwatch };
}

const shown = (ids: string[], extra: Record<string, string> = {}) => ({
  topic: "taskSummaries",
  group: "g",
  ids: ids.join(","),
  ...extra,
});

describe("the Tasks a surface refers to", () => {
  it("asks for them once each, at most 50 a request, one request at a time", async () => {
    const t = setup();
    t.api.on("GET", summaries, answering());
    const ids = Array.from({ length: 121 }, (_, i) => String(i));
    const release = t.api.hold("GET", summaries);
    const value = t.watch(shown(ids));
    // A second surface showing some of the same Tasks asks for none of them again.
    t.watch(shown(ids.slice(0, 10)));
    await t.time.pass(100);
    expect(t.api.seen("GET", summaries)).toHaveLength(1);
    release();
    await t.time.pass(100);
    expect(t.api.seen("GET", summaries).map((r) => idsOf(r).length)).toEqual([
      50, 50, 21,
    ]);
    expect(value()?.summaries).toHaveLength(121);
    expect(value()?.summaries[120]).toMatchObject({
      id: "120",
      status: "completed",
      status_bucket: "done",
      status_failed: false,
    });
  });

  it("says a Task is still being read until the server answers, even when it leaves it out", async () => {
    const t = setup();
    t.api.on("GET", summaries, () => json(200, { data: [task("known")] }));
    const release = t.api.hold("GET", summaries);
    const value = t.watch(shown(["known", "gone"]));
    await t.time.pass(100);
    expect(value()).toEqual({ summaries: [], pending: true });
    release();
    await t.time.pass(100);
    // The answer left "gone" out: it is not pending any more, only absent.
    expect(value()?.pending).toBeUndefined();
    expect(value()?.summaries.map((summary) => summary.id)).toEqual(["known"]);
  });

  it("takes the list's facts for a Task it has with a version, and asks for none", async () => {
    const t = setup([task("listed", { updated_at: 5, title: "From the list" })]);
    t.api.on("GET", summaries, answering());
    t.watch({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);
    const value = t.watch(shown(["listed"]));
    await t.time.pass(100);
    expect(value()?.summaries).toEqual([
      expect.objectContaining({ id: "listed", title: "From the list", updated_at: 5 }),
    ]);
    expect(t.api.seen("GET", summaries)).toHaveLength(0);
  });

  it("carries when a Task's latest run started, from the list or the Task's own answer", async () => {
    const t = setup([
      task("listed", { updated_at: 5, run_started_at: 1_700_000_000_000 }),
    ]);
    t.api.on("GET", summaries, answering({ run_started_at: 1_700_000_500_000 }));
    t.watch({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);
    const value = t.watch(shown(["listed", "outside"]));
    await t.time.pass(100);
    expect(value()?.summaries.map((summary) => summary.run_started_at)).toEqual([
      1_700_000_000_000, 1_700_000_500_000,
    ]);
  });

  it("carries a Task's Loop as the list has it, from the list or the Task's own answer", async () => {
    const loop = {
      state: "active",
      cadence: { cron: "0 9 * * *", timezone: "Asia/Shanghai" },
      started_at: 1_700_000_000_000,
      wake_count: 3,
      next_run_at: 1_700_086_400_000,
    };
    const t = setup([task("listed", { updated_at: 5, loop })]);
    t.api.on("GET", summaries, (request) =>
      json(200, {
        data: idsOf(request).map((id) =>
          task(
            id,
            id === "one-off"
              ? { schedule: { command: "Summarize the week" } }
              : { loop: { ...loop, state: "ended", reason: "completed" } }
          )
        ),
      })
    );
    t.watch({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);
    const value = t.watch(shown(["listed", "outside", "one-off"]));
    await t.time.pass(100);
    const read = {
      state: "active",
      cadence: {
        pattern: { kind: "daily", hour: 9, minute: 0 },
        cron: "0 9 * * *",
        timezone: "Asia/Shanghai",
      },
      startedAt: 1_700_000_000_000,
      wakeCount: 3,
      nextRunAt: 1_700_086_400_000,
    };
    const [listed, outside, oneOff] = value()!.summaries;
    expect(listed?.loop).toEqual(read);
    expect(outside?.loop).toEqual({ ...read, state: "ended", reason: "completed" });
    expect(oneOff?.loop).toBeUndefined();
  });

  it("drops an answer sent before a read of the list, and learns an archive outside its page", async () => {
    const t = setup();
    // Each answer is told apart by its title; the third one says archived.
    let answers = 0;
    t.api.on("GET", summaries, (r) => {
      answers++;
      return answering({
        title: `v${answers}`,
        status: answers < 3 ? "completed" : "archived",
      })(r);
    });
    const value = t.watch(shown(["old"]));
    await t.time.pass(100);
    expect(value()?.summaries[0]).toMatchObject({ title: "v1" });

    // The second request is held; the list is read meanwhile (its stream said it changed).
    const second = t.api.hold("GET", summaries);
    t.core.taskSummaries.invalidate();
    await t.time.pass(100);
    t.api.open(events)!.event({
      type: "conversation_list_invalidated",
      group_id: "g",
      kind: "agent_task",
      version: "2",
    });
    await t.time.pass(100);
    expect(t.api.seen("GET", list)).toHaveLength(2);
    const third = t.api.hold("GET", summaries);
    second();
    await t.time.pass(100);
    // The answer to the request sent before the read is not taken.
    expect(value()?.summaries[0]).toMatchObject({ title: "v1" });
    third();
    await t.time.pass(100);
    expect(value()?.summaries[0]).toMatchObject({ title: "v3", status: "archived" });
    expect(answers).toBe(3);
  });

  it("keeps a known archive through failed and older answers, and shows stale facts without archive permission", async () => {
    const t = setup();
    let answer: (r: SeenRequest) => unknown = unanswered;
    t.api.on("GET", summaries, (r) => answer(r) as never);
    t.core.taskSummaries.record(
      task("old", { status: "archived", updated_at: 2 }) as never
    );
    const value = t.watch(shown(["old"]));
    await t.time.pass(100);
    expect(value()?.summaries[0]).toMatchObject({ status: "archived" });
    // A failed read: known, but not confirmed.
    t.core.taskSummaries.invalidate();
    await t.time.pass(100);
    expect(value()?.summaries[0]).toMatchObject({ status: "archived" });
    expect(value()?.summaries[0]?.archive_availability).toBeUndefined();
    // An older answer does not undo the archive.
    answer = answering({ updated_at: 1 });
    t.core.taskSummaries.invalidate();
    await t.time.pass(100);
    expect(value()?.summaries[0]).toMatchObject({ status: "archived" });
    answer = answering({ updated_at: 3 });
    t.core.taskSummaries.invalidate();
    await t.time.pass(100);
    expect(value()?.summaries[0]).toMatchObject({
      status: "completed",
      archive_availability: { allowed: true, reason: null },
    });
    expect(t.api.seen("GET", summaries)).toHaveLength(3);
  });

  it("knows at most 1,000 Tasks, evicts none and does not ask again for them", async () => {
    const t = setup();
    t.api.on("GET", summaries, answering());
    const value = t.watch(shown(Array.from({ length: 1_200 }, (_, i) => String(i))));
    await t.time.pass(1_000);
    expect(value()?.summaries).toHaveLength(1_000);
    expect(t.api.seen("GET", summaries)).toHaveLength(20);
    t.watch(shown(["0", "1000"]));
    await t.time.pass(100);
    expect(t.api.seen("GET", summaries)).toHaveLength(20);
  });

  it("keeps a Task pending when its request fails: the server has not said it is gone", async () => {
    const t = setup();
    t.api.on("GET", summaries, unanswered);
    const value = t.watch(shown(["a"]));
    await t.time.pass(100);
    expect(value()).toEqual({ summaries: [], pending: true });
  });

  it("asks for nothing when a surface only peeks", async () => {
    const t = setup();
    t.api.on("GET", summaries, answering());
    const value = t.watch(shown(["a"], { peek: "1" }));
    await t.time.pass(100);
    expect(value()?.summaries).toEqual([]);
    expect(t.api.seen("GET", summaries)).toHaveLength(0);
  });
});

describe("a Task's own conversation", () => {
  it("gives the Task's facts to its surfaces when a chat reads it, and the server then confirms them", async () => {
    const t = setup();
    // The summary lane still says the Task runs; its conversation, read when a chat opens it, says it is done.
    let answer: Record<string, unknown> = {
      status: "active",
      updated_at: 1,
      origin: "slack",
    };
    t.api.on("GET", summaries, (request) =>
      json(200, { data: idsOf(request).map((id) => task(id, answer)) })
    );
    const shown1 = t.watch(shown(["c1"]));
    await t.time.pass(100);
    expect(shown1()!.summaries[0]).toMatchObject({
      status: "active",
      updated_at: 1,
      archive_availability: { allowed: true, reason: null },
    });

    const conversation = "/v1/comma/groups/g/conversations/c1";
    t.api.onStream(`${conversation}/events`);
    t.api.on("GET", conversation, {
      group_id: "g",
      id: "c1",
      kind: "agent_task",
      title: "Task c1, done",
      status: "completed",
      updated_at: 5,
      messages: [],
    });
    answer = { status: "completed", updated_at: 5, origin: "slack" };
    const release = t.api.hold("GET", summaries);
    const window = new CoreClient(inProcessOpener(t.core, t.host, "win_main"), {
      schedule: () => undefined,
    });
    await window.call("chat.retain", {
      workspaceId: "wsp",
      groupId: "g",
      conversationId: "c1",
      subscriberId: "win_main:g/c1",
      leaseId: "00000000-0000-4000-8000-0000000000c1",
    });
    await t.time.pass(100);
    // The conversation's word at once, with what was known of the Task, without a permission it did not give.
    expect(shown1()!.summaries[0]).toMatchObject({
      status: "completed",
      title: "Task c1, done",
      updated_at: 5,
      origin: "slack",
    });
    expect(shown1()!.summaries[0]).not.toHaveProperty("archive_availability");

    // Asked again, the server confirms it, the archive permission included.
    release();
    await t.time.pass(100);
    expect(t.api.seen("GET", summaries)).toHaveLength(2);
    expect(shown1()!.summaries[0]).toMatchObject({
      status: "completed",
      updated_at: 5,
      archive_availability: { allowed: true, reason: null },
    });
  });

  it("outranks the list's older version of the Task, and the server is still asked to confirm it", async () => {
    // The list in focus has the Task, at the version from before it ended.
    const t = setup([task("c1", { status: "active", updated_at: 1 })]);
    t.api.on("GET", summaries, answering({ status: "completed", updated_at: 5 }));
    t.watch({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);
    const shown1 = t.watch(shown(["c1"]));
    await t.time.pass(100);
    expect(shown1()!.summaries[0]).toMatchObject({
      status: "active",
      updated_at: 1,
      archive_availability: { allowed: true, reason: null },
    });
    expect(t.api.seen("GET", summaries)).toHaveLength(0);

    const conversation = "/v1/comma/groups/g/conversations/c1";
    t.api.onStream(`${conversation}/events`);
    t.api.on("GET", conversation, {
      group_id: "g",
      id: "c1",
      kind: "agent_task",
      title: "Task c1",
      status: "completed",
      updated_at: 5,
      messages: [],
    });
    const release = t.api.hold("GET", summaries);
    const window = new CoreClient(inProcessOpener(t.core, t.host, "win_main"), {
      schedule: () => undefined,
    });
    await window.call("chat.retain", {
      workspaceId: "wsp",
      groupId: "g",
      conversationId: "c1",
      subscriberId: "win_main:g/c1",
      leaseId: "00000000-0000-4000-8000-0000000000c2",
    });
    await t.time.pass(100);
    // The conversation's newer word over the list's, without an archive permission; the server is asked for it.
    expect(shown1()!.summaries[0]).toMatchObject({
      status: "completed",
      updated_at: 5,
    });
    expect(shown1()!.summaries[0]).not.toHaveProperty("archive_availability");
    expect(t.api.seen("GET", summaries)).toHaveLength(1);
    release();
    await t.time.pass(100);
    expect(shown1()!.summaries[0]).toMatchObject({
      status: "completed",
      updated_at: 5,
      archive_availability: { allowed: true, reason: null },
    });
  });

  it("keeps status and status_pending atomic on rollback and emits a committed frame on settle", async () => {
    const t = setup([
      task("t1", { status: "active", updated_at: 10 }),
      task("t2", { status: "active", updated_at: 10 }),
    ]);
    t.watch({ topic: "tasks", workspace: "" });
    await t.time.pass(100);

    const frames: Array<{ status: string; status_pending: boolean | undefined }> = [];
    t.client.subscribe(
      shown(["t1"]),
      (value) => {
        const s = (value as TaskSummariesValue | null)?.summaries.find(
          (item) => item.id === "t1"
        );
        if (s) frames.push({ status: s.status, status_pending: s.status_pending });
      },
      () => undefined
    );
    await t.time.pass(50);
    expect(frames.at(-1)).toEqual({ status: "active", status_pending: undefined });

    // (a) Stage optimistic cancel, record another task before rollback, then roll back stage:
    // no torn { status: "cancelled", status_pending: undefined } frame may ever be emitted.
    const stageA = t.core.tasks.stage({
      groupId: "g",
      conversationId: "t1",
      status: "cancelled",
      version: 10,
    });
    await t.time.pass(100);
    expect(frames.at(-1)).toEqual({ status: "cancelled", status_pending: true });

    t.core.taskSummaries.record({
      id: "t2",
      group_id: "g",
      kind: "agent_task",
      status: "completed",
      title: "Task t2",
      updated_at: 11,
    });
    t.core.tasks.settle(stageA, false);
    await t.time.pass(100);
    expect(frames.at(-1)).toEqual({ status: "active", status_pending: undefined });
    expect(
      frames.some((f) => f.status === "cancelled" && f.status_pending !== true)
    ).toBe(false);

    // (b) Stage optimistic cancel and settle(accepted = true):
    // even while the list status stays "cancelled", a committed frame with status_pending: undefined is emitted.
    const stageB = t.core.tasks.stage({
      groupId: "g",
      conversationId: "t1",
      status: "cancelled",
      version: 10,
    });
    await t.time.pass(100);
    expect(frames.at(-1)).toEqual({ status: "cancelled", status_pending: true });
    t.core.tasks.settle(stageB, true);
    await t.time.pass(100);
    expect(frames.at(-1)).toEqual({ status: "cancelled", status_pending: undefined });
  });
});
