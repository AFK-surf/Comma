import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { CollaborationsValue, TaskMembersValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const workspace = { group_id: "g", id: "wsp", name: "Work", status: "ready" };
const member = {
  person: { id: "u2", name: "Maya", avatar_id: null },
  status: "active",
};

function setup() {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", { data: [workspace] });
  host.api.on("GET", "/v1/comma/collaborations", { data: [] });
  host.api.on("GET", "/v1/comma/workspaces/wsp/collaborations/t1/members", {
    data: [member],
  });
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  let value: TaskMembersValue | undefined;
  client.subscribe(
    { topic: "taskMembers", workspace: "wsp", task: "t1" },
    (v) => (value = v as TaskMembersValue),
    () => undefined
  );
  core.observeSession(signedIn());
  return { host, client, time: host.time!, api: host.api, shown: () => value };
}

describe("People › a Task together's members", () => {
  it("the host takes a member out, and the members read again", async () => {
    const t = setup();
    await t.time.pass(100);
    expect(t.shown()?.members).toMatchObject([member]);

    t.api.on("DELETE", "/v1/comma/workspaces/wsp/collaborations/t1/members/u2", {
      removed: true,
    });
    t.api.on("GET", "/v1/comma/workspaces/wsp/collaborations/t1/members", {
      data: [{ ...member, status: "removed" }],
    });
    await t.client.call("collaborations.remove", {
      workspace: "wsp",
      task: "t1",
      person: "u2",
    });
    await t.time.pass(100);
    expect(t.shown()?.members).toMatchObject([{ ...member, status: "removed" }]);
  });
});

const invite = (id: string, workspaceId: string) => ({
  id,
  status: "invited",
  title: id,
  task: { id: `t_${id}`, group_id: `g_${id}`, workspace_id: workspaceId },
  host: { id: "u9", name: "Host", email: null },
  members: [],
  invited_at: 1,
});

const titles = (value: CollaborationsValue | undefined) =>
  value?.items?.map((item) => item.title) ?? null;
const asked = (api: FakeHost["api"]) =>
  api
    .seen("GET", "/v1/comma/collaborations")
    .map((r) => new URL(r.path, "http://x").searchParams.get("workspace_id"));

describe("People › Tasks together per workspace", () => {
  function setupDomains() {
    const host = new FakeHost();
    host.api.on("GET", "/v1/comma/workspaces", {
      data: [
        { id: "ws_personal", group_id: "g_p", name: "Personal", kind: "standard" },
        {
          id: "ws_team",
          group_id: "g_t",
          name: "Acme",
          kind: "team",
          org_id: "org_acme",
        },
      ],
    });
    // As the server answers: without `workspace_id` it lists the Personal domain's.
    host.api.on("GET", "/v1/comma/collaborations", (request) => {
      const ws = new URL(request.path, "http://x").searchParams.get("workspace_id");
      return json(200, {
        data:
          ws === "ws_team"
            ? [invite("team", "ws_other_team")]
            : [invite("personal", "ws_x")],
      });
    });
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    let value: CollaborationsValue | undefined;
    client.subscribe(
      { topic: "collaborations" },
      (v) => (value = v as CollaborationsValue),
      () => undefined
    );
    core.observeSession(signedIn());
    return { client, time: host.time!, api: host.api, shown: () => value };
  }

  it("a Team workspace shows its own invites, never the Personal ones", async () => {
    const t = setupDomains();
    await t.time.pass(100);
    expect(asked(t.api)).toEqual(["ws_personal"]);
    expect(titles(t.shown())).toEqual(["personal"]);

    const answer = t.api.hold("GET", "/v1/comma/collaborations");
    await t.client.call("workspace.select", { workspace: "ws_team" });
    await t.time.pass(100);
    // Before the Team list arrives: the Personal invites are gone.
    expect(titles(t.shown())).toBeNull();
    answer();
    await t.time.pass(100);
    expect(asked(t.api)).toEqual(["ws_personal", "ws_team"]);
    expect(titles(t.shown())).toEqual(["team"]);

    // Back in Personal, its list shows again and is read once more.
    await t.client.call("workspace.select", { workspace: "ws_personal" });
    await t.time.pass(100);
    expect(titles(t.shown())).toEqual(["personal"]);
    expect(asked(t.api)).toEqual(["ws_personal", "ws_team", "ws_personal"]);
  });

  it("cold-start route resolution loads the active Team workspace's memberships without an open topic", async () => {
    const host = new FakeHost();
    host.api.on("GET", "/v1/comma/workspaces", {
      data: [
        { id: "ws_personal", group_id: "g_p", name: "Personal", kind: "standard" },
        {
          id: "ws_team",
          group_id: "g_t",
          name: "Acme",
          kind: "team",
          org_id: "org_acme",
        },
      ],
    });
    host.api.on("GET", "/v1/comma/collaborations", (request) => {
      const ws = new URL(request.path, "http://x").searchParams.get("workspace_id");
      return json(200, {
        data:
          ws === "ws_team"
            ? [
                {
                  ...invite("team", "ws_other_team"),
                  status: "active",
                },
              ]
            : [{ ...invite("personal", "ws_x"), status: "active" }],
      });
    });
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    core.observeSession(signedIn());
    await host.time!.pass(50);

    // First read resolves Personal (default workspace).
    const personalAccess = await client.call("collaborations.docImportAccess", {
      group: "g_team",
      task: "t_team",
    });
    expect(personalAccess).toBeNull();
    expect(asked(host.api)).toEqual(["ws_personal"]);

    // Switching to Team without subscribing to `collaborations` still reads Team memberships.
    await client.call("workspace.select", { workspace: "ws_team" });
    const teamAccess = await client.call("collaborations.docImportAccess", {
      group: "g_team",
      task: "t_team",
    });
    expect(teamAccess).toEqual({ host: false });
    expect(asked(host.api)).toEqual(["ws_personal", "ws_team"]);
  });

  it("retries workspace directory resolution after a transient initial failure when routing a Team deep link", async () => {
    const host = new FakeHost();
    let workspaceReads = 0;
    host.api.on("GET", "/v1/comma/workspaces", () => {
      workspaceReads += 1;
      if (workspaceReads === 1) return json(503, { error: "unavailable" });
      return json(200, {
        data: [
          {
            id: "ws_team",
            group_id: "g_t",
            name: "Acme",
            kind: "team",
            org_id: "org_acme",
          },
        ],
      });
    });
    host.api.on("GET", "/v1/comma/collaborations", (request) => {
      const ws = new URL(request.path, "http://x").searchParams.get("workspace_id");
      return json(200, {
        data:
          ws === "ws_team"
            ? [{ ...invite("team", "ws_other_team"), status: "active" }]
            : [{ ...invite("personal", "ws_x"), status: "active" }],
      });
    });
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    core.observeSession(signedIn());
    await host.time!.pass(50);

    // First call: workspace directory fails transiently, falling back to the unscoped list.
    const first = await client.call("collaborations.docImportAccess", {
      group: "g_team",
      task: "t_team",
    });
    expect(first).toBeNull();
    expect(asked(host.api)).toEqual([null]);

    // Subsequent call: workspace directory has recovered; route resolution retries and reads Team memberships.
    const second = await client.call("collaborations.docImportAccess", {
      group: "g_team",
      task: "t_team",
    });
    expect(second).toEqual({ host: false });
    expect(asked(host.api)).toEqual([null, "ws_team"]);
  });
});

describe("People › adding people to a Task together after it starts", () => {
  const roster = (count: number, extra: object[] = []) => ({
    data: [member, ...extra],
    membership: { open: true, limit: 50, count },
  });

  it("reads whether the Task takes people, adds them, and shows the answer at once", async () => {
    const t = setup();
    t.api.on("GET", "/v1/comma/workspaces/wsp/collaborations/t1/members", roster(1));
    await t.time.pass(100);
    expect(t.shown()?.membership).toEqual({ open: true, limit: 50, count: 1 });

    const added = {
      person: { id: "u3", name: "Lin", avatar_id: null },
      status: "invited",
    };
    t.api.on(
      "POST",
      "/v1/comma/workspaces/wsp/collaborations/t1/members",
      roster(2, [added])
    );
    await t.client.call("collaborations.add", {
      workspace: "wsp",
      task: "t1",
      people: ["u3"],
    });
    await t.time.pass(100);
    expect(
      t.api
        .seen("POST", "/v1/comma/workspaces/wsp/collaborations/t1/members")
        .map((request) => request.body)
    ).toEqual([{ people: ["u3"] }]);
    expect(t.shown()?.members).toMatchObject([member, added]);
    expect(t.shown()?.membership).toEqual({ open: true, limit: 50, count: 2 });
  });

  it("a refusal keeps its code and limit for the words a surface shows", async () => {
    const t = setup();
    await t.time.pass(100);
    t.api.on(
      "POST",
      "/v1/comma/workspaces/wsp/collaborations/t1/members",
      json(409, { error: "member_limit_reached", limit: 50 })
    );
    await expect(
      t.client.call("collaborations.add", {
        workspace: "wsp",
        task: "t1",
        people: ["u3"],
      })
    ).rejects.toMatchObject({
      code: "member_limit_reached",
      status: 409,
      detail: { limit: 50 },
    });
    // A Task read before membership was said shows none.
    expect(t.shown()?.membership).toBeNull();
  });

  it("names 1 to 20 people in one add", async () => {
    const t = setup();
    await t.time.pass(100);
    const people = Array.from({ length: 21 }, (_, i) => `u${i + 10}`);
    await expect(
      t.client.call("collaborations.add", { workspace: "wsp", task: "t1", people })
    ).rejects.toMatchObject({ code: "invalid_params" });
    await expect(
      t.client.call("collaborations.add", { workspace: "wsp", task: "t1", people: [] })
    ).rejects.toMatchObject({ code: "invalid_params" });
    expect(
      t.api.seen("POST", "/v1/comma/workspaces/wsp/collaborations/t1/members")
    ).toHaveLength(0);
  });

  it("starts a Task together only with a key the server takes", async () => {
    const t = setup();
    await t.time.pass(100);
    const start = (key: string) =>
      t.client.call("collaborations.start", {
        workspace: "wsp",
        people: ["u2"],
        content: "Hello",
        key,
      });
    await expect(start("fwd_1:new")).rejects.toMatchObject({ code: "invalid_params" });
    expect(t.api.seen("POST", "/v1/comma/workspaces/wsp/collaborations")).toHaveLength(
      0
    );

    t.api.on("POST", "/v1/comma/workspaces/wsp/collaborations", {
      task: { id: "t9", group_id: "g9" },
    });
    await expect(start("fwd_1-a_new")).resolves.toMatchObject({
      task: { id: "t9", group_id: "g9" },
    });
  });

  it("writes nothing to SQLite and checks memberships before routing a newly joined external Task deep link", async () => {
    const host = new FakeHost();
    host.api.on("GET", "/v1/comma/workspaces", { data: [workspace] });
    host.api.on("GET", "/v1/comma/collaborations", { data: [] });
    const core1 = startTestCore(host);
    const client1 = new CoreClient(inProcessOpener(core1, host), {
      schedule: () => undefined,
    });
    client1.subscribe(
      { topic: "collaborations" },
      () => undefined,
      () => undefined
    );
    core1.observeSession(signedIn());
    await host.time!.pass(100);
    for (const db of host.dbs.values()) {
      const rows = db.all("SELECT name FROM doc WHERE name LIKE 'collaborations:%'");
      expect(rows).toHaveLength(0);
    }
    client1.close();
    await core1.close();

    // User joins a Collaborative Task on another device; on restart here, deep-linking that external Task
    // must query /v1/comma/collaborations before choosing the route, then hit the member route (not host Group).
    host.api.on("GET", "/v1/comma/collaborations", {
      data: [
        {
          id: "c_new",
          status: "active",
          title: "Joined elsewhere",
          task: { id: "t_ext", group_id: "g_host_other", workspace_id: "ws_other" },
          host: { id: "u9", name: "Host", email: null },
          members: [],
          invited_at: 1,
        },
      ],
    });
    host.api.on("GET", "/v1/comma/collaborations/g_host_other/t_ext", {
      group_id: "g_host_other",
      id: "t_ext",
      kind: "user_chat",
      title: "Joined elsewhere",
      status: "completed",
      messages: [],
    });
    host.api.onStream("/v1/comma/collaborations/g_host_other/t_ext/events");
    host.api.onStream(
      "/v1/comma/collaborations/g_host_other/t_ext/conversations/events"
    );

    const core2 = startTestCore(host);
    const client2 = new CoreClient(inProcessOpener(core2, host, "win_main"), {
      schedule: () => undefined,
    });
    core2.observeSession(signedIn());
    await host.time!.pass(50);
    await client2.call("chat.retain", {
      workspaceId: "wsp",
      groupId: "g_host_other",
      conversationId: "t_ext",
      subscriberId: "win_main:g_host_other/t_ext",
      leaseId: "00000000-0000-4000-8000-000000000001",
    });
    await host.time!.pass(200);

    expect(
      host.api.seen("GET", "/v1/comma/collaborations/g_host_other/t_ext")
    ).toHaveLength(1);
    expect(
      host.api.seen("GET", "/v1/comma/groups/g_host_other/conversations/t_ext")
    ).toHaveLength(0);

    client2.close();
    await core2.close();
  });

  it("drops a left collaboration immediately even if the follow-up reload fails, and shows it again on same-id re-invite", async () => {
    const host = new FakeHost();
    host.api.on("GET", "/v1/comma/workspaces", { data: [workspace] });
    const activeCollab = {
      ...invite("tcb_reuse", "ws_other"),
      status: "active",
      title: "Shared Task",
    };
    let getPhase: "active" | "fail" | "reinvited" = "active";
    host.api.on("GET", "/v1/comma/collaborations", () => {
      if (getPhase === "active") return json(200, { data: [activeCollab] });
      if (getPhase === "fail") return json(503, { error: "unavailable" });
      return json(200, {
        data: [{ ...activeCollab, status: "invited" }],
      });
    });
    host.api.on("POST", "/v1/comma/collaborations/tcb_reuse/leave", {
      id: "tcb_reuse",
      status: "left",
    });

    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    let value: CollaborationsValue | undefined;
    client.subscribe(
      { topic: "collaborations" },
      (v) => (value = v as CollaborationsValue),
      () => undefined
    );
    core.observeSession(signedIn());
    await host.time!.pass(100);
    expect(titles(value)).toEqual(["Shared Task"]);

    // Follow-up GET fails after POST /leave succeeds: the left collaboration must still disappear.
    getPhase = "fail";
    await client.call("collaborations.answer", { id: "tcb_reuse", answer: "leave" });
    await host.time!.pass(50);
    expect(titles(value)).toEqual([]);

    // Host later re-invites the same collaborator row id: next refresh surfaces it again.
    getPhase = "reinvited";
    await client.call("collaborations.refresh", {});
    await host.time!.pass(100);
    expect(value?.items).toMatchObject([{ id: "tcb_reuse", status: "invited" }]);

    client.close();
    await core.close();
  });

  it("ignores a stale pre-leave GET response that settles after leave drops the collaboration", async () => {
    const host = new FakeHost();
    host.api.on("GET", "/v1/comma/workspaces", { data: [workspace] });
    const activeCollab = {
      ...invite("tcb_stale", "ws_other"),
      status: "active",
      title: "Stale Race Task",
    };
    host.api.on("GET", "/v1/comma/collaborations", { data: [activeCollab] });
    host.api.on("POST", "/v1/comma/collaborations/tcb_stale/leave", {
      id: "tcb_stale",
      status: "left",
    });

    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    let value: CollaborationsValue | undefined;
    client.subscribe(
      { topic: "collaborations" },
      (v) => (value = v as CollaborationsValue),
      () => undefined
    );
    core.observeSession(signedIn());
    await host.time!.pass(100);
    expect(titles(value)).toEqual(["Stale Race Task"]);

    // Hold a pre-leave GET whose body still includes the active collaboration.
    const releaseOldGet = host.api.holdBody("GET", "/v1/comma/collaborations");
    const oldRefresh = client.call("collaborations.refresh", {});
    await host.time!.pass(100);

    // Leave succeeds while the post-leave reload fails; releasing the older GET must NOT restore the row.
    host.api.on("GET", "/v1/comma/collaborations", json(503, { error: "offline" }));
    const leaveCall = client.call("collaborations.answer", {
      id: "tcb_stale",
      answer: "leave",
    });
    await host.time!.pass(100);
    releaseOldGet();
    await Promise.all([oldRefresh, leaveCall]);
    await host.time!.pass(100);

    expect(titles(value)).toEqual([]);

    // A later post-leave refresh returning the same id as re-invited still surfaces it.
    host.api.on("GET", "/v1/comma/collaborations", {
      data: [{ ...activeCollab, status: "invited" }],
    });
    await client.call("collaborations.refresh", {});
    await host.time!.pass(100);
    expect(value?.items).toMatchObject([{ id: "tcb_stale", status: "invited" }]);

    client.close();
    await core.close();
  });

  it("parses optional task_status on collaboration entries", async () => {
    const host = new FakeHost();
    host.api.on("GET", "/v1/comma/workspaces", {
      data: [{ id: "ws_1", group_id: "g_1", name: "Personal", kind: "standard" }],
    });
    host.api.on("GET", "/v1/comma/collaborations", {
      data: [
        {
          id: "tcb_closed",
          status: "active",
          title: "Closed Collab",
          task: { id: "t_closed", group_id: "g_closed", workspace_id: "ws_host" },
          host: { id: "u9", name: "Host", email: null },
          members: [],
          invited_at: 1,
          task_status: "cancelled",
        },
        {
          id: "tcb_legacy",
          status: "active",
          title: "Legacy Collab",
          task: { id: "t_legacy", group_id: "g_legacy", workspace_id: "ws_host" },
          host: { id: "u9", name: "Host", email: null },
          members: [],
          invited_at: 2,
        },
      ],
    });
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    let value: CollaborationsValue | undefined;
    client.subscribe(
      { topic: "collaborations" },
      (v) => (value = v as CollaborationsValue),
      () => undefined
    );
    core.observeSession(signedIn());
    await host.time!.pass(100);
    expect(value?.items).toEqual([
      expect.objectContaining({ id: "tcb_closed", task_status: "cancelled" }),
      expect.objectContaining({ id: "tcb_legacy" }),
    ]);
    expect(value?.items?.[1]?.task_status).toBeUndefined();

    client.close();
    await core.close();
  });
});
