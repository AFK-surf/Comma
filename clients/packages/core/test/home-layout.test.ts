import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type {
  HomeLayoutValue,
  HomeSpace,
  HomeWidget,
  ProfileValue,
} from "../src/contract.ts";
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
  size: "small",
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
  it("refreshes the Home card and its button request once per language change", async () => {
    const t = setup();
    const view = t.watch<HomeLayoutValue>(topic);
    await t.time.pass(100);
    let count = 0;
    for (const locale of ["en", "zh-CN", "en"]) {
      await t.client.call("chat.locale", { locale });
      await t.time.pass(100);
      if (count > 0)
        expect(view().widgets[0]?.title).toBe(locale === "en" ? "收件箱" : "Inbox");
      const stream = t.api.open(eventsPath)!;
      const requests = t.api.requests.filter((r) => r.path === eventsPath);
      expect(requests).toHaveLength(++count);
      expect(requests.at(-1)?.headers).toContainEqual(["accept-language", locale]);
      const title = locale === "en" ? "Inbox" : "收件箱";
      const label = locale === "en" ? "Update now" : "立即更新";
      const request = locale === "en" ? "Read mail" : "阅读邮件";
      const button = { type: "button", label, action: { request } };
      const ui_payload = { version: 5, view: { children: [button] } };
      stream.named("snapshot", {
        workspace_id: wsId,
        revision: 1,
        spaces: [defaultSpace],
        widgets: [{ ...sampleWidget, title, ui_payload }],
      });
      await t.time.pass(50);
      expect(view().widgets[0]).toMatchObject({ title, ui_payload });
      await t.client.call("chat.locale", { locale });
      await t.time.pass(50);
      expect(t.api.open(eventsPath)).toBe(stream);
    }
  });

  it("keeps Home on the saved language until the profile PATCH succeeds", async () => {
    const t = setup();
    const path = "/v1/comma/me/profile";
    const account = { id: "usr_1", email: "lin@example.com", locale: "en" };
    t.api.on("GET", path, account);
    const view = t.watch<HomeLayoutValue>(topic);
    await t.time.pass(100);
    const firstReader = t.api.open(eventsPath);
    const profile = t.watch<ProfileValue>({ topic: "profile" });
    await t.time.pass(100);
    expect(t.api.open(eventsPath)).toBe(firstReader);
    const snapshot = (saved: string) => {
      const title = saved === "en" ? "Inbox" : "收件箱";
      const request = saved === "en" ? "Read mail" : "阅读邮件";
      const label = saved === "en" ? "Update now" : "立即更新";
      const ui_payload = {
        version: 5,
        view: { children: [{ type: "button", label, action: { request } }] },
      };
      t.api.open(eventsPath)!.named("snapshot", {
        workspace_id: wsId,
        revision: 1,
        spaces: [defaultSpace],
        widgets: [{ ...sampleWidget, title, ui_payload }],
      });
    };
    snapshot(account.locale);
    await t.time.pass(50);
    const original = t.api.open(eventsPath);
    const saved = { ...account, locale: "zh-CN" };
    t.api.on("PATCH", path, saved);
    const release = t.api.hold("PATCH", path);
    const result = t.client.call("profile.update", { locale: saved.locale });
    await t.time.pass(50);
    const optimistic = profile().profile?.locale;
    expect(optimistic).toBe("zh-CN");
    await t.client.call("chat.locale", { locale: optimistic });
    await t.time.pass(50);
    expect(t.api.open(eventsPath)).toBe(original);
    const cache = () =>
      t.core.session.current()?.doc<{ locale: string }>(`homeLayout:${wsId}`)?.value;
    expect(cache()?.locale).toBe("en");
    release();
    await result;
    await t.time.pass(50);
    expect(t.api.open(eventsPath)).not.toBe(original);
    expect(view().widgets[0]?.title).toBe("Inbox");
    expect(cache()).toBeUndefined();
    snapshot(saved.locale);
    await t.time.pass(50);
    expect(view().widgets[0]).toMatchObject({
      title: "收件箱",
      ui_payload: {
        view: { children: [{ label: "立即更新", action: { request: "阅读邮件" } }] },
      },
    });
    expect(cache()?.locale).toBe("zh-CN");
    expect(t.api.requests.filter((r) => r.path === eventsPath)).toHaveLength(2);
  });

  it("asks for nothing of Home until a window shows it", async () => {
    const t = setup();
    await t.time.pass(120_000);
    expect(t.api.requests.filter(({ path }) => path.includes("/home"))).toEqual([]);
    t.watch<HomeLayoutValue>(topic);
    await t.time.pass(100);
    expect(t.api.requests.some(({ path }) => path.includes("/home"))).toBe(true);
  });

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

  it("reconnect snapshot replaces local layout when revision does not regress", async () => {
    const t = await openWithStream(
      [sampleWidget, { ...sampleWidget, id: "hwg_2", revision: 50 }],
      50
    );
    t.api.open(eventsPath)!.end();
    await t.time.pass(5000);
    // A regressive snapshot (revision 1 < 50) is dropped by the watermark gate.
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 1,
      spaces: [defaultSpace],
      widgets: [sampleWidget],
    });
    await t.time.pass(100);
    expect(t.view().widgets.map((w) => w.id)).toEqual(["hwg_1", "hwg_2"]);

    // A non-regressive reconnect snapshot (revision 51 >= 50) replaces the layout.
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 51,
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
    const b = t.client.call("homeLayout.pinWidget", {
      workspace: wsId,
      kind: "custom_ui",
      title: "B",
    });
    await t.time.pass(100);
    // Both the in-flight update and the queued optimistic pin are visible immediately.
    expect(t.view().widgets).toHaveLength(2);
    release();
    expect(await a).toBe("failed");
    await b;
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
    await t.time.pass(50);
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
    await t.time.pass(50);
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
    await t.time.pass(50);
    const b = save({ name: "two" });
    await t.time.pass(50);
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
    await t.time.pass(50);
    const b = edit("two");
    await t.time.pass(50);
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
    await t.time.pass(50);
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

  it("a removed widget of Home's own is dismissed at once, here and from elsewhere, so nothing places it again", async () => {
    const own = (id: string, type: string): HomeWidget => ({
      ...sampleWidget,
      id,
      kind: "builtin",
      ui_ref: null,
      builtin_type: type,
    });
    const t = await openWithStream([
      own("hwg_meetings", "meetings"),
      own("hwg_collabs", "collabs"),
    ]);
    t.api.on("DELETE", `${widgetsPath}/hwg_meetings`, () =>
      json(200, { deleted: true, widget_id: "hwg_meetings" })
    );
    const removed = t.client.call("homeLayout.removeWidget", {
      workspace: wsId,
      widgetId: "hwg_meetings",
    });
    await t.time.pass(100);
    await removed;
    expect(t.view()).toMatchObject({
      widgets: [{ id: "hwg_collabs" }],
      dismissedBuiltinTypes: ["meetings"],
    });

    t.api.open(eventsPath)!.named("changed", {
      type: "widget.deleted",
      workspace_id: wsId,
      widget_id: "hwg_collabs",
      revision: 3,
    });
    await t.time.pass(100);
    expect(t.view()).toMatchObject({
      widgets: [],
      dismissedBuiltinTypes: ["meetings", "collabs"],
    });
  });

  it("pins a widget as off Home in one request", async () => {
    const t = await openWithStream([]);
    const bodies: unknown[] = [];
    t.api.on("POST", widgetsPath, (request) => {
      bodies.push(request.body);
      return json(201, {
        widget: {
          ...sampleWidget,
          id: "hwg_own",
          kind: "builtin",
          builtin_type: "meetings",
          phase: "archived",
        },
      });
    });
    const pinned = t.client.call("homeLayout.pinWidget", {
      workspace: wsId,
      id: "hwg_own",
      kind: "builtin",
      builtinType: "meetings",
      phase: "archived",
    });
    await t.time.pass(100);
    await pinned;
    expect(bodies).toHaveLength(1);
    expect(JSON.stringify(bodies[0])).toContain("archived");
    expect(t.view().widgets).toMatchObject([{ id: "hwg_own", phase: "archived" }]);
  });

  it("puts a widget back in its own place in the one request that pins it", async () => {
    const t = await openWithStream([
      { ...sampleWidget, id: "hwg_after", sort_order: 5 },
    ]);
    const bodies: Record<string, unknown>[] = [];
    let answer: (() => void) | undefined;
    const answered = new Promise<void>((resolve) => (answer = resolve));
    t.api.on("POST", widgetsPath, async (request) => {
      bodies.push(request.body as Record<string, unknown>);
      await answered;
      return json(201, {
        widget: { ...sampleWidget, sort_order: 3, col: 1, revision: 9 },
      });
    });
    const pinned = t.client.call("homeLayout.pinWidget", {
      workspace: wsId,
      id: "hwg_1",
      kind: "custom_ui",
      sortOrder: 3,
      col: 1,
      stateJson: { kept: true },
    });
    await t.time.pass(100);
    // There at once, not under all the others until the store answers.
    expect(t.view().widgets).toMatchObject([
      { id: "hwg_1", sort_order: 3, col: 1 },
      { id: "hwg_after" },
    ]);
    answer!();
    await t.time.pass(100);
    await pinned;
    expect(bodies).toHaveLength(1);
    expect(bodies[0]).toMatchObject({
      sort_order: 3,
      col: 1,
      state_json: { kept: true },
    });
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
    await t.time.pass(50);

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
    await t.time.pass(50);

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
    await t.time.pass(35_000);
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
      size: "small",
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

  it("never drops SSE snapshot during an in-flight mutation and keeps newer committed & pending entities", async () => {
    const t = await openWithStream([sampleWidget], 1);
    t.api.on("POST", widgetsPath, () =>
      json(201, {
        widget: {
          ...sampleWidget,
          id: "hwg_local",
          title: "Local",
          revision: 5,
          sort_order: 1,
        },
      })
    );
    t.api.on("PATCH", `${widgetsPath}/hwg_1`, () =>
      json(200, {
        widget: { ...sampleWidget, title: "Renamed", revision: 6 },
      })
    );

    // Commit a local widget at rev 5, then hold a PATCH on hwg_1.
    await t.client.call("homeLayout.pinWidget", {
      workspace: wsId,
      id: "hwg_local",
      kind: "custom_ui",
      title: "Local",
    });
    const release = t.api.hold("PATCH", `${widgetsPath}/hwg_1`);
    const patchDone = t.client.call("homeLayout.updateWidget", {
      workspace: wsId,
      widgetId: "hwg_1",
      patch: { title: "Renamed" },
    });
    await t.time.pass(10);

    // A non-regressive SSE snapshot at rev 5 arrives while PATCH is in flight;
    // it carries a remote widget hwg_remote alongside hwg_local.
    const localWidget: HomeWidget = {
      ...sampleWidget,
      id: "hwg_local",
      title: "Local",
      revision: 5,
      sort_order: 1,
    };
    const remoteWidget: HomeWidget = {
      ...sampleWidget,
      id: "hwg_remote",
      title: "Remote",
      revision: 5,
      sort_order: 2,
    };
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 5,
      spaces: [defaultSpace],
      widgets: [sampleWidget, localWidget, remoteWidget],
      dismissed_builtin_types: [],
    });
    await t.time.pass(50);

    // Snapshot was NOT dropped during in-flight mutation: remoteWidget and hwg_local are
    // present, and the pending optimistic rename on hwg_1 is re-projected on top.
    expect(
      t
        .view()
        .widgets.map((w) => w.id)
        .toSorted()
    ).toEqual(["hwg_1", "hwg_local", "hwg_remote"]);
    expect(t.view().widgets.find((w) => w.id === "hwg_1")?.title).toBe("Renamed");

    release();
    await patchDone;
    await t.time.pass(50);
    expect(t.view().widgets.find((w) => w.id === "hwg_1")?.title).toBe("Renamed");
  });

  it("prevents deleted widgets from resurrecting via queued PUT /records or stale SSE", async () => {
    const t = await openWithStream([sampleWidget], 1);
    let putCalls = 0;
    t.api.on("PUT", `${widgetsPath}/hwg_1/records`, () => {
      putCalls += 1;
      return json(200, {
        widget: { ...sampleWidget, revision: 2, records: [rec("a", 1)] },
        records: [rec("a", 1)],
      });
    });
    t.api.on("DELETE", `${widgetsPath}/hwg_1`, () =>
      json(200, { deleted: true, widget_id: "hwg_1", revision: 3 })
    );

    const releasePut = t.api.hold("PUT", `${widgetsPath}/hwg_1/records`);
    const save1 = t.client
      .call("homeLayout.saveWidgetState", {
        workspace: wsId,
        widgetId: "hwg_1",
        records: { a: 1 },
      })
      .catch(() => null);
    await t.time.pass(10);
    // Queue removeWidget while first PUT is in flight, then another save after remove.
    const del = t.client.call("homeLayout.removeWidget", {
      workspace: wsId,
      widgetId: "hwg_1",
    });
    const save2 = t.client
      .call("homeLayout.saveWidgetState", {
        workspace: wsId,
        widgetId: "hwg_1",
        records: { a: 2 },
      })
      .catch(() => null);

    releasePut();
    await Promise.all([save1, save2, del]);
    await t.time.pass(400);

    // Deleted widget must stay gone; second save must not resurrect it.
    expect(t.view().widgets).toEqual([]);
    expect(putCalls).toBe(1);

    // A stale SSE widget.updated at revision <= 3 must also be ignored by the tombstone.
    t.api.open(eventsPath)!.named("layout_changed", {
      type: "widget.updated",
      workspace_id: wsId,
      widget: { ...sampleWidget, revision: 2 },
      revision: 2,
    });
    await t.time.pass(50);
    expect(t.view().widgets).toEqual([]);
  });

  it("distinguishes records: undefined (preserve) from records: [] (explicit clear)", async () => {
    const withRecords: HomeWidget = {
      ...sampleWidget,
      revision: 2,
      records: [rec("k", "v")],
    };
    const t = await openWithStream([withRecords], 2);
    expect(t.view().widgets[0]!.records).toEqual([rec("k", "v")]);

    // Update without records field: preserves existing records.
    const { records: _omitted, ...withoutRecords } = withRecords;
    t.api.open(eventsPath)!.named("layout_changed", {
      type: "widget.updated",
      workspace_id: wsId,
      widget: { ...withoutRecords, title: "Updated Title", revision: 3 },
      revision: 3,
    });
    await t.time.pass(50);
    expect(t.view().widgets[0]!.title).toBe("Updated Title");
    expect(t.view().widgets[0]!.records).toEqual([rec("k", "v")]);

    // Update with explicit records: []: clears existing records.
    t.api.open(eventsPath)!.named("layout_changed", {
      type: "widget.updated",
      workspace_id: wsId,
      widget: { ...withRecords, title: "Cleared", records: [], revision: 4 },
      revision: 4,
    });
    await t.time.pass(50);
    expect(t.view().widgets[0]!.title).toBe("Cleared");
    expect(t.view().widgets[0]!.records).toEqual([]);
  });

  it("removes restored builtin_type from dismissedBuiltinTypes on pinWidget", async () => {
    const t = setup(new FakeHost(), true);
    const view = t.watch<HomeLayoutValue>(topic);
    await t.time.pass(100);
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 2,
      spaces: [defaultSpace],
      widgets: [],
      dismissed_builtin_types: ["meetings", "collabs"],
    });
    await t.time.pass(50);
    expect(view().dismissedBuiltinTypes).toEqual(["meetings", "collabs"]);

    t.api.on("POST", widgetsPath, () =>
      json(201, {
        widget: {
          ...sampleWidget,
          id: "hwg_meetings",
          kind: "builtin",
          builtin_type: "meetings",
          revision: 3,
        },
      })
    );
    await t.client.call("homeLayout.pinWidget", {
      workspace: wsId,
      id: "hwg_meetings",
      kind: "builtin",
      builtinType: "meetings",
    });
    await t.time.pass(50);
    expect(view().dismissedBuiltinTypes).toEqual(["collabs"]);
  });

  it("does not overwrite local persistence cache before loaded === true", async () => {
    const host = new FakeHost();
    // Open with stream held so snapshot has not arrived yet (loaded === false).
    const t1 = setup(host, true);
    const view1 = t1.watch<HomeLayoutValue>(topic);
    await t1.time.pass(50);
    expect(view1().loaded).toBe(false);

    // A mutation committed before the first snapshot must not persist an incomplete
    // (loaded === false) confirmed layout to local storage.
    t1.api.on("POST", widgetsPath, () =>
      json(201, {
        widget: { ...sampleWidget, id: "hwg_early", revision: 2 },
      })
    );
    await t1.client.call("homeLayout.pinWidget", {
      workspace: wsId,
      id: "hwg_early",
      kind: "custom_ui",
      title: "Early",
    });
    await t1.time.pass(50);
    expect(view1().loaded).toBe(false);
    t1.client.close();

    // Reopening on the same host sees no incomplete cached layout persisted.
    const t2 = setup(host, true);
    const view2 = t2.watch<HomeLayoutValue>(topic);
    await t2.time.pass(50);
    expect(view2().loaded).toBe(false);
    expect(view2().widgets).toEqual([]);
  });

  it("drops regressive SSE/GET snapshots whose revision trails confirmed and prevents dismissed builtins from resurrecting", async () => {
    const meetingsWidget: HomeWidget = {
      ...sampleWidget,
      id: "hwg_meetings",
      kind: "builtin",
      builtin_type: "meetings",
      revision: 3,
    };
    const t = await openWithStream([meetingsWidget], 3);
    t.api.on("DELETE", `${widgetsPath}/hwg_meetings`, () =>
      json(200, { deleted: true, widget_id: "hwg_meetings", revision: 4 })
    );
    await t.client.call("homeLayout.removeWidget", {
      workspace: wsId,
      widgetId: "hwg_meetings",
    });
    await t.time.pass(50);
    expect(t.view().revision).toBe(4);
    expect(t.view().widgets).toEqual([]);
    expect(t.view().dismissedBuiltinTypes).toEqual(["meetings"]);

    // A regressive snapshot (revision 2 < confirmed 4) must be dropped completely.
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 2,
      spaces: [{ ...defaultSpace, name: "Stale Home", revision: 2 }],
      widgets: [meetingsWidget],
      dismissed_builtin_types: [],
    });
    await t.time.pass(50);
    expect(t.view().revision).toBe(4);
    expect(t.view().spaces[0]!.name).toBe("Home");
    expect(t.view().widgets).toEqual([]);
    expect(t.view().dismissedBuiltinTypes).toEqual(["meetings"]);

    // Even a same-revision snapshot missing `meetings` in dismissed_builtin_types must not resurrect it.
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 4,
      spaces: [defaultSpace],
      widgets: [],
      dismissed_builtin_types: [],
    });
    await t.time.pass(50);
    expect(t.view().dismissedBuiltinTypes).toContain("meetings");
  });

  it("forwards uiPayload in homeLayout.updateWidget", async () => {
    const t = await openWithStream([sampleWidget], 1);
    let capturedBody: Record<string, unknown> | undefined;
    t.api.on("PATCH", `${widgetsPath}/hwg_1`, (req) => {
      capturedBody = req.body as Record<string, unknown>;
      return json(200, {
        widget: {
          ...sampleWidget,
          phase: "pinned",
          ui_payload: capturedBody.ui_payload,
          revision: 2,
        },
      });
    });
    const payload = { version: 5, view: { type: "surface", title: "Rates" } };
    await t.client.call("homeLayout.updateWidget", {
      workspace: wsId,
      widgetId: "hwg_1",
      patch: { phase: "pinned", uiRef: "ui_1", uiPayload: payload },
    });
    expect(capturedBody?.ui_payload).toEqual(payload);
    await t.time.pass(50);
    expect(t.view().widgets[0]?.ui_payload).toEqual(payload);
  });

  const sendLayoutEvent = async (
    t: Awaited<ReturnType<typeof openWithStream>>,
    type: string,
    revision: number,
    data: Record<string, unknown> = {}
  ) => {
    t.api.open(eventsPath)!.named("layout_changed", {
      workspace_id: wsId,
      widget_id: sampleWidget.id,
      type,
      revision,
      ...data,
    });
    await t.time.pass(50);
  };

  it("ignores stale widget.deleted after an undo restore at a higher revision", async () => {
    const t = await openWithStream([sampleWidget]);
    await sendLayoutEvent(t, "widget.deleted", 2);
    expect(t.view().widgets).toHaveLength(0);
    await sendLayoutEvent(t, "widget.created", 3, {
      widget: { ...sampleWidget, revision: 3 },
    });
    expect(t.view().widgets[0]?.revision).toBe(3);
    await sendLayoutEvent(t, "widget.deleted", 2);
    expect(t.view().widgets.map((w) => w.revision)).toEqual([3]);
  });

  for (const binding of ["loop_id", "schedule_id"] as const) {
    it(`preserves loop dismissal on rejected stale refresh (${binding})`, async () => {
      const card: HomeWidget = {
        ...sampleWidget,
        [binding]: "source",
        source_conversation_id: "task_a",
      };
      const t = await openWithStream([card]);
      await sendLayoutEvent(t, "widget.deleted", 3);
      expect(t.view().dismissedLoopConversationIds).toEqual(["task_a"]);
      await sendLayoutEvent(t, "widget.ui_refreshed", 2, {
        widget: { ...card, revision: 2 },
      });
      expect(t.view().widgets).toEqual([]);
      expect(t.view().dismissedLoopConversationIds).toEqual(["task_a"]);
    });
  }

  it("keeps widgets absent from a newer snapshot from resurrecting on stale updates", async () => {
    const t = await openWithStream([sampleWidget]);
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 4,
      spaces: [defaultSpace],
      widgets: [],
    });
    await t.time.pass(50);
    expect(t.view().widgets).toEqual([]);
    await sendLayoutEvent(t, "widget.updated", 2, {
      widget: { ...sampleWidget, revision: 2 },
    });
    expect(t.view().widgets.map((w) => w.revision)).toEqual([]);
  });

  it("clears dismissedBuiltinTypes when a remote widget.created restores a builtin", async () => {
    const card: HomeWidget = {
      ...sampleWidget,
      kind: "builtin",
      builtin_type: "meetings",
      ui_ref: null,
    };
    const t = await openWithStream([card]);
    await sendLayoutEvent(t, "widget.deleted", 2);
    expect(t.view().dismissedBuiltinTypes).toEqual(["meetings"]);
    await sendLayoutEvent(t, "widget.created", 3, {
      widget: { ...card, revision: 3 },
    });
    expect(t.view().widgets[0]?.revision).toBe(3);
    expect(t.view().dismissedBuiltinTypes).toEqual([]);
  });

  it("keeps a newer widget move intact when a delayed space.deleted arrives", async () => {
    const t = await openWithStream([]);
    const b: HomeSpace = { ...defaultSpace, id: "B", is_default: false, sort_order: 1 };
    const c: HomeSpace = { ...b, id: "C", sort_order: 2 };
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 1,
      spaces: [defaultSpace, b, c],
      widgets: [{ ...sampleWidget, space_id: "B" }],
    });
    await t.time.pass(50);
    await sendLayoutEvent(t, "widget.updated", 3, {
      widget: { ...sampleWidget, space_id: "C", revision: 3 },
    });
    expect(t.view().widgets[0]?.space_id).toBe("C");
    await sendLayoutEvent(t, "space.deleted", 2, {
      space_id: "B",
      moved_to_space_id: defaultSpace.id,
      moved_widget_ids: [sampleWidget.id],
    });
    expect(t.view().widgets[0]?.space_id).toBe("C");
  });

  for (const deleted of [false, true]) {
    it(
      deleted
        ? "prevents late POST widget response from overriding widget deletion"
        : "prevents late POST widget response from overriding placeholder fill",
      async () => {
        const t = await openWithStream([]);
        const draft: HomeWidget = {
          ...sampleWidget,
          revision: 2,
          phase: "working",
          ui_ref: null,
        };
        t.api.on("POST", widgetsPath, () => json(201, { widget: draft }));
        const release = t.api.hold("POST", widgetsPath);
        const pending = t.client.call("homeLayout.pinWidget", {
          workspace: wsId,
          id: draft.id,
          kind: "custom_ui",
          phase: "working",
        });
        await t.time.pass(50);
        await sendLayoutEvent(t, "widget.created", 2, { widget: draft });
        await sendLayoutEvent(
          t,
          deleted ? "widget.deleted" : "widget.updated",
          3,
          deleted ? {} : { widget: { ...sampleWidget, revision: 3, view_rev: 2 } }
        );
        release();
        await pending;
        await t.time.pass(100);
        expect(t.view().revision).toBe(3);
        expect(t.view().widgets.map((w) => w.phase)).toEqual(deleted ? [] : ["pinned"]);
      }
    );

    it(
      deleted
        ? "prevents late POST space response from overriding space deletion"
        : "prevents late POST space response from overriding space rename",
      async () => {
        const t = await openWithStream([]);
        const draft: HomeSpace = {
          ...defaultSpace,
          id: "hsp_travel",
          name: "Trip",
          sort_order: 1,
          revision: 2,
          is_default: false,
        };
        t.api.on("POST", spacesPath, () => json(201, { space: draft }));
        const release = t.api.hold("POST", spacesPath);
        const pending = t.client.call("homeLayout.createSpace", {
          workspace: wsId,
          id: draft.id,
          name: draft.name,
        });
        await t.time.pass(50);
        await sendLayoutEvent(t, "space.created", 2, { space: draft });
        await sendLayoutEvent(
          t,
          deleted ? "space.deleted" : "space.updated",
          3,
          deleted
            ? {
                space_id: draft.id,
                moved_to_space_id: defaultSpace.id,
                moved_widget_ids: [],
              }
            : { space: { ...draft, revision: 3, name: "Rome" } }
        );
        release();
        await pending;
        await t.time.pass(100);
        expect(t.view().revision).toBe(3);
        expect(t.view().spaces.map((s) => s.name)).toEqual(
          deleted ? ["Home"] : ["Home", "Rome"]
        );
      }
    );
  }

  it("selects the adjacent space on local and SSE space deletion", async () => {
    const t = await openWithStream([]);
    const b: HomeSpace = { ...defaultSpace, id: "B", is_default: false, sort_order: 1 };
    const c: HomeSpace = { ...b, id: "C", sort_order: 2 };
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 1,
      spaces: [defaultSpace, b, c],
      widgets: [],
    });
    await t.time.pass(50);
    await t.client.call("homeLayout.selectSpace", { workspace: wsId, spaceId: "B" });
    await t.time.pass(50);
    expect(t.view().activeSpaceId).toBe("B");
    t.api.on("DELETE", `${spacesPath}/B`, () =>
      json(200, {
        deleted: true,
        space_id: "B",
        moved_to_space_id: defaultSpace.id,
        moved_widget_ids: [],
        revision: 2,
      })
    );
    await t.client.call("homeLayout.deleteSpace", { workspace: wsId, spaceId: "B" });
    await t.time.pass(50);
    expect(t.view().spaces.map((s) => s.id)).toEqual([defaultSpace.id, "C"]);
    expect(t.view().activeSpaceId).toBe("C");

    // SSE deletion of the last space selects the previous neighbor.
    await sendLayoutEvent(t, "space.deleted", 3, {
      space_id: "C",
      moved_to_space_id: defaultSpace.id,
      moved_widget_ids: [],
    });
    expect(t.view().spaces.map((s) => s.id)).toEqual([defaultSpace.id]);
    expect(t.view().activeSpaceId).toBe(defaultSpace.id);
  });

  it("serializes queued POST and DELETE using the client widget id", async () => {
    const t = await openWithStream([]);
    const id = sampleWidget.id;
    const order: string[] = [];
    t.api.on("POST", widgetsPath, (r) => {
      order.push(`POST:${(r.body as { id?: string } | undefined)?.id}`);
      return json(201, { widget: { ...sampleWidget, revision: 2 } });
    });
    t.api.on("DELETE", `${widgetsPath}/${id}`, () => {
      order.push(`DELETE:${id}`);
      return json(200, { deleted: true, widget_id: id, revision: 3 });
    });
    const release = t.api.hold("POST", widgetsPath);
    const a = t.client.call("homeLayout.pinWidget", {
      workspace: wsId,
      id,
      kind: "custom_ui",
    });
    const b = t.client.call("homeLayout.removeWidget", {
      workspace: wsId,
      widgetId: id,
    });
    await t.time.pass(50);
    release();
    await Promise.all([a, b]);
    await t.time.pass(100);
    expect(order).toEqual([`POST:${id}`, `DELETE:${id}`]);
    expect(t.view().widgets).toEqual([]);
  });

  it("ignores stale HTTP DELETE widget response after remote restore at a higher revision", async () => {
    const t = await openWithStream([sampleWidget]);
    t.api.on("DELETE", `${widgetsPath}/${sampleWidget.id}`, () =>
      json(200, { deleted: true, widget_id: sampleWidget.id, revision: 2 })
    );
    const release = t.api.hold("DELETE", `${widgetsPath}/${sampleWidget.id}`);
    const removing = t.client.call("homeLayout.removeWidget", {
      workspace: wsId,
      widgetId: sampleWidget.id,
    });
    await t.time.pass(50);
    await sendLayoutEvent(t, "widget.deleted", 2);
    await sendLayoutEvent(t, "widget.created", 3, {
      widget: { ...sampleWidget, revision: 3 },
    });
    release();
    await removing;
    await t.time.pass(50);
    expect(t.view().widgets.map((w) => w.revision)).toEqual([3]);
    expect(t.view().revision).toBe(3);
  });

  it("gates HTTP DELETE space widget migration by space ownership and revision", async () => {
    const t = await openWithStream([]);
    const b: HomeSpace = { ...defaultSpace, id: "B", is_default: false, sort_order: 1 };
    const c: HomeSpace = { ...b, id: "C", sort_order: 2 };
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 1,
      spaces: [defaultSpace, b, c],
      widgets: [{ ...sampleWidget, space_id: "B", revision: 1 }],
    });
    await t.time.pass(50);
    t.api.on("DELETE", `${spacesPath}/B`, () =>
      json(200, {
        deleted: true,
        space_id: "B",
        moved_to_space_id: defaultSpace.id,
        moved_widget_ids: [sampleWidget.id],
        revision: 2,
      })
    );
    const release = t.api.hold("DELETE", `${spacesPath}/B`);
    const deleting = t.client.call("homeLayout.deleteSpace", {
      workspace: wsId,
      spaceId: "B",
    });
    await t.time.pass(50);
    await sendLayoutEvent(t, "widget.updated", 3, {
      widget: { ...sampleWidget, space_id: "C", revision: 3 },
    });
    release();
    await deleting;
    await t.time.pass(50);
    expect(t.view().widgets[0]?.space_id).toBe("C");
  });

  it("clears refreshingWidgetIds when the last workspace topic stops or account changes", async () => {
    const t = setup(new FakeHost(), true);
    const view1 = t.watch<HomeLayoutValue>(topic);
    await t.time.pass(100);
    t.api.open(eventsPath)!.named("snapshot", {
      workspace_id: wsId,
      revision: 1,
      spaces: [defaultSpace],
      widgets: [sampleWidget],
    });
    await t.time.pass(50);

    t.api.on("POST", `${widgetsPath}/${sampleWidget.id}/refresh`, () =>
      json(202, {
        status: "queued",
        mode: "background",
        deduped: false,
        widget_id: sampleWidget.id,
      })
    );
    await t.client.call("homeLayout.refreshWidget", {
      workspace: wsId,
      widgetId: sampleWidget.id,
    });
    await t.time.pass(50);
    expect(view1().refreshingWidgetIds).toEqual([sampleWidget.id]);

    // Closing the last subscriber client + evicting idle topics triggers source.stop(topic) and clears #refreshing immediately (well before the 45s fallback timeout)
    t.client.close();
    await t.time.pass(50);
    t.core.kernel.store.evictIdle();

    const client2 = new CoreClient(inProcessOpener(t.core, t.host), {
      schedule: () => undefined,
    });
    let afterStop: HomeLayoutValue | undefined;
    client2.subscribe(
      topic,
      (v) => {
        afterStop = v as HomeLayoutValue;
      },
      () => undefined
    );
    await t.time.pass(50);
    expect(afterStop?.refreshingWidgetIds).toEqual([]);

    // Re-trigger refresh then switch account via observeSession -> clears #refreshing across all workspaces
    await client2.call("homeLayout.refreshWidget", {
      workspace: wsId,
      widgetId: sampleWidget.id,
    });
    await t.time.pass(50);
    expect(afterStop?.refreshingWidgetIds).toEqual([sampleWidget.id]);

    t.core.observeSession({
      ...signedIn(),
      generation: 2,
      revision: 2,
      principal: { email: "user2@example.com", userId: "user-2" },
    });
    await t.time.pass(50);
    expect(afterStop?.refreshingWidgetIds).toEqual([]);
    client2.close();
  });
});
