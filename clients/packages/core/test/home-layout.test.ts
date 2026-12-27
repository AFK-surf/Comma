import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { HomeLayoutValue, HomeSpace, HomeWidget } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const wsId = "wsp_1";
const layoutPath = `/v1/comma/workspaces/${wsId}/home/layout`;
const eventsPath = `/v1/comma/workspaces/${wsId}/home/events`;
const spacesPath = `/v1/comma/workspaces/${wsId}/home/spaces`;
const widgetsPath = `/v1/comma/workspaces/${wsId}/home/widgets`;

const defaultSpace: HomeSpace = {
  id: "hsp_default",
  workspace_id: wsId,
  name: "Home",
  icon: "home",
  theme: { mode: "auto", points: [], intensity: 0, grain: 0 },
  sort_order: 0,
  is_default: true,
  revision: 1,
  created_at: 1000,
  updated_at: 1000,
};

const sampleWidget: HomeWidget = {
  id: "hwg_1",
  workspace_id: wsId,
  space_id: "hsp_default",
  kind: "custom_ui",
  size: "regular",
  sort_order: 0,
  col: 0,
  title: "Morning Brief",
  icon: null,
  phase: "pinned",
  placement_owner: "user",
  ui_ref: "ui_1",
  ui_payload: null,
  view_rev: 1,
  loop_id: null,
  schedule_id: null,
  source_conversation_id: null,
  source_message_id: null,
  builtin_type: null,
  state_json: {},
  records: [],
  revision: 1,
  created_at: 1000,
  updated_at: 1000,
};

function rec(key: string, value: unknown) {
  return {
    widget_id: "hwg_1",
    key,
    value,
    updated_at: 2000,
    by: "usr_1",
  };
}

function setup(host = new FakeHost(), useStream = true) {
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [{ id: wsId, group_id: "grp_1", name: "Main" }],
  });
  if (useStream) {
    host.api.onStream(eventsPath);
  } else {
    host.api.on("GET", eventsPath, () => json(503, { error: "unavailable" }));
  }
  const values = new Map<string, unknown>();
  const watch = <T>(topic: Topic) => {
    const k = topicKey(topic);
    client.subscribe(
      topic,
      (v) => values.set(k, v),
      () => undefined
    );
    return () => values.get(k) as T;
  };
  core.observeSession(signedIn());
  return { host, core, client, time: host.time!, api: host.api, watch };
}

const topic = { topic: "homeLayout", workspace: wsId };

async function openWithStream(widgets: HomeWidget[], revision = 1) {
  const t = setup(new FakeHost(), true);
  const view = t.watch<HomeLayoutValue>(topic);
  await t.time.pass(100);
  t.api.open(eventsPath)!.named("snapshot", {
    workspace_id: wsId,
    revision,
    spaces: [defaultSpace],
    widgets,
  });
  await t.time.pass(50);
  expect(view().loaded).toBe(true);
  expect(view().widgets).toHaveLength(widgets.length);
  return { ...t, view };
}

describe("HomeLayout core reactive source & optimistic mutations", () => {
  it("loads layout via REST fallback, creates space optimistically, and rolls back on failure", async () => {
    const t = setup(new FakeHost(), false);
    t.api.on("GET", layoutPath, () =>
      json(200, {
        workspace_id: wsId,
        revision: 1,
        spaces: [defaultSpace],
        widgets: [sampleWidget],
      })
    );

    const view = t.watch<HomeLayoutValue>(topic);
    await t.time.pass(100);
    expect(view().loaded).toBe(true);
    expect(view().spaces).toHaveLength(1);
    expect(view().activeSpaceId).toBe("hsp_default");

    const createdSpace: HomeSpace = {
      ...defaultSpace,
      id: "hsp_work",
      name: "Work",
      is_default: false,
      sort_order: 1,
      revision: 2,
    };
    t.api.on("POST", spacesPath, () => json(201, { space: createdSpace }));

    const res = (await t.client.call("homeLayout.createSpace", {
      workspace: wsId,
      name: "Work",
    })) as HomeSpace;
    await t.time.pass(50);
    expect(res.id).toBe("hsp_work");
    expect(view().spaces.map((s) => s.id)).toEqual(["hsp_default", "hsp_work"]);
    expect(view().activeSpaceId).toBe("hsp_work");

    t.api.on("POST", spacesPath, () => json(500, { error: "boom" }));
    await expect(
      t.client.call("homeLayout.createSpace", { workspace: wsId, name: "FailSpace" })
    ).rejects.toThrow();
    await t.time.pass(50);
    expect(view().spaces.map((s) => s.id)).toEqual(["hsp_default", "hsp_work"]);
  });

  it("saves persistent widget records and syncs them into the reactive view", async () => {
    const t = await openWithStream([sampleWidget]);

    const updatedWidget: HomeWidget = {
      ...sampleWidget,
      revision: 2,
      state_json: { step: 2 },
      records: [
        { widget_id: "hwg_1", key: "step", value: 2, updated_at: 2000, by: "usr_1" },
      ],
    };
    t.api.on("PUT", `${widgetsPath}/hwg_1/records`, () =>
      json(200, { widget: updatedWidget, records: updatedWidget.records })
    );

    const saved = (await t.client.call("homeLayout.saveWidgetState", {
      workspace: wsId,
      widgetId: "hwg_1",
      records: { step: 2 },
    })) as HomeWidget;
    await t.time.pass(50);
    expect(saved.records).toHaveLength(1);
    expect(t.view().widgets[0]!.records[0]!.value).toBe(2);
  });

  it("reconnect snapshot replaces local layout even if revision decreased", async () => {
    const t = await openWithStream(
      [sampleWidget, { ...sampleWidget, id: "hwg_2", revision: 50 }],
      50
    );
    t.api.open(eventsPath)!.end();
    await t.time.pass(5000);
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 1,
      spaces: [defaultSpace],
      widgets: [sampleWidget],
    });
    await t.time.pass(100);
    expect(t.view().widgets.map((w) => w.id)).toEqual(["hwg_1"]);
  });

  it("a failed update rolls back only that widget and preserves concurrently pinned widgets", async () => {
    const t = await openWithStream([sampleWidget]);
    t.api.on("PATCH", `${widgetsPath}/hwg_1`, () => json(500, { error: "boom" }));
    t.api.on("POST", widgetsPath, () =>
      json(201, {
        widget: {
          ...sampleWidget,
          id: "hwg_2",
          title: "B",
          revision: 2,
          sort_order: 1,
        },
      })
    );
    const release = t.api.hold("PATCH", `${widgetsPath}/hwg_1`);
    const a = t.client
      .call("homeLayout.updateWidget", {
        workspace: wsId,
        widgetId: "hwg_1",
        patch: { title: "A2" },
      })
      .then(
        () => "ok",
        () => "failed"
      );
    await t.time.pass(10);
    await t.client.call("homeLayout.pinWidget", {
      workspace: wsId,
      kind: "custom_ui",
      title: "B",
    });
    await t.time.pass(100);
    expect(
      t
        .view()
        .widgets.map((w) => w.id)
        .toSorted()
    ).toEqual(["hwg_1", "hwg_2"]);
    release();
    expect(await a).toBe("failed");
    await t.time.pass(100);
    expect(
      t
        .view()
        .widgets.map((w) => w.id)
        .toSorted()
    ).toEqual(["hwg_1", "hwg_2"]);
    expect(t.view().widgets.find((w) => w.id === "hwg_1")!.title).toBe("Morning Brief");
  });

  it("queues rapid concurrent saves on the same widget without rejecting in-flight input", async () => {
    const t = await openWithStream([sampleWidget]);
    t.api.on("PUT", `${widgetsPath}/hwg_1/records`, () =>
      json(200, { widget: { ...sampleWidget, revision: 2 }, records: [] })
    );
    const release = t.api.hold("PUT", `${widgetsPath}/hwg_1/records`);
    const save = (records: Record<string, unknown>) =>
      t.client
        .call("homeLayout.saveWidgetState", {
          workspace: wsId,
          widgetId: "hwg_1",
          records,
        })
        .then(
          () => "ok",
          (e: Error) => `rejected: ${e.message}`
        );
    const first = save({ name: "x" });
    await t.time.pass(10);
    const second = save({ phone: "1" });
    await t.time.pass(10);
    release();
    expect([await first, await second]).toEqual(["ok", "ok"]);
  });

  it("gracefully degrades unknown future widget kind instead of failing layout parse", async () => {
    const t = setup(new FakeHost(), true);
    const view = t.watch<HomeLayoutValue>(topic);
    await t.time.pass(100);
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 1,
      spaces: [defaultSpace],
      widgets: [{ ...sampleWidget, kind: "future_widget_v9" }],
    });
    await t.time.pass(50);
    expect(view().loaded).toBe(true);
    expect(view().widgets[0]!.kind).toBe("custom_ui");
  });

  it("queued same-field saves keep the newer typed value when the first response lands", async () => {
    const t = await openWithStream([sampleWidget]);
    const put = `${widgetsPath}/hwg_1/records`;
    let n = 0;
    t.api.on("PUT", put, () => {
      n++;
      const r = [rec("name", n === 1 ? "a" : "ab")];
      return json(200, {
        widget: { ...sampleWidget, revision: 1 + n, records: r },
        records: r,
      });
    });
    const save = (records: Record<string, unknown>) =>
      t.client
        .call("homeLayout.saveWidgetState", {
          workspace: wsId,
          widgetId: "hwg_1",
          records,
        })
        .then(
          () => "ok",
          () => "failed"
        );
    const val = (k: string) =>
      t.view().widgets[0]!.records.find((r) => r.key === k)?.value;

    const r1 = t.api.hold("PUT", put);
    const a = save({ name: "a" });
    await t.time.pass(20);
    const b = save({ name: "ab" });
    await t.time.pass(50);
    expect(val("name")).toBe("ab");
    const r2 = t.api.hold("PUT", put);
    r1();
    expect(await a).toBe("ok");
    await t.time.pass(100);
    const during = val("name");
    r2();
    expect(await b).toBe("ok");
    await t.time.pass(100);
    expect({ during, end: val("name") }).toEqual({ during: "ab", end: "ab" });
  });

  it("queued different-field saves keep the second field while the first response lands", async () => {
    const t = await openWithStream([sampleWidget]);
    const put = `${widgetsPath}/hwg_1/records`;
    let n = 0;
    t.api.on("PUT", put, () => {
      n++;
      const records =
        n === 1 ? [rec("name", "x")] : [rec("name", "x"), rec("phone", "1")];
      return json(200, {
        widget: { ...sampleWidget, revision: 1 + n, records },
        records,
      });
    });
    const save = (records: Record<string, unknown>) =>
      t.client
        .call("homeLayout.saveWidgetState", {
          workspace: wsId,
          widgetId: "hwg_1",
          records,
        })
        .then(
          () => "ok",
          () => "failed"
        );
    const val = (k: string) =>
      t.view().widgets[0]!.records.find((r) => r.key === k)?.value;

    const r1 = t.api.hold("PUT", put);
    const a = save({ name: "x" });
    await t.time.pass(20);
    const b = save({ phone: "1" });
    await t.time.pass(50);
    const r2 = t.api.hold("PUT", put);
    r1();
    await a;
    await t.time.pass(100);
    const during = val("phone");
    r2();
    await b;
    await t.time.pass(100);
    expect({ during, end: val("phone") }).toEqual({ during: "1", end: "1" });
  });

  it("two consecutive failed record saves restore the last confirmed value", async () => {
    const put = `${widgetsPath}/hwg_1/records`;
    const t = await openWithStream([
      { ...sampleWidget, records: [rec("name", "saved")] },
    ]);
    t.api.on("PUT", put, () => json(500, { error: "boom" }));
    const save = (records: Record<string, unknown>) =>
      t.client
        .call("homeLayout.saveWidgetState", {
          workspace: wsId,
          widgetId: "hwg_1",
          records,
        })
        .then(
          () => "ok",
          () => "failed"
        );
    const r1 = t.api.hold("PUT", put);
    const a = save({ name: "one" });
    await t.time.pass(20);
    const b = save({ name: "two" });
    await t.time.pass(20);
    r1();
    expect([await a, await b]).toEqual(["failed", "failed"]);
    await t.time.pass(100);
    expect(t.view().widgets[0]!.records.find((r) => r.key === "name")?.value).toBe(
      "saved"
    );
  });

  it("two consecutive failed title edits restore the confirmed title", async () => {
    const t = await openWithStream([sampleWidget]);
    const path = `${widgetsPath}/hwg_1`;
    t.api.on("PATCH", path, () => json(500, { error: "boom" }));
    const r1 = t.api.hold("PATCH", path);
    const edit = (title: string) =>
      t.client
        .call("homeLayout.updateWidget", {
          workspace: wsId,
          widgetId: "hwg_1",
          patch: { title },
        })
        .then(
          () => "ok",
          () => "failed"
        );
    const a = edit("one");
    await t.time.pass(20);
    const b = edit("two");
    await t.time.pass(20);
    r1();
    expect([await a, await b]).toEqual(["failed", "failed"]);
    await t.time.pass(100);
    expect(t.view().widgets[0]!.title).toBe("Morning Brief");
  });

  it("an SSE Loop refresh landing during a failing resize survives the resize failure", async () => {
    const t = await openWithStream([sampleWidget]);
    const path = `${widgetsPath}/hwg_1`;
    t.api.on("PATCH", path, () => json(500, { error: "boom" }));
    const r1 = t.api.hold("PATCH", path);
    const a = t.client
      .call("homeLayout.updateWidget", {
        workspace: wsId,
        widgetId: "hwg_1",
        patch: { size: "large" },
      })
      .then(
        () => "ok",
        () => "failed"
      );
    await t.time.pass(20);
    const w = { ...sampleWidget, ui_ref: "ui_2", view_rev: 2, revision: 2 };
    t.api.open(eventsPath)!.named("layout_changed", {
      type: "widget.ui_refreshed",
      workspace_id: wsId,
      widget: w,
      widget_id: "hwg_1",
      revision: 2,
    });
    await t.time.pass(100);
    expect(t.view().widgets[0]!.ui_ref).toBe("ui_2");
    r1();
    expect(await a).toBe("failed");
    await t.time.pass(100);
    expect(t.view().widgets[0]!.ui_ref).toBe("ui_2");
  });

  it("a double click on createSpace creates only one Space", async () => {
    const t = await openWithStream([]);
    let n = 0;
    t.api.on("POST", spacesPath, () =>
      json(201, {
        space: {
          ...defaultSpace,
          id: `hsp_${++n}`,
          name: "Work",
          is_default: false,
          sort_order: n,
        },
      })
    );
    const mk = () =>
      t.client.call("homeLayout.createSpace", { workspace: wsId, name: "Work" }).then(
        () => "ok",
        () => "refused"
      );
    const r = await Promise.all([mk(), mk()]);
    await t.time.pass(100);
    expect({ r, posts: n }).toEqual({ r: ["ok", "refused"], posts: 1 });
  });

  it("stale PATCH response (rev 2) does not overwrite newer SSE widget.updated (rev 3)", async () => {
    const t = await openWithStream([sampleWidget]);
    const path = `${widgetsPath}/hwg_1`;
    t.api.on("PATCH", path, () =>
      json(200, {
        widget: { ...sampleWidget, title: "Old Patch", revision: 2 },
      })
    );
    const releasePatch = t.api.hold("PATCH", path);
    const req = t.client.call("homeLayout.updateWidget", {
      workspace: wsId,
      widgetId: "hwg_1",
      patch: { title: "Old Patch" },
    });
    await t.time.pass(20);

    // Newer SSE rev 3 arrives while PATCH rev 2 is still in flight
    t.api.open(eventsPath)!.named("layout_changed", {
      type: "widget.updated",
      workspace_id: wsId,
      widget: { ...sampleWidget, title: "Newer SSE", revision: 3 },
      widget_id: "hwg_1",
      revision: 3,
    });
    await t.time.pass(50);

    releasePatch();
    await req;
    await t.time.pass(100);
    expect(t.view().widgets[0]!.title).toBe("Newer SSE");
    expect(t.view().widgets[0]!.revision).toBe(3);
  });

  it("stale reorderWidgets response (rev 2) does not overwrite newer SSE widget.updated (rev 3)", async () => {
    const t = await openWithStream([sampleWidget]);
    const reorderPath = `${widgetsPath}/reorder`;
    t.api.on("POST", reorderPath, () =>
      json(200, {
        widgets: [
          { ...sampleWidget, sort_order: 2, title: "Stale Reorder", revision: 2 },
        ],
      })
    );
    const releaseReorder = t.api.hold("POST", reorderPath);
    const req = t.client.call("homeLayout.reorderWidgets", {
      workspace: wsId,
      items: [{ id: "hwg_1", spaceId: "hsp_default", sortOrder: 2 }],
    });
    await t.time.pass(20);

    t.api.open(eventsPath)!.named("layout_changed", {
      type: "widget.updated",
      workspace_id: wsId,
      widget: { ...sampleWidget, sort_order: 5, title: "Newer SSE", revision: 3 },
      widget_id: "hwg_1",
      revision: 3,
    });
    await t.time.pass(50);

    releaseReorder();
    await req;
    await t.time.pass(100);
    expect(t.view().widgets[0]!.title).toBe("Newer SSE");
    expect(t.view().widgets[0]!.sort_order).toBe(5);
    expect(t.view().widgets[0]!.revision).toBe(3);
  });

  it("out-of-order SSE space.updated (rev 3 then rev 2) keeps rev 3", async () => {
    const t = await openWithStream([]);
    const stream = t.api.open(eventsPath)!;
    stream.named("layout_changed", {
      type: "space.updated",
      workspace_id: wsId,
      space: { ...defaultSpace, name: "Rev 3", revision: 3 },
      space_id: defaultSpace.id,
      revision: 3,
    });
    stream.named("layout_changed", {
      type: "space.updated",
      workspace_id: wsId,
      space: { ...defaultSpace, name: "Rev 2", revision: 2 },
      space_id: defaultSpace.id,
      revision: 2,
    });
    await t.time.pass(100);
    expect(t.view().spaces[0]!.name).toBe("Rev 3");
    expect(t.view().spaces[0]!.revision).toBe(3);
  });

  it("SSE space.deleted appends migrated widgets after existing default-space widgets", async () => {
    const workSpace: HomeSpace = {
      ...defaultSpace,
      id: "hsp_work",
      name: "Work",
      is_default: false,
      sort_order: 1,
    };
    const defWidget: HomeWidget = { ...sampleWidget, id: "hwg_def", sort_order: 2 };
    const workWidget: HomeWidget = {
      ...sampleWidget,
      id: "hwg_work",
      space_id: "hsp_work",
      sort_order: 0,
    };

    const t = setup(new FakeHost(), true);
    const view = t.watch<HomeLayoutValue>(topic);
    await t.time.pass(100);
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 2,
      spaces: [defaultSpace, workSpace],
      widgets: [defWidget, workWidget],
      dismissed_builtin_types: [],
    });
    await t.time.pass(100);

    t.api.open(eventsPath)!.named("layout_changed", {
      type: "space.deleted",
      workspace_id: wsId,
      space_id: "hsp_work",
      moved_to_space_id: "hsp_default",
      moved_widget_ids: ["hwg_work"],
      revision: 3,
    });
    await t.time.pass(100);

    const moved = view().widgets.find((w) => w.id === "hwg_work")!;
    expect(moved.space_id).toBe("hsp_default");
    expect(moved.sort_order).toBe(3);
  });

  it("SSE 403 clears in-memory rows, wipes cold cache, and stops reconnecting", async () => {
    const host = new FakeHost();
    const t = setup(host, true);
    const view = t.watch<HomeLayoutValue>(topic);
    await t.time.pass(100);
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 1,
      spaces: [defaultSpace],
      widgets: [sampleWidget],
      dismissed_builtin_types: [],
    });
    await t.time.pass(50);
    expect(view().spaces).toHaveLength(1);
    expect(view().widgets).toHaveLength(1);

    // Revoke membership: close existing stream and return 403 on reconnect
    t.api.onStream(eventsPath, 403);
    t.api.open(eventsPath)!.end();
    await t.time.pass(2_000);

    expect(view().spaces).toEqual([]);
    expect(view().widgets).toEqual([]);
    expect(view().loaded).toBe(false);
    expect(view().failure).toBe("unavailable");

    // Advance well past backoff to confirm reconnect loop stopped (no new stream opened)
    await t.time.pass(10_000);
    expect(t.api.open(eventsPath)).toBeUndefined();

    // Cold cache was wiped: a fresh core on the same host does not hydrate stale rows
    const t2 = setup(host, false);
    t2.api.on("GET", eventsPath, () => json(403, { error: "forbidden" }));
    const view2 = t2.watch<HomeLayoutValue>(topic);
    await t2.time.pass(50);
    expect(view2().spaces).toEqual([]);
    expect(view2().widgets).toEqual([]);
  });

  it("pinWidget forwards optional sortOrder and col to POST /widgets and optimistic state", async () => {
    const t = await openWithStream([sampleWidget]);
    let capturedBody: Record<string, unknown> | undefined;
    t.api.on("POST", widgetsPath, (req) => {
      capturedBody = req.body as Record<string, unknown>;
      return json(201, {
        widget: {
          ...sampleWidget,
          id: "hwg_placed",
          sort_order: 2,
          col: 1,
          revision: 2,
        },
      });
    });

    const created = (await t.client.call("homeLayout.pinWidget", {
      workspace: wsId,
      spaceId: "hsp_default",
      kind: "custom_ui",
      size: "regular",
      sortOrder: 2,
      col: 1,
      title: "Placed Card",
    })) as HomeWidget;

    expect(capturedBody?.sort_order).toBe(2);
    expect(capturedBody?.col).toBe(1);
    expect(created.sort_order).toBe(2);
    expect(created.col).toBe(1);
    await t.time.pass(100);
    expect(t.view().widgets.find((w) => w.id === "hwg_placed")?.col).toBe(1);
  });
});
