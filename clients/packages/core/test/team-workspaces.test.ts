import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type {
  BillingValue,
  CreditWarning,
  DriveSearchValue,
  DriveValue,
  TaskRequestsValue,
  TeamColleaguesValue,
  TeamWorkspaceInvitationsValue,
  WorkspaceChatValue,
  WorkspacesValue,
} from "../src/contract.ts";
import {
  FakeHost,
  FakeLocalDrive,
  inProcessOpener,
  json,
  signedIn,
  signedOut,
  startTestCore,
} from "../src/testing/index.ts";

const WORKSPACES_URL = "/v1/comma/workspaces";
const INVITATIONS_URL = "/v1/comma/me/team-workspace-invitations";

function setup(host = new FakeHost()) {
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const watch = <T>(topic: Topic) => {
    const k = topicKey(topic);
    client.subscribe(
      topic,
      (v) => values.set(k, v),
      () => undefined
    );
    return () => values.get(k) as T | undefined;
  };
  core.observeSession(signedIn());
  return { core, client, time: host.time!, api: host.api, watch };
}

describe("team workspaces core contracts", () => {
  it("reads a colleague's avatar before the account connects to them", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [{ id: "ws_team", group_id: "grp_t", name: "Acme", kind: "team" }],
    });
    t.api.on("GET", "/v1/comma/workspaces/ws_team/team-colleagues", {
      colleagues: [
        {
          bft_user_id: "u_1",
          user_id: "cu_1",
          name: "Daniel",
          email: "daniel@acme.test",
          workspace_id: "ws_daniel",
          avatar_id: "avt_1",
          connected: false,
        },
        { bft_user_id: "u_2", name: "Faceless", workspace_id: "ws_f", avatar_id: null },
      ],
    });
    const face = "/v1/comma/workspaces/ws_team/team-colleagues/ws_daniel/avatar/avt_1";
    t.api.on("GET", face, () => ({
      status: 200,
      headers: [["content-type", "image/png"]],
      body: Uint8Array.of(0x89, 0x50),
    }));

    t.watch<WorkspacesValue>({ topic: "workspaces" });
    const colleagues = t.watch<TeamColleaguesValue>({
      topic: "teamColleagues",
      workspace: "ws_team",
    });
    await t.time.pass(100);
    const [daniel, faceless] = colleagues()?.colleagues ?? [];
    expect(faceless?.avatar).toBeNull();
    expect(daniel?.avatar).toBeTruthy();

    const read = t.client.call("files.read", daniel?.avatar);
    await t.time.pass(100);
    expect(await read).toEqual({ bytes: Uint8Array.of(0x89, 0x50), type: "image/png" });
    expect(t.api.seen("GET", face)).toHaveLength(1);
    // The faces come with the list: nothing is read per colleague but the face shown.
    expect(
      t.api.requests.filter((r) => r.path.includes("/team-colleagues/"))
    ).toHaveLength(1);
  });

  it("parses workspaces with suspended/unknown statuses gracefully and exposes kind/org metadata", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        {
          id: "ws_personal",
          group_id: "grp_p",
          name: "Personal",
          kind: "standard",
          status: "ready",
        },
        {
          id: "ws_team",
          group_id: "grp_t",
          name: "Acme Robotics",
          kind: "team",
          org_id: "org_acme",
          org_name: "Acme Robotics",
          cft_connected: true,
          status: "suspended",
        },
        {
          id: "ws_future",
          group_id: "grp_f",
          name: "Future",
          kind: "future_kind",
          status: "future_status",
        },
      ],
    });
    const list = t.watch<WorkspacesValue>({ topic: "workspaces" });
    await t.time.pass(100);
    expect(list()?.status).toBe("ready");
    expect(list()?.workspaces).toHaveLength(3);
    expect(list()?.workspaces[0]?.status).toBeUndefined();
    expect(list()?.workspaces[1]).toEqual({
      id: "ws_team",
      groupId: "grp_t",
      name: "Acme Robotics",
      kind: "team",
      orgId: "org_acme",
      orgName: "Acme Robotics",
      status: "suspended",
      cftConnected: true,
    });
    expect(list()?.workspaces[2]?.kind).toBeUndefined();
    expect(list()?.workspaces[2]?.status).toBeUndefined();
  });

  it("rejects bindingVersion 0 and refreshes workspaces on invitation accept", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        { id: "ws_personal", group_id: "grp_p", name: "Personal", kind: "standard" },
      ],
    });
    t.api.on("GET", INVITATIONS_URL, {
      invitations: [
        {
          binding_id: "bnd_1",
          binding_version: 2,
          org_id: "org_1",
          org_name: "Acme",
          comma_email: "maya@acme.test",
          status: "pending_acceptance",
          invited_by_name: "Olivia Owner",
          invited_by_email: "olivia@acme.test",
        },
      ],
    });
    t.api.on("POST", `${INVITATIONS_URL}/bnd_1/accept`, {
      status: "active",
      workspace: { id: "ws_team", group_id: "grp_t", name: "Acme", kind: "team" },
    });

    const list = t.watch<WorkspacesValue>({ topic: "workspaces" });
    const invs = t.watch<TeamWorkspaceInvitationsValue>({
      topic: "teamWorkspaceInvitations",
    });
    await t.time.pass(100);
    expect(invs()?.invitations).toHaveLength(1);
    expect(invs()?.invitations[0]).toMatchObject({
      invitedByName: "Olivia Owner",
      invitedByEmail: "olivia@acme.test",
    });

    await expect(
      t.client.call("teamWorkspaceInvitations.accept", {
        bindingId: "bnd_1",
        bindingVersion: 0,
      })
    ).rejects.toMatchObject({ code: "invalid_params" });

    // Once accepted, server returns the newly activated team workspace on refresh.
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        { id: "ws_personal", group_id: "grp_p", name: "Personal", kind: "standard" },
        {
          id: "ws_team",
          group_id: "grp_t",
          name: "Acme",
          kind: "team",
          org_id: "org_1",
          org_name: "Acme",
        },
      ],
    });
    await t.client.call("teamWorkspaceInvitations.accept", {
      bindingId: "bnd_1",
      bindingVersion: 2,
    });
    await t.time.pass(100);
    expect(list()?.workspaces.some((w) => w.id === "ws_team")).toBe(true);
  });

  it("normalizes colleague user_id/comma_user_id and sends colleague_workspace_id on connect", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [{ id: "ws_team", group_id: "grp_t", name: "Acme", kind: "team" }],
    });
    t.api.on("GET", "/v1/comma/workspaces/ws_team/team-colleagues", {
      colleagues: [
        {
          bft_user_id: "u_1",
          user_id: "cu_1",
          name: "Daniel",
          email: "daniel@acme.test",
          workspace_id: "ws_daniel",
          connected: false,
        },
      ],
    });
    t.api.on("POST", "/v1/comma/workspaces/ws_team/team-colleagues/connect", {
      connected: true,
    });

    t.watch<WorkspacesValue>({ topic: "workspaces" });
    const colleagues = t.watch<TeamColleaguesValue>({
      topic: "teamColleagues",
      workspace: "ws_team",
    });
    await t.time.pass(100);
    expect(colleagues()?.colleagues[0]?.commaUserId).toBe("cu_1");

    await t.client.call("teamColleagues.connect", {
      workspace: "ws_team",
      targetWorkspaceId: "ws_daniel",
    });
    const connectReq = t.api.requests.find(
      (r) =>
        r.method === "POST" &&
        r.path === "/v1/comma/workspaces/ws_team/team-colleagues/connect"
    );
    expect(connectReq?.body).toEqual({ colleague_workspace_id: "ws_daniel" });
  });

  it("reads the colleagues again when the team workspace's task stream says a member joined", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [{ id: "ws_team", group_id: "grp_t", name: "Acme", kind: "team" }],
    });
    const daniel = {
      bft_user_id: "u_1",
      comma_user_id: "cu_1",
      name: "Daniel",
      workspace_id: "ws_daniel",
    };
    const colleaguesPath = "/v1/comma/workspaces/ws_team/team-colleagues";
    t.api.on("GET", colleaguesPath, { colleagues: [daniel] });
    const events = "/v1/comma/groups/grp_t/conversations/events";
    t.api.on("GET", "/v1/comma/groups/grp_t/conversations", { data: [] });
    t.api.onStream(events);
    t.watch({ topic: "tasks", workspace: "" });
    const colleagues = t.watch<TeamColleaguesValue>({
      topic: "teamColleagues",
      workspace: "ws_team",
    });
    await t.time.pass(100);
    expect(colleagues()?.colleagues.map((c) => c.commaUserId)).toEqual(["cu_1"]);
    // A team workspace's task stream asks to hear of its org's members.
    expect(t.api.requests.map((r) => r.path)).toContain(
      `${events}?with=station_tasks,task_requests,swarm_task_requests,team_colleagues,team_org`
    );

    // Mia accepted the invitation: her Team Workspace is ready, and the stream says so.
    const mia = {
      bft_user_id: "u_2",
      comma_user_id: "cu_2",
      name: "Mia",
      workspace_id: "ws_mia",
    };
    t.api.on("GET", colleaguesPath, { colleagues: [daniel, mia] });
    const reads = t.api.seen("GET", colleaguesPath).length;
    t.api
      .open(events)!
      .event({ type: "team_colleagues_invalidated", group_id: "grp_t" });
    await t.time.pass(100);
    expect(colleagues()?.colleagues.map((c) => c.commaUserId)).toEqual([
      "cu_1",
      "cu_2",
    ]);
    // One read for the one shown page.
    expect(t.api.seen("GET", colleaguesPath).length).toBe(reads + 1);
  });

  it("refreshes the workspace summary when the team stream says the org profile changed", async () => {
    const t = setup();
    const teamWs = {
      id: "ws_team",
      group_id: "grp_t",
      name: "Acme",
      kind: "team",
      org_id: "org_1",
      org_name: "Acme",
      org_icon_hash: "oldhash",
      org_icon_url: "/v1/comma/workspaces/ws_team/org-icon?v=oldhash",
    };
    t.api.on("GET", WORKSPACES_URL, { data: [teamWs] });
    const events = "/v1/comma/groups/grp_t/conversations/events";
    t.api.on("GET", "/v1/comma/groups/grp_t/conversations", { data: [] });
    t.api.onStream(events);
    const ws = t.watch<WorkspacesValue>({ topic: "workspaces" });
    t.watch({ topic: "tasks", workspace: "" });
    await t.time.pass(100);
    expect(ws()?.workspaces[0]?.orgIconHash).toBe("oldhash");

    t.api.on("GET", WORKSPACES_URL, {
      data: [
        {
          ...teamWs,
          org_icon_hash: "newhash",
          org_icon_url: "/v1/comma/workspaces/ws_team/org-icon?v=newhash",
        },
      ],
    });
    const reads = t.api.seen("GET", WORKSPACES_URL).length;
    t.api.open(events)!.event({ type: "team_org_invalidated", group_id: "grp_t" });
    await t.time.pass(100);
    expect(ws()?.workspaces[0]?.orgIconHash).toBe("newhash");
    expect(ws()?.workspaces[0]?.orgIconUrl).toBe(
      "/v1/comma/workspaces/ws_team/org-icon?v=newhash"
    );
    expect(t.api.seen("GET", WORKSPACES_URL).length).toBe(reads + 1);

    // An org profile change while the stream was down: the reconnected stream's resync reads workspaces again.
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        {
          ...teamWs,
          org_icon_hash: "resynchash",
          org_icon_url: "/v1/comma/workspaces/ws_team/org-icon?v=resynchash",
        },
      ],
    });
    const readsBeforeResync = t.api.seen("GET", WORKSPACES_URL).length;
    t.api.open(events)!.event({
      type: "conversation_list_resync_required",
      group_id: "grp_t",
      kind: "agent_task",
      version: "v9",
    });
    await t.time.pass(100);
    expect(ws()?.workspaces[0]?.orgIconHash).toBe("resynchash");
    expect(ws()?.workspaces[0]?.orgIconUrl).toBe(
      "/v1/comma/workspaces/ws_team/org-icon?v=resynchash"
    );
    expect(t.api.seen("GET", WORKSPACES_URL).length).toBe(readsBeforeResync + 1);
  });

  it("keeps the colleagues loading while the account's Team Workspace is set up, then reads them", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [{ id: "ws_team", group_id: "grp_t", name: "Acme", kind: "team" }],
    });
    const path = "/v1/comma/workspaces/ws_team/team-colleagues";
    t.api.on("GET", path, () =>
      json(202, { error: "workspace_provisioning", retry_after_seconds: 2 })
    );
    t.watch<WorkspacesValue>({ topic: "workspaces" });
    const colleagues = t.watch<TeamColleaguesValue>({
      topic: "teamColleagues",
      workspace: "ws_team",
    });
    await t.time.pass(100);
    // Not an empty org: the list is not known yet.
    expect(colleagues()?.status).toBe("loading");

    t.api.on("GET", path, {
      colleagues: [{ bft_user_id: "u_1", comma_user_id: "cu_1", name: "Daniel" }],
    });
    await t.time.pass(2_000);
    expect(colleagues()).toMatchObject({
      status: "ready",
      colleagues: [{ commaUserId: "cu_1" }],
    });
  });

  it("reads a team workspace's colleagues once, not again on every session change", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [{ id: "ws_team", group_id: "grp_t", name: "Acme", kind: "team" }],
    });
    t.api.on("GET", "/v1/comma/workspaces/ws_team/team-colleagues", { colleagues: [] });
    const reads = () =>
      t.api.requests.filter(
        (r) => r.path === "/v1/comma/workspaces/ws_team/team-colleagues"
      ).length;
    const colleagues = t.watch<TeamColleaguesValue>({
      topic: "teamColleagues",
      workspace: "ws_team",
    });
    await t.time.pass(100);
    expect(colleagues()?.status).toBe("ready");
    expect(reads()).toBe(1);

    // The same session published again (as its lifecycle does): the list it resolves to is the same.
    for (let i = 0; i < 5; i += 1) t.core.observeSession(signedIn());
    await t.client.call("workspace.refresh", {});
    await t.time.pass(100);
    expect(reads()).toBe(1);
  });

  it("clears personal plans/store and suppresses creditWarning when managed_by_org is true", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        {
          id: "ws_team",
          group_id: "grp_t",
          name: "Acme",
          kind: "team",
          org_id: "org_1",
          org_name: "Acme",
        },
      ],
    });
    t.api.on("GET", "/v1/comma/billing/plans", {
      data: [
        {
          plan_key: "pro_month",
          package_code: "pro",
          package_version: "v1",
          mode: "subscription",
          name: "Pro",
          amount_minor: 2000,
          currency: "usd",
          billing_period: "month",
          grant_credits: 20_000_000,
          grant_period: "month",
        },
      ],
    });
    t.api.on("GET", "/v1/comma/workspaces/ws_team/billing/summary", {
      billing_account_id: "ba_team_1",
      current_credits: 0,
      non_llm_credits: 0,
      unlimited: false,
      active_grants: [],
      workspace_kind: "team",
      org_id: "org_1",
      org_name: "Acme",
      managed_by_org: true,
      team_pool: null,
    });

    const billing = t.watch<BillingValue>({ topic: "billing", prefer: "ws_team" });
    const warning = t.watch<CreditWarning | null>({
      topic: "creditWarning",
      workspace: "ws_team",
    });
    await t.time.pass(150);

    const b = billing();
    expect(b?.status).toBe("ready");
    if (b?.status === "ready") {
      expect(b.plans).toEqual([]);
      expect(b.summary?.managed_by_org).toBe(true);
      expect(b.summary?.team_pool).toBeNull();
    }
    expect(warning()).toBeNull();
  });

  it("resolves workspaceChat against the active team workspace instead of bootstrapping personal", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        { id: "ws_personal", group_id: "grp_p", name: "Personal", kind: "standard" },
        { id: "ws_team", group_id: "grp_t", name: "Acme", kind: "team" },
      ],
    });
    t.api.on("POST", "/v1/comma/groups/grp_t/assistant-chat", {
      id: "conv_team",
      group_id: "grp_t",
      title: "Acme",
      kind: "user_chat",
      status: "open",
      messages: [],
    });
    const list = t.watch<WorkspacesValue>({ topic: "workspaces" });
    await t.time.pass(100);
    expect(list()?.status).toBe("ready");

    await t.client.call("workspace.select", { workspace: "ws_team" });
    const chat = t.watch<WorkspaceChatValue>({ topic: "workspaceChat" });
    await t.time.pass(100);
    expect(chat()?.status).toBe("ready");
    expect(chat()?.chat?.workspaceId).toBe("ws_team");
    expect(chat()?.chat?.conversationId).toBe("conv_team");
  });

  it("waits for a new team workspace that is still being set up, then opens its chat", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [{ id: "ws_team", group_id: "grp_t", name: "Acme", kind: "team" }],
    });
    let provisioning = true;
    t.api.on("POST", "/v1/comma/groups/grp_t/assistant-chat", () =>
      provisioning
        ? json(202, { error: "workspace_provisioning", retry_after_seconds: 2 })
        : json(200, {
            id: "conv_team",
            group_id: "grp_t",
            title: "Acme",
            kind: "user_chat",
            status: "open",
            messages: [],
          })
    );
    const chat = t.watch<WorkspaceChatValue>({
      topic: "workspaceChat",
      workspace: "ws_team",
    });
    await t.time.pass(100);
    expect(chat()?.status).toBe("provisioning");

    provisioning = false;
    await t.time.pass(2_000, 100);
    expect(chat()?.status).toBe("ready");
    expect(chat()?.chat?.conversationId).toBe("conv_team");
  });

  it("never falls back to personal bootstrap when an explicit or selected team workspace is revoked", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        { id: "ws_personal", group_id: "grp_p", name: "Personal", kind: "standard" },
      ],
    });
    t.api.on("POST", "/v1/comma/me/bootstrap", {
      status: "ready",
      workspace: {
        id: "ws_personal",
        group_id: "grp_p",
        name: "Personal",
        kind: "standard",
      },
    });
    const chat = t.watch<WorkspaceChatValue>({
      topic: "workspaceChat",
      workspace: "ws_revoked_team",
    });
    await t.time.pass(100);
    expect(chat()?.status).toBe("hidden");
    expect(t.api.requests.some((r) => r.path === "/v1/comma/me/bootstrap")).toBe(false);
  });

  it("attaches ?workspace_id= on taskRequests.withdraw and taskRequests.hide", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        { id: "ws_personal", group_id: "grp_p", name: "Personal", kind: "standard" },
        { id: "ws_team", group_id: "grp_t", name: "Acme", kind: "team" },
      ],
    });
    t.api.on("POST", "/v1/comma/sent-task-requests/trq_1/withdraw", {
      id: "trq_1",
      workspace: {
        id: "ws_other",
        name: "Colleague",
        owner: { id: "u_1", name: "Colleague", email: "c@acme.test" },
      },
      title: "Test",
      content: "Test",
      status: "withdrawn",
      decline_reason: null,
      task_status: null,
      reply: null,
      created_at: 1,
      decided_at: 2,
      task_updated_at: null,
    });
    t.api.on("DELETE", "/v1/comma/sent-task-requests/trq_1", {
      hidden: true,
    });
    t.watch<WorkspacesValue>({ topic: "workspaces" });
    await t.time.pass(100);
    await t.client.call("workspace.select", { workspace: "ws_team" });
    await t.client.call("taskRequests.withdraw", { request: "trq_1" });
    await t.client.call("taskRequests.hide", { request: "trq_1" });
    expect(
      t.api.requests.some(
        (r) =>
          r.method === "POST" &&
          r.path === "/v1/comma/sent-task-requests/trq_1/withdraw?workspace_id=ws_team"
      )
    ).toBe(true);
    expect(
      t.api.requests.some(
        (r) =>
          r.method === "DELETE" &&
          r.path === "/v1/comma/sent-task-requests/trq_1?workspace_id=ws_team"
      )
    ).toBe(true);
  });

  it("isolates Drive projections/transfers, Home chat, and pending task requests across Personal -> Team A -> Team B -> Personal", async () => {
    const host = new FakeHost();
    const localDrive = new FakeLocalDrive();
    localDrive.put("comma-drive", [FakeLocalDrive.file("personal-secret.txt", 100)]);
    host.localDrive = localDrive;
    const t = setup(host);

    t.api.on("GET", WORKSPACES_URL, {
      data: [
        { id: "ws_personal", group_id: "grp_p", name: "Personal", kind: "standard" },
        {
          id: "ws_team_a",
          group_id: "grp_a",
          name: "Acme A",
          kind: "team",
          org_id: "org_a",
          org_name: "Acme A",
        },
        {
          id: "ws_team_b",
          group_id: "grp_b",
          name: "Beta B",
          kind: "team",
          org_id: "org_b",
          org_name: "Beta B",
        },
      ],
    });
    t.api.on("GET", "/v1/comma/groups/grp_a/drive/tree", {
      entries: [
        {
          path: "acme-doc.md",
          name: "acme-doc.md",
          kind: "file",
          size: 12,
          modified_at: 2,
        },
      ],
    });
    t.api.on("GET", "/v1/comma/groups/grp_b/drive/tree", {
      entries: [
        {
          path: "beta-spec.md",
          name: "beta-spec.md",
          kind: "file",
          size: 18,
          modified_at: 3,
        },
      ],
    });
    t.api.on("POST", "/v1/comma/groups/grp_p/assistant-chat", {
      id: "cnv_personal",
      group_id: "grp_p",
      title: "Personal",
      kind: "user_chat",
      status: "open",
      messages: [],
    });
    t.api.on("POST", "/v1/comma/groups/grp_a/assistant-chat", {
      id: "cnv_team_a",
      group_id: "grp_a",
      title: "Acme A",
      kind: "user_chat",
      status: "open",
      messages: [],
    });
    t.api.on("POST", "/v1/comma/groups/grp_b/assistant-chat", {
      id: "cnv_team_b",
      group_id: "grp_b",
      title: "Beta B",
      kind: "user_chat",
      status: "open",
      messages: [],
    });
    t.api.on("GET", "/v1/comma/workspaces/ws_personal/task-requests", {
      data: [
        {
          id: "req_personal",
          title: "Personal Request",
          content: "hi",
          status: "pending",
          decline_reason: null,
          task: null,
          created_at: 1,
          expires_at: null,
          sender: { id: "u_p", name: "Pal", email: "pal@example.test" },
        },
      ],
    });
    t.api.on("GET", "/v1/comma/workspaces/ws_team_a/task-requests", {
      data: [
        {
          id: "req_team_a",
          title: "Team A Request",
          content: "a",
          status: "pending",
          decline_reason: null,
          task: null,
          created_at: 2,
          expires_at: null,
          sender: { id: "u_a", name: "Alice", email: "alice@acme.test" },
        },
      ],
    });
    t.api.on("GET", "/v1/comma/workspaces/ws_team_b/task-requests", {
      data: [
        {
          id: "req_team_b",
          title: "Team B Request",
          content: "b",
          status: "pending",
          decline_reason: null,
          task: null,
          created_at: 3,
          expires_at: null,
          sender: { id: "u_b", name: "Bob", email: "bob@beta.test" },
        },
      ],
    });

    const list = t.watch<WorkspacesValue>({ topic: "workspaces" });
    await t.time.pass(100);
    expect(list()?.status).toBe("ready");

    const drive = t.watch<DriveValue>({ topic: "drive" });
    const homeChat = t.watch<WorkspaceChatValue>({ topic: "workspaceChat" });
    const requests = t.watch<TaskRequestsValue>({ topic: "taskRequests" });

    // 1. Personal workspace
    await t.time.pass(300);
    expect(drive()?.files.some((f) => f.name === "personal-secret.txt")).toBe(true);
    expect(homeChat()?.chat?.workspaceId).toBe("ws_personal");
    expect(requests()?.received?.map((r) => r.id)).toEqual(["req_personal"]);

    // 2. Switch Personal -> Team A: local Drive files & transfers must vanish immediately, Team A hosted Drive loads.
    await t.client.call("workspace.select", { workspace: "ws_team_a" });
    await t.time.pass(300);
    expect(drive()?.node.status).toBe("off");
    expect(drive()?.files.some((f) => f.name === "personal-secret.txt")).toBe(false);
    expect(drive()?.files.some((f) => f.name === "acme-doc.md")).toBe(true);
    expect(drive()?.transfers).toEqual([]);
    expect(homeChat()?.chat?.workspaceId).toBe("ws_team_a");
    expect(requests()?.received?.map((r) => r.id)).toEqual(["req_team_a"]);

    // 3. Switch Team A -> Team B: Team A hosted files & requests must not leak into Team B.
    await t.client.call("workspace.select", { workspace: "ws_team_b" });
    await t.time.pass(300);
    expect(drive()?.files.some((f) => f.name === "acme-doc.md")).toBe(false);
    expect(drive()?.files.some((f) => f.name === "beta-spec.md")).toBe(true);
    expect(homeChat()?.chat?.workspaceId).toBe("ws_team_b");
    expect(requests()?.received?.map((r) => r.id)).toEqual(["req_team_b"]);

    // 4. Switch Team B -> Personal: personal local Drive restores, team files gone.
    await t.client.call("workspace.select", { workspace: "ws_personal" });
    await t.time.pass(300);
    expect(drive()?.files.some((f) => f.name === "beta-spec.md")).toBe(false);
    expect(drive()?.files.some((f) => f.name === "personal-secret.txt")).toBe(true);
    expect(homeChat()?.chat?.workspaceId).toBe("ws_personal");
    expect(requests()?.received?.map((r) => r.id)).toEqual(["req_personal"]);
  });

  it("cancels queued Drive downloads on Team A -> Team B switch so report.pdf is never read from grp_b", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        {
          id: "ws_team_a",
          group_id: "grp_a",
          name: "Acme A",
          kind: "team",
          org_id: "org_a",
          org_name: "Acme A",
        },
        {
          id: "ws_team_b",
          group_id: "grp_b",
          name: "Beta B",
          kind: "team",
          org_id: "org_b",
          org_name: "Beta B",
        },
      ],
    });
    t.api.on("GET", "/v1/comma/groups/grp_a/drive/tree", {
      entries: [
        { path: "slot1.txt", name: "slot1.txt", kind: "file", size: 4, modified_at: 1 },
        { path: "slot2.txt", name: "slot2.txt", kind: "file", size: 4, modified_at: 2 },
        {
          path: "report.pdf",
          name: "report.pdf",
          kind: "file",
          size: 4,
          modified_at: 3,
        },
      ],
    });
    t.api.on("GET", "/v1/comma/groups/grp_b/drive/tree", {
      entries: [
        {
          path: "report.pdf",
          name: "report.pdf",
          kind: "file",
          size: 4,
          modified_at: 4,
        },
      ],
    });
    t.api.on("GET", "/v1/comma/groups/grp_a/drive/file", "ACME");
    const releaseA1 = t.api.hold("GET", "/v1/comma/groups/grp_a/drive/file");
    const releaseA2 = t.api.hold("GET", "/v1/comma/groups/grp_a/drive/file");
    t.api.on("GET", "/v1/comma/groups/grp_b/drive/file", "BETA");

    const list = t.watch<WorkspacesValue>({ topic: "workspaces" });
    const drive = t.watch<DriveValue>({ topic: "drive" });
    await t.time.pass(200);
    expect(list()?.status).toBe("ready");
    expect(drive()?.files.some((f) => f.name === "report.pdf")).toBe(true);

    // Fill both transfer slots, then queue report.pdf as the 3rd download.
    const d1 = t.client
      .call("drive.download", { file: "synch:comma-drive:slot1.txt" })
      .catch(() => null);
    const d2 = t.client
      .call("drive.download", { file: "synch:comma-drive:slot2.txt" })
      .catch(() => null);
    const queued = t.client
      .call("drive.download", { file: "synch:comma-drive:report.pdf" })
      .catch((err) => err);
    await t.time.pass(50);

    // Switch to Team B while report.pdf is still queued behind the 2 permits.
    await t.client.call("workspace.select", { workspace: "ws_team_b" });
    await t.time.pass(100);
    releaseA1();
    releaseA2();
    await t.time.pass(100);
    await Promise.all([d1, d2]);
    const queuedResult = await queued;
    expect(queuedResult).toBeInstanceOf(Error);
    expect(
      t.api.requests.some((r) => r.path.startsWith("/v1/comma/groups/grp_b/drive/file"))
    ).toBe(false);
  });

  it("clears DriveCatalog personal search cache immediately on sign-out", async () => {
    const host = new FakeHost();
    const localDrive = new FakeLocalDrive();
    localDrive.put("comma-drive", [FakeLocalDrive.file("my-tax-return.pdf", 100)]);
    host.localDrive = localDrive;
    const t = setup(host);

    t.api.on("GET", WORKSPACES_URL, {
      data: [
        { id: "ws_personal", group_id: "grp_p", name: "Personal", kind: "standard" },
      ],
    });
    t.watch<WorkspacesValue>({ topic: "workspaces" });
    const search = t.watch<DriveSearchValue>({
      topic: "driveSearch",
      query: "tax",
      limit: "10",
    });
    await t.time.pass(300);
    expect(search()?.items.map((i) => i.entry.path)).toEqual(["my-tax-return.pdf"]);

    t.core.observeSession(signedOut());
    await t.time.pass(100);
    expect(search()?.items).toEqual([]);
  });

  it("drops late unscoped taskRequests response from Team A after switching to Team B", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        {
          id: "ws_team_a",
          group_id: "grp_a",
          name: "Acme A",
          kind: "team",
          org_id: "org_a",
          org_name: "Acme A",
        },
        {
          id: "ws_team_b",
          group_id: "grp_b",
          name: "Beta B",
          kind: "team",
          org_id: "org_b",
          org_name: "Beta B",
        },
      ],
    });
    t.api.on("GET", "/v1/comma/workspaces/ws_team_a/task-requests", {
      data: [
        {
          id: "req_team_a_stale",
          title: "Team A Stale",
          content: "a",
          status: "pending",
          decline_reason: null,
          task: null,
          created_at: 1,
          expires_at: null,
          sender: { id: "u_a", name: "Alice", email: "alice@acme.test" },
        },
      ],
    });
    const releaseSlowA = t.api.hold(
      "GET",
      "/v1/comma/workspaces/ws_team_a/task-requests"
    );
    t.api.on("GET", "/v1/comma/workspaces/ws_team_b/task-requests", {
      data: [
        {
          id: "req_team_b_fast",
          title: "Team B Fast",
          content: "b",
          status: "pending",
          decline_reason: null,
          task: null,
          created_at: 2,
          expires_at: null,
          sender: { id: "u_b", name: "Bob", email: "bob@beta.test" },
        },
      ],
    });

    t.watch<WorkspacesValue>({ topic: "workspaces" });
    await t.time.pass(100);
    const requests = t.watch<TaskRequestsValue>({ topic: "taskRequests" });
    await t.time.pass(50);

    // Switch to Team B before Team A's slow response arrives.
    await t.client.call("workspace.select", { workspace: "ws_team_b" });
    await t.time.pass(150);
    expect(requests()?.received?.map((r) => r.id)).toEqual(["req_team_b_fast"]);

    // Now Team A's stale response arrives late: must be ignored!
    releaseSlowA();
    await t.time.pass(150);
    expect(requests()?.received?.map((r) => r.id)).toEqual(["req_team_b_fast"]);
  });

  it("drops an in-flight DriveCatalog build from Account A after switching to Account B", async () => {
    const host = new FakeHost();
    const localDrive = new FakeLocalDrive();
    localDrive.pageSize = 1;
    localDrive.put("comma-drive", [
      FakeLocalDrive.file("account-a-secret.pdf", 100),
      FakeLocalDrive.file("account-a-page2.pdf", 101),
    ]);
    // Pause on page 2 AFTER Account A has already read account-a-secret.pdf from page 1.
    const rawList = localDrive.list.bind(localDrive);
    let listCalls = 0;
    localDrive.list = (input) => {
      listCalls += 1;
      if (listCalls === 2) localDrive.hold();
      return rawList(input);
    };
    host.localDrive = localDrive;
    const t = setup(host);

    t.api.on("GET", WORKSPACES_URL, {
      data: [
        { id: "ws_personal", group_id: "grp_p", name: "Personal", kind: "standard" },
      ],
    });
    t.watch<WorkspacesValue>({ topic: "workspaces" });
    await t.time.pass(100);

    const search = t.watch<DriveSearchValue>({
      topic: "driveSearch",
      query: "account-a",
      limit: "10",
    });
    await t.time.pass(50);
    expect(listCalls).toBeGreaterThanOrEqual(2);
    expect(localDrive.waiting).toBeGreaterThanOrEqual(1);

    // Switch to Account B after page 1 was read, then release page 2.
    t.core.observeSession(signedIn("user-2"));
    await t.time.pass(20);
    localDrive.put("comma-drive", [FakeLocalDrive.file("account-b-only.pdf", 200)]);
    localDrive.release();
    await t.time.pass(250);

    expect(search()?.items.some((i) => i.entry.path === "account-a-secret.pdf")).toBe(
      false
    );
  });

  it("grants fresh DriveTransfers concurrency permits to Team B while Team A downloads remain hung", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        {
          id: "ws_team_a",
          group_id: "grp_a",
          name: "Acme A",
          kind: "team",
          org_id: "org_a",
          org_name: "Acme A",
        },
        {
          id: "ws_team_b",
          group_id: "grp_b",
          name: "Beta B",
          kind: "team",
          org_id: "org_b",
          org_name: "Beta B",
        },
      ],
    });
    t.api.on("GET", "/v1/comma/groups/grp_a/drive/tree", {
      entries: [
        { path: "a1.txt", name: "a1.txt", kind: "file", size: 4, modified_at: 1 },
        { path: "a2.txt", name: "a2.txt", kind: "file", size: 4, modified_at: 2 },
      ],
    });
    t.api.on("GET", "/v1/comma/groups/grp_b/drive/tree", {
      entries: [
        { path: "b1.txt", name: "b1.txt", kind: "file", size: 4, modified_at: 3 },
      ],
    });
    t.api.on("GET", "/v1/comma/groups/grp_a/drive/file", "ACME");
    const releaseA1 = t.api.hold("GET", "/v1/comma/groups/grp_a/drive/file");
    const releaseA2 = t.api.hold("GET", "/v1/comma/groups/grp_a/drive/file");
    t.api.on("GET", "/v1/comma/groups/grp_b/drive/file", "BETA");

    t.watch<WorkspacesValue>({ topic: "workspaces" });
    const drive = t.watch<DriveValue>({ topic: "drive" });
    await t.time.pass(200);
    expect(drive()?.files.some((f) => f.name === "a1.txt")).toBe(true);

    // Saturate Team A's 2 permits and do NOT release them yet.
    const a1 = t.client
      .call("drive.download", { file: "synch:comma-drive:a1.txt" })
      .catch(() => null);
    const a2 = t.client
      .call("drive.download", { file: "synch:comma-drive:a2.txt" })
      .catch(() => null);
    await t.time.pass(50);

    // Selecting the same cold-start workspace Team A must NOT cancel Team A's in-flight downloads.
    await t.client.call("workspace.select", { workspace: "ws_team_a" });
    await t.time.pass(50);
    expect(drive()?.transfers).toHaveLength(2);

    // Switch to Team B while Team A's 2 requests are still hung: Team B downloads immediately!
    await t.client.call("workspace.select", { workspace: "ws_team_b" });
    await t.time.pass(200);
    expect(drive()?.files.some((f) => f.name === "b1.txt")).toBe(true);

    const b1 = await t.client.call("drive.download", {
      file: "synch:comma-drive:b1.txt",
    });
    expect(b1).toMatchObject({ transfer: expect.any(String) });

    releaseA1();
    releaseA2();
    await Promise.all([a1, a2]);
  });

  it("re-resolves exact team workspace when an in-flight auto bootstrap returns personal", async () => {
    const t = setup();
    t.api.on("POST", "/v1/comma/me/bootstrap", {
      status: "ready",
      workspace: { id: "ws_personal", group_id: "grp_p", name: "Personal" },
    });
    const releaseBootstrap = t.api.hold("POST", "/v1/comma/me/bootstrap");
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        {
          id: "ws_team_t",
          group_id: "grp_t",
          name: "Team T",
          kind: "team",
          org_id: "org_t",
          org_name: "Team T",
        },
      ],
    });
    const releaseWorkspaces = t.api.hold("GET", WORKSPACES_URL);
    t.api.on("POST", "/v1/comma/groups/grp_p/assistant-chat", {
      id: "conv_p",
      group_id: "grp_p",
      title: "Personal",
      kind: "user_chat",
      status: "open",
      messages: [],
    });
    t.api.on("POST", "/v1/comma/groups/grp_t/assistant-chat", {
      id: "conv_t",
      group_id: "grp_t",
      title: "Team T",
      kind: "user_chat",
      status: "open",
      messages: [],
    });

    // 1. Cold-start with no selected workspace: start unscoped auto resolution while workspaces list is still held.
    const first = t.client.call("chat.resolveWorkspaceChat", {});
    await t.time.pass(20);
    expect(t.api.requests.some((r) => r.path === "/v1/comma/me/bootstrap")).toBe(true);

    // 2. While auto bootstrap is still in flight, workspaces list resolves to Team T.
    const list = t.watch<WorkspacesValue>({ topic: "workspaces" });
    await t.time.pass(20);
    releaseWorkspaces();
    await t.time.pass(50);
    expect(list()?.status).toBe("ready");
    expect(list()?.workspaces.map((w) => w.id)).toEqual(["ws_team_t"]);

    // 3. Second unscoped resolve sees effectiveWorkspaceId = ws_team_t while auto is still in flight.
    const second = t.client.call("chat.resolveWorkspaceChat", {});
    await t.time.pass(20);

    // 4. Release auto bootstrap (returns ws_personal): neither caller may receive ws_personal!
    releaseBootstrap();
    await t.time.pass(100);
    const firstResult = await first;
    const secondResult = await second;
    expect(firstResult).toMatchObject({
      status: "ready",
      workspaceId: "ws_team_t",
      groupId: "grp_t",
      conversationId: "conv_t",
    });
    expect(secondResult).toMatchObject({
      status: "ready",
      workspaceId: "ws_team_t",
      groupId: "grp_t",
      conversationId: "conv_t",
    });
  });

  it("never publishes personal chat on a single live unscoped workspaceChat subscription when workspaces resolves to team while auto bootstrap is in flight", async () => {
    const t = setup();
    t.api.on("POST", "/v1/comma/me/bootstrap", {
      status: "ready",
      workspace: { id: "ws_personal", group_id: "grp_p", name: "Personal" },
    });
    const releaseBootstrap = t.api.hold("POST", "/v1/comma/me/bootstrap");
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        {
          id: "ws_team_t",
          group_id: "grp_t",
          name: "Team T",
          kind: "team",
          org_id: "org_t",
          org_name: "Team T",
        },
      ],
    });
    const releaseWorkspaces = t.api.hold("GET", WORKSPACES_URL);
    t.api.on("POST", "/v1/comma/groups/grp_p/assistant-chat", {
      id: "conv_p",
      group_id: "grp_p",
      title: "Personal",
      kind: "user_chat",
      status: "open",
      messages: [],
    });
    t.api.on("POST", "/v1/comma/groups/grp_t/assistant-chat", {
      id: "conv_t",
      group_id: "grp_t",
      title: "Team T",
      kind: "user_chat",
      status: "open",
      messages: [],
    });

    const seen: WorkspaceChatValue[] = [];
    t.client.subscribe(
      { topic: "workspaceChat" },
      (v) => seen.push(v as WorkspaceChatValue),
      () => undefined
    );
    await t.time.pass(20);
    expect(t.api.requests.some((r) => r.path === "/v1/comma/me/bootstrap")).toBe(true);

    // Workspaces list resolves to Team T while the single subscription's auto bootstrap is still held.
    const list = t.watch<WorkspacesValue>({ topic: "workspaces" });
    await t.time.pass(20);
    releaseWorkspaces();
    await t.time.pass(50);
    expect(list()?.status).toBe("ready");

    // Release auto bootstrap returning ws_personal: subscription must NEVER publish ws_personal and must converge to ws_team_t.
    releaseBootstrap();
    await t.time.pass(150);
    expect(seen.some((v) => v.chat?.workspaceId === "ws_personal")).toBe(false);
    expect(seen.at(-1)).toMatchObject({
      status: "ready",
      chat: { workspaceId: "ws_team_t", groupId: "grp_t", conversationId: "conv_t" },
    });
  });

  it("does not shadow team workspace when in-flight auto bootstrap fails with 403 or 500", async () => {
    for (const status of [403, 500] as const) {
      const t = setup();
      t.api.on("POST", "/v1/comma/me/bootstrap", () => json(status, { error: "nope" }));
      const releaseBootstrap = t.api.hold("POST", "/v1/comma/me/bootstrap");
      t.api.on("GET", WORKSPACES_URL, {
        data: [
          {
            id: "ws_team_t",
            group_id: "grp_t",
            name: "Team T",
            kind: "team",
            org_id: "org_t",
            org_name: "Team T",
          },
        ],
      });
      const releaseWorkspaces = t.api.hold("GET", WORKSPACES_URL);
      t.api.on("POST", "/v1/comma/groups/grp_t/assistant-chat", {
        id: "conv_t",
        group_id: "grp_t",
        title: "Team T",
        kind: "user_chat",
        status: "open",
        messages: [],
      });

      const first = t.client.call("chat.resolveWorkspaceChat", {});
      await t.time.pass(20);
      expect(t.api.requests.some((r) => r.path === "/v1/comma/me/bootstrap")).toBe(
        true
      );

      t.watch<WorkspacesValue>({ topic: "workspaces" });
      await t.time.pass(20);
      releaseWorkspaces();
      await t.time.pass(50);

      const second = t.client.call("chat.resolveWorkspaceChat", {});
      await t.time.pass(20);
      releaseBootstrap();
      await t.time.pass(100);

      expect(await first).toMatchObject({
        status: "ready",
        workspaceId: "ws_team_t",
        conversationId: "conv_t",
      });
      expect(await second).toMatchObject({
        status: "ready",
        workspaceId: "ws_team_t",
        conversationId: "conv_t",
      });
    }
  });

  it("restarts a live unscoped workspaceChat subscription from hidden to ready(T) when selected team finishes loading", async () => {
    const t = setup();
    t.api.on("GET", WORKSPACES_URL, {
      data: [
        {
          id: "ws_team_t",
          group_id: "grp_t",
          name: "Team T",
          kind: "team",
          org_id: "org_t",
          org_name: "Team T",
        },
      ],
    });
    const releaseWorkspaces = t.api.hold("GET", WORKSPACES_URL);
    t.api.on("POST", "/v1/comma/groups/grp_t/assistant-chat", {
      id: "conv_t",
      group_id: "grp_t",
      title: "Team T",
      kind: "user_chat",
      status: "open",
      messages: [],
    });

    // Select Team T while workspaces list is still loading.
    const list = t.watch<WorkspacesValue>({ topic: "workspaces" });
    await t.client.call("workspace.select", { workspace: "ws_team_t" });
    await t.time.pass(20);
    expect(list()?.status).toBe("loading");

    // Subscribe to unscoped workspaceChat: must fail closed to hidden without personal bootstrap.
    const homeChat = t.watch<WorkspaceChatValue>({ topic: "workspaceChat" });
    await t.time.pass(50);
    expect(homeChat()?.status).toBe("hidden");
    expect(t.api.requests.some((r) => r.path === "/v1/comma/me/bootstrap")).toBe(false);

    // Release workspaces list returning Team T: the SAME subscription must transition to ready(ws_team_t).
    releaseWorkspaces();
    await t.time.pass(150);
    expect(homeChat()?.status).toBe("ready");
    expect(homeChat()?.chat?.workspaceId).toBe("ws_team_t");
    expect(homeChat()?.chat?.conversationId).toBe("conv_t");
  });
});
