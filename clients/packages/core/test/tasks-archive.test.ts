import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type {
  ArchivedTasksValue,
  ProductInboxListResult,
  TaskSummariesValue,
} from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  offline,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const workspace = { group_id: "g", id: "wsp", name: "Work", status: "ready" };
const list = "/v1/comma/groups/g/conversations";
const events = "/v1/comma/groups/g/conversations/events";
const archive = "/v1/comma/groups/g/conversations/t1/archive";
const unarchive = "/v1/comma/groups/g/conversations/t1/unarchive";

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

function setup() {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", { data: [workspace] });
  host.api.on("GET", list, { data: [task("t1")] });
  host.api.onStream(events);
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const watch = <T>(topic: Topic) => {
    const key = topicKey(topic);
    client.subscribe(
      topic,
      (v) => values.set(key, v),
      () => undefined
    );
    return () => values.get(key) as T;
  };
  core.observeSession(signedIn());
  const call = (action: "archive" | "unarchive", version = 1) =>
    client.call("tasks.archive", { group: "g", conversation: "t1", action, version });
  return { host, core, client, time: host.time!, api: host.api, watch, call };
}

const statusOf = (value: ProductInboxListResult | null | undefined) =>
  value?.items.find((item) => item.conversationId === "t1")?.status;

describe("archiving a Task", () => {
  it("takes it off every list before the server answers, and keeps it off once it does", async () => {
    const t = setup();
    const tasks = t.watch<ProductInboxListResult>({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);
    expect(statusOf(tasks())).toBe("completed");
    t.api.on("POST", archive, task("t1", { status: "archived", updated_at: 2 }));
    const release = t.api.hold("POST", archive);
    let settled = false;
    void t.call("archive").then(() => (settled = true));
    await t.time.pass(100);
    expect(statusOf(tasks())).toBe("archived");
    expect(settled).toBe(false);
    // The list still says completed when it reads the Task again; the server's answer has not come.
    t.api.on("GET", "/v1/comma/groups/g/task-summaries", {
      data: [task("t1", { status: "archived", updated_at: 2 })],
    });
    release();
    await t.time.pass(100);
    expect(settled).toBe(true);
    expect(statusOf(tasks())).toBe("archived");
    expect(t.api.seen("POST", archive)[0]!.body).toEqual({ expected_updated_at: 1 });
    // The list read the Task again, exactly.
    expect(t.api.seen("GET", "/v1/comma/groups/g/task-summaries")[0]!.path).toContain(
      "ids=t1"
    );
  });

  it("brings it back when the server refuses, and reads it again on a conflict", async () => {
    const t = setup();
    const tasks = t.watch<ProductInboxListResult>({ topic: "tasks", workspace: "wsp" });
    t.api.on("GET", "/v1/comma/groups/g/task-summaries", { data: [task("t1")] });
    await t.time.pass(100);
    t.api.on("POST", archive, json(409, { error: "conversation_changed" }));
    const release = t.api.hold("POST", archive);
    const done = t.call("archive").then(
      () => null,
      (error: { code: string }) => error.code
    );
    await t.time.pass(100);
    expect(statusOf(tasks())).toBe("archived");
    release();
    await t.time.pass(100);
    expect(await done).toBe("conversation_changed");
    expect(statusOf(tasks())).toBe("completed");
    // The list read the Task again, exactly.
    expect(t.api.seen("GET", "/v1/comma/groups/g/task-summaries")).toHaveLength(1);
  });

  it("keeps the rolled-back Task in its original position when 409 reread returns the same updated_at", async () => {
    const t = setup();
    t.api.on("GET", list, {
      data: [
        task("t1", { updated_at: 300 }),
        task("t2", { updated_at: 200 }),
        task("t3", { updated_at: 100 }),
      ],
    });
    t.api.on("GET", "/v1/comma/groups/g/task-summaries", {
      data: [task("t1", { updated_at: 300 })],
    });
    const tasks = t.watch<ProductInboxListResult>({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);
    expect(tasks().items.map((item) => item.conversationId)).toEqual([
      "t1",
      "t2",
      "t3",
    ]);

    t.api.on("POST", archive, json(409, { error: "conversation_changed" }));
    const release = t.api.hold("POST", archive);
    const done = t.call("archive", 300).then(
      () => null,
      (error: { code: string }) => error.code
    );
    await t.time.pass(100);
    expect(statusOf(tasks())).toBe("archived");
    release();
    await t.time.pass(100);
    expect(await done).toBe("conversation_changed");
    expect(statusOf(tasks())).toBe("completed");
    expect(tasks().items.map((item) => item.conversationId)).toEqual([
      "t1",
      "t2",
      "t3",
    ]);
  });

  it("reorders an exact reread Task when its updated_at changed and inserts an off-page Task in descending order", async () => {
    const t = setup();
    t.api.on("GET", list, {
      data: [
        task("t1", { updated_at: 300 }),
        task("t2", { updated_at: 200 }),
        task("t3", { updated_at: 100 }),
      ],
    });
    const tasks = t.watch<ProductInboxListResult>({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);
    expect(tasks().items.map((item) => item.conversationId)).toEqual([
      "t1",
      "t2",
      "t3",
    ]);

    // t3 gained a newer updated_at than t1, and t4 was not on the first page.
    t.api.on("GET", "/v1/comma/groups/g/task-summaries", {
      data: [task("t3", { updated_at: 400 }), task("t4", { updated_at: 250 })],
    });
    await t.client.call("tasks.refresh", {
      workspace: "wsp",
      conversations: ["t3", "t4"],
    });
    await t.time.pass(100);
    expect(tasks().items.map((item) => item.conversationId)).toEqual([
      "t3",
      "t1",
      "t4",
      "t2",
    ]);
  });

  it("deduplicates repeated IDs in pageData and exactData on exact reread", async () => {
    const t = setup();
    t.api.on("GET", list, {
      data: [
        task("t1", { title: "initial-t1", updated_at: 300 }),
        task("t2", { updated_at: 200 }),
      ],
    });
    const tasks = t.watch<ProductInboxListResult>({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);

    // Next reread returns duplicate t1 in both pageData and exactData; merge must emit only one t1 in place.
    t.api.on("GET", list, {
      data: [
        task("t1", { title: "first-t1", updated_at: 300 }),
        task("t2", { updated_at: 200 }),
        task("t1", { title: "dup-t1", updated_at: 300 }),
      ],
    });
    t.api.on("GET", "/v1/comma/groups/g/task-summaries", {
      data: [
        task("t1", { title: "exact-old", updated_at: 300 }),
        task("t1", { title: "exact-latest", updated_at: 300 }),
      ],
    });
    await t.client.call("tasks.refresh", {
      workspace: "wsp",
      conversations: ["t1"],
    });
    await t.time.pass(100);
    expect(tasks().items.map((item) => item.conversationId)).toEqual(["t1", "t2"]);
    expect(tasks().items[0]!.title).toBe("exact-latest");
  });

  it("removes a requested Task when exact reread no longer returns it", async () => {
    const t = setup();
    t.api.on("GET", list, {
      data: [
        task("t1", { updated_at: 300 }),
        task("t2", { updated_at: 200 }),
        task("t3", { updated_at: 100 }),
      ],
    });
    const tasks = t.watch<ProductInboxListResult>({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);

    t.api.on("GET", "/v1/comma/groups/g/task-summaries", { data: [] });
    await t.client.call("tasks.refresh", {
      workspace: "wsp",
      conversations: ["t2"],
    });
    await t.time.pass(100);
    expect(tasks().items.map((item) => item.conversationId)).toEqual(["t1", "t3"]);
  });

  it("keeps unchanged tied timestamps in place and places off-page ties after existing ties", async () => {
    const t = setup();
    t.api.on("GET", list, {
      data: [
        task("t1", { updated_at: 300 }),
        task("t2", { updated_at: 200 }),
        task("t3", { updated_at: 200 }),
        task("t4", { updated_at: 100 }),
      ],
    });
    const tasks = t.watch<ProductInboxListResult>({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);

    t.api.on("GET", "/v1/comma/groups/g/task-summaries", {
      data: [
        task("t2", { title: "t2-refreshed", updated_at: 200 }),
        task("t5", { title: "t5-offpage-tie", updated_at: 200 }),
      ],
    });
    await t.client.call("tasks.refresh", {
      workspace: "wsp",
      conversations: ["t2", "t5"],
    });
    await t.time.pass(100);
    expect(tasks().items.map((item) => item.conversationId)).toEqual([
      "t1",
      "t2",
      "t3",
      "t5",
      "t4",
    ]);
    expect(tasks().items[1]!.title).toBe("t2-refreshed");
  });

  it("sends one request while one is under way for the same Task", async () => {
    const t = setup();
    t.api.on("POST", archive, task("t1", { status: "archived", updated_at: 2 }));
    const release = t.api.hold("POST", archive);
    void t.call("archive");
    await t.time.pass(100);
    expect(await t.call("archive")).toBe(false);
    release();
    await t.time.pass(100);
    expect(t.api.seen("POST", archive)).toHaveLength(1);
  });

  it("keeps the server's answer for the Tasks shown from the summary cache", async () => {
    const t = setup();
    t.api.on("GET", "/v1/comma/groups/g/task-summaries", { data: [] });
    const shown = t.watch<TaskSummariesValue>({
      topic: "taskSummaries",
      group: "g",
      ids: "t9",
      peek: "1",
    });
    t.api.on(
      "POST",
      "/v1/comma/groups/g/conversations/t9/archive",
      task("t9", { status: "archived", updated_at: 7 })
    );
    await t.client.call("tasks.archive", {
      group: "g",
      conversation: "t9",
      action: "archive",
      version: 6,
    });
    await t.time.pass(100);
    expect(shown().summaries).toEqual([
      expect.objectContaining({ id: "t9", status: "archived", updated_at: 7 }),
    ]);
  });
});

describe("Settings › Archived tasks", () => {
  it("reads 50 at a time, the next page when asked, and drops a Task unarchived there", async () => {
    const t = setup();
    t.api.on("GET", list, (r) =>
      json(
        200,
        r.path.includes("archive=only")
          ? r.path.includes("cursor=p2")
            ? { data: [task("t2", { status: "archived" })], has_more: false }
            : {
                data: [task("t1", { status: "archived" })],
                has_more: true,
                next_cursor: "p2",
              }
          : { data: [] }
      )
    );
    const shown = t.watch<ArchivedTasksValue>({ topic: "archivedTasks" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      workspace: { id: "wsp", name: "Work" },
      tasks: [{ id: "t1" }],
      hasMore: true,
      loading: false,
      error: null,
    });
    const first = t.api.seen("GET", list).find((r) => r.path.includes("archive=only"))!;
    expect(first.path).toContain("limit=50");
    await t.client.call("archivedTasks.more", {});
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      tasks: [{ id: "t1" }, { id: "t2" }],
      hasMore: false,
    });

    t.api.on("POST", unarchive, task("t1", { updated_at: 3 }));
    await t.call("unarchive", 2);
    await t.time.pass(100);
    expect(shown().tasks.map((x) => x.id)).toEqual(["t2"]);
  });

  it("says a failed read failed and reads again when asked", async () => {
    const t = setup();
    let up = false;
    t.api.on("GET", list, (r) =>
      r.path.includes("archive=only") && !up ? offline() : json(200, { data: [] })
    );
    const shown = t.watch<ArchivedTasksValue>({ topic: "archivedTasks" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ loading: false, error: "network unreachable" });
    up = true;
    await t.client.call("archivedTasks.refresh", {});
    await t.time.pass(100);
    expect(shown()).toMatchObject({ loading: false, error: null, tasks: [] });
  });
});

describe("a member's other changes to a Task", () => {
  it("renames, accepts and stops a Task, each then read again on the list in focus", async () => {
    const t = setup();
    const tasks = t.watch<ProductInboxListResult>({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);
    t.api.on(
      "PATCH",
      "/v1/comma/groups/g/conversations/t1",
      task("t1", { title: "New", updated_at: 2 })
    );
    t.api.on(
      "POST",
      "/v1/comma/groups/g/conversations/t1/accept",
      task("t1", { updated_at: 3 })
    );
    t.api.on(
      "POST",
      "/v1/comma/groups/g/conversations/t1/cancel",
      task("t1", { status: "cancelled", updated_at: 4 })
    );
    t.api.on("GET", "/v1/comma/groups/g/task-summaries", {
      data: [task("t1", { title: "New", status: "cancelled", updated_at: 4 })],
    });
    const ask = async (name: string, params: Record<string, unknown>) => {
      const done = t.client.call(name, { group: "g", conversation: "t1", ...params });
      await t.time.pass(100);
      return done;
    };
    await ask("tasks.rename", { title: "  New  " });
    expect(t.api.seen("PATCH", "/v1/comma/groups/g/conversations/t1")[0]!.body).toEqual(
      { title: "New" }
    );
    await ask("tasks.accept", { reviewVersion: 7 });
    expect(
      t.api.seen("POST", "/v1/comma/groups/g/conversations/t1/accept")[0]!.body
    ).toEqual({
      review_version: 7,
    });
    await ask("tasks.cancel", {});
    expect(
      t.api.seen("POST", "/v1/comma/groups/g/conversations/t1/cancel")
    ).toHaveLength(1);
    expect(tasks()?.items.find((item) => item.conversationId === "t1")).toMatchObject({
      title: "New",
      status: "cancelled",
    });
  });

  it("shows a pin at once and the server's pins once it answered", async () => {
    const t = setup();
    let pins = [] as { conversation: { id: string; group_id: string } }[];
    t.api.on("GET", "/v1/comma/groups/g/conversation-pins", () =>
      json(200, { data: pins })
    );
    const shown = t.watch<{ status: string; ids: string[] }>({
      topic: "taskPins",
      group: "g",
    });
    await t.time.pass(100);
    expect(shown()).toEqual({ status: "ready", ids: [] });
    const release = t.api.hold("PUT", "/v1/comma/groups/g/conversations/t1/pin");
    t.api.on("PUT", "/v1/comma/groups/g/conversations/t1/pin", () => {
      pins = [{ conversation: { id: "t1", group_id: "g" } }];
      return json(200, { conversation: { id: "t1", group_id: "g" } });
    });
    const pinned = t.client.call("tasks.pin", {
      group: "g",
      conversation: "t1",
      pinned: true,
    });
    await t.time.pass(100);
    expect(shown().ids).toEqual(["t1"]);
    release();
    await t.time.pass(100);
    await pinned;
    expect(shown()).toEqual({ status: "ready", ids: ["t1"] });
  });

  it("updates persisted archivedTasks on unarchive so an offline restart never resurrects it", async () => {
    const t = setup();
    t.api.on("POST", unarchive, task("t1", { updated_at: 2 }));
    const shown = t.watch<ArchivedTasksValue>({ topic: "archivedTasks" });
    await t.time.pass(100);
    expect(shown()?.tasks.map((item) => item.id)).toEqual(["t1"]);

    await t.client.call("tasks.archive", {
      group: "g",
      conversation: "t1",
      action: "unarchive",
      version: 1,
    });
    await t.time.pass(50);
    expect(shown()?.tasks.map((item) => item.id)).toEqual([]);

    // Restart core on the same persisted SQLite database while archived GET is offline.
    t.client.close();
    await t.core.close();
    t.api.on("GET", list, offline());
    const restarted = startTestCore(t.host);
    const client2 = new CoreClient(inProcessOpener(restarted, t.host), {
      schedule: () => undefined,
    });
    let afterRestart: ArchivedTasksValue | undefined;
    client2.subscribe(
      { topic: "archivedTasks" },
      (v) => (afterRestart = v as ArchivedTasksValue),
      () => undefined
    );
    restarted.observeSession(signedIn());
    await t.time.pass(100);
    expect(afterRestart?.tasks.map((item) => item.id)).toEqual([]);
    client2.close();
    await restarted.close();
  });

  it("updates persisted archivedTasks even when unarchive runs with no live archivedTasks subscriber", async () => {
    const t = setup();
    t.api.on("POST", unarchive, task("t1", { updated_at: 2 }));
    let firstSeen: ArchivedTasksValue | undefined;
    const stop = t.client.subscribe(
      { topic: "archivedTasks" },
      (v) => (firstSeen = v as ArchivedTasksValue),
      () => undefined
    );
    await t.time.pass(100);
    expect(firstSeen?.tasks.map((item) => item.id)).toEqual(["t1"]);

    // Unsubscribe archivedTasks completely before unarchiving.
    stop();
    await t.time.pass(65_000);
    await t.client.call("tasks.archive", {
      group: "g",
      conversation: "t1",
      action: "unarchive",
      version: 1,
    });
    await t.time.pass(50);

    // Offline restart must still see the empty archived list (never resurrect t1).
    t.client.close();
    await t.core.close();
    t.api.on("GET", list, offline());
    const restarted = startTestCore(t.host);
    const client2 = new CoreClient(inProcessOpener(restarted, t.host), {
      schedule: () => undefined,
    });
    let afterRestart: ArchivedTasksValue | undefined;
    client2.subscribe(
      { topic: "archivedTasks" },
      (v) => (afterRestart = v as ArchivedTasksValue),
      () => undefined
    );
    restarted.observeSession(signedIn());
    await t.time.pass(100);
    expect(afterRestart?.tasks.map((item) => item.id)).toEqual([]);
    client2.close();
    await restarted.close();
  });
});

describe("setting a Task status (tasks.setStatus)", () => {
  const statusUrl = "/v1/comma/groups/g/conversations/t1/status";

  it("stages the new status immediately, commits on success, and records summary + reconciles", async () => {
    const t = setup();
    t.api.on("GET", list, { data: [task("t1", { status: "active", updated_at: 1 })] });
    const tasks = t.watch<ProductInboxListResult>({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);
    expect(statusOf(tasks())).toBe("active");

    t.api.on("POST", statusUrl, task("t1", { status: "cancelled", updated_at: 2 }));
    const release = t.api.hold("POST", statusUrl);
    let settled = false;
    const callPromise = t.client
      .call("tasks.setStatus", {
        group: "g",
        conversation: "t1",
        status: "cancelled",
        version: 1,
      })
      .then((res) => {
        settled = true;
        return res;
      });
    await t.time.pass(100);
    expect(statusOf(tasks())).toBe("cancelled");
    expect(settled).toBe(false);
    // Concurrent call for the same task is ignored and returns false.
    expect(
      await t.client.call("tasks.setStatus", {
        group: "g",
        conversation: "t1",
        status: "cancelled",
        version: 1,
      })
    ).toBe(false);

    t.api.on("GET", "/v1/comma/groups/g/task-summaries", {
      data: [task("t1", { status: "cancelled", updated_at: 2 })],
    });
    release();
    await t.time.pass(100);
    expect(await callPromise).toBe(true);
    expect(statusOf(tasks())).toBe("cancelled");
    expect(t.api.seen("POST", statusUrl)).toHaveLength(1);
    expect(t.api.seen("POST", statusUrl)[0]!.body).toEqual({
      status: "cancelled",
      expected_updated_at: 1,
    });
    expect(t.api.seen("GET", "/v1/comma/groups/g/task-summaries")[0]!.path).toContain(
      "ids=t1"
    );
  });

  it("rolls back when refused and reconciles on 409 conflict", async () => {
    const t = setup();
    t.api.on("GET", list, { data: [task("t1", { status: "active", updated_at: 1 })] });
    t.api.on("GET", "/v1/comma/groups/g/task-summaries", {
      data: [task("t1", { status: "active", updated_at: 2 })],
    });
    const tasks = t.watch<ProductInboxListResult>({ topic: "tasks", workspace: "wsp" });
    await t.time.pass(100);
    expect(statusOf(tasks())).toBe("active");

    t.api.on("POST", statusUrl, json(409, { error: "conversation_changed" }));
    const release = t.api.hold("POST", statusUrl);
    const done = t.client
      .call("tasks.setStatus", {
        group: "g",
        conversation: "t1",
        status: "cancelled",
        version: 1,
      })
      .then(
        () => null,
        (error: { code: string }) => error.code
      );
    await t.time.pass(100);
    expect(statusOf(tasks())).toBe("cancelled");
    release();
    await t.time.pass(100);
    expect(await done).toBe("conversation_changed");
    expect(statusOf(tasks())).toBe("active");
    expect(t.api.seen("GET", "/v1/comma/groups/g/task-summaries")).toHaveLength(1);
  });
});
