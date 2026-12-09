import { CoreClient, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { TaskRequestsValue } from "../src/contract.ts";
import { taskRequestInviteToken } from "../src/task-requests.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  offline,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const workspace = { group_id: "g", id: "wsp", name: "Work", status: "ready" };
const token = "A".repeat(43);
const owner = { id: "u1", name: "Owner", email: "owner@example.com" };
const sender = { id: "u2", name: "Sender", email: "sender@example.com" };

const pending = {
  id: "trq_1",
  sender,
  title: "Summarize Q3",
  content: "Summarize Q3 from the sheet",
  status: "pending",
  decline_reason: null,
  task: null,
  created_at: 1,
  expires_at: 2,
};
const target = {
  grant_id: "trg_2",
  workspace: { id: "wsp2", name: "Theirs", owner },
  mode: "review",
  daily_limit: 20,
  pending_limit: 10,
  sent_today: 0,
  pending: 0,
};

/** One organization's Swarm targets, as the server lists them. */
const swarmOrg = (swarms: { swarm_id: string; name: string }[]) => ({
  data: [{ org_id: "org_acme", org_name: "Acme Labs", swarms }],
});

function setup(kind?: "standard" | "team") {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [{ ...workspace, ...(kind ? { kind } : {}) }],
  });
  host.api.on("GET", "/v1/comma/workspaces/wsp/task-requests", { data: [pending] });
  host.api.on("GET", "/v1/comma/workspaces/wsp/task-request-grants", []);
  host.api.on("GET", "/v1/comma/task-request-targets", { data: [target] });
  host.api.on("GET", "/v1/comma/sent-task-requests", { data: [] });
  host.api.on("GET", "/v1/comma/provider-links", { data: [] });
  host.api.on("GET", "/v1/comma/workspaces/wsp/task-request-own", { mode: "review" });
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  let value: TaskRequestsValue | undefined;
  const topic: Topic = { topic: "taskRequests", prefer: "wsp" };
  client.subscribe(
    topic,
    (v) => (value = v as TaskRequestsValue),
    () => undefined
  );
  core.observeSession(signedIn());
  return { host, client, time: host.time!, api: host.api, shown: () => value };
}

describe("Settings › Task requests", () => {
  it("loads additional incoming requests, keeping the refreshed first page and direct lookups", async () => {
    const t = setup();
    const path = "/v1/comma/workspaces/wsp/task-requests";
    const older = { ...pending, id: "trq_older" };
    const direct = { ...pending, id: "trq_direct" };
    t.api.on("GET", path, (request) =>
      json(
        200,
        request.path.includes("cursor=")
          ? {
              data: [{ ...pending, title: "Stale duplicate" }, older],
              next_cursor: null,
            }
          : { data: [pending], next_cursor: "next" }
      )
    );
    t.api.on("GET", `${path}/trq_direct`, direct);

    await t.time.pass(100);
    expect(t.shown()?.incomingNextCursor).toBe("next");
    await t.client.call("taskRequests.moreIncoming", { workspace: "wsp" });
    await t.time.pass(100);
    expect(t.shown()?.received).toMatchObject([pending, older]);
    expect(t.shown()?.incomingNextCursor).toBeNull();

    await expect(
      t.client.call("taskRequests.getIncoming", {
        workspace: "wsp",
        request: direct.id,
      })
    ).resolves.toMatchObject(direct);
    t.api.on("GET", path, { data: [{ ...pending, title: "Fresh title" }] });
    await t.client.call("taskRequests.refresh", {});
    await t.time.pass(100);
    expect(t.shown()?.received).toMatchObject([
      { ...pending, title: "Fresh title" },
      older,
      direct,
    ]);
  });

  it("shows both sides, and reads again after the owner accepts", async () => {
    const t = setup();
    await t.time.pass(100);
    expect(t.shown()).toMatchObject({
      workspace: "wsp",
      incoming: [{ id: "trq_1", status: "pending" }],
      grants: [],
      targets: [{ grant_id: "trg_2" }],
      sent: [],
      error: false,
    });

    t.api.on("POST", "/v1/comma/workspaces/wsp/task-requests/trq_1/accept", {
      ...pending,
      status: "accepted",
      task: { group_id: "g", id: "t1" },
    });
    t.api.on("GET", "/v1/comma/workspaces/wsp/task-requests", { data: [] });
    const accepted = await t.client.call("taskRequests.accept", {
      workspace: "wsp",
      request: "trq_1",
      title: "Q3 summary",
    });
    expect(accepted).toEqual({ task: { group_id: "g", id: "t1" } });
    expect(
      t.api.seen("POST", "/v1/comma/workspaces/wsp/task-requests/trq_1/accept")[0]?.body
    ).toEqual({
      to: "task",
      title: "Q3 summary",
    });
    await t.time.pass(100);
    expect(t.shown()?.incoming).toEqual([]);
  });

  it("keeps organization replies for owner review and confirms uncertain posts without resending", async () => {
    const t = setup();
    const source = {
      kind: "personal_link",
      org_name: "Acme Labs",
      swarm_name: "Support Desk",
      destination: { provider: "slack", chat_id: "C_DEMO", thread_id: "DEMO_THREAD" },
      reply: {
        status: "publish_uncertain",
        draft: "I will send the summary shortly.",
        published_content: "The summary is ready.",
        published_at: null,
      },
    };
    const path = "/v1/comma/workspaces/wsp/task-requests";
    t.api.on("GET", path, { data: [{ ...pending, status: "accepted", cft: source }] });
    const publish = `${path}/trq_1/cft-reply/publish`;
    t.api.on("POST", publish, { ...pending, cft: source });
    await t.time.pass(100);
    expect(t.shown()?.received?.[0]?.cft).toEqual(source);
    await t.client.call("taskRequests.cftReply", {
      workspace: "wsp",
      request: "trq_1",
      action: "confirm",
    });
    expect(t.api.seen("POST", publish)[0]?.body).toEqual({ confirm_posted: true });
  });

  it("stops asking for Swarm targets while the server says Swarm requests are switched off", async () => {
    const t = setup("standard");
    const targets = "/v1/comma/workspaces/wsp/cft-swarm-targets";
    t.api.on("GET", "/v1/comma/workspaces/wsp/swarm-requests", {
      data: [],
      next_cursor: null,
    });
    let off = true;
    t.api.on("GET", targets, () =>
      off
        ? json(503, { error: "swarm_task_requests_disabled" })
        : json(200, { data: [] })
    );
    await t.time.pass(100);
    expect(t.api.seen("GET", targets)).toHaveLength(1);

    // Every read of the page within the next ten minutes leaves the targets alone.
    for (let i = 0; i < 3; i += 1) {
      await t.client.call("taskRequests.refresh", {});
      await t.time.pass(100);
    }
    expect(t.api.seen("GET", targets)).toHaveLength(1);
    expect(t.api.seen("GET", "/v1/comma/workspaces/wsp/swarm-requests")).toHaveLength(
      4
    );

    // Switched on later: the first read after ten minutes asks again.
    off = false;
    await t.time.pass(10 * 60_000);
    await t.client.call("taskRequests.refresh", {});
    await t.time.pass(100);
    expect(t.api.seen("GET", targets)).toHaveLength(2);
    expect(t.shown()?.swarmTargets).toEqual([]);
  });

  it("keeps Swarm targets and Sent separate from personal grants and Sent", async () => {
    const t = setup("standard");
    const sent = {
      id: "srq_acme",
      title: "Summarize Q3",
      content: "Review the sample sheet.",
      status: "dispatch_uncertain",
      report_content: null,
      created_at: 1000,
      recipient: {
        org_name: "Acme Labs",
        swarm_name: "Support Desk",
        dashboard_url: null,
      },
    };
    const path = "/v1/comma/workspaces/wsp/swarm-requests";
    t.api.on("GET", path, { data: [sent], next_cursor: null });
    t.api.on("GET", "/v1/comma/workspaces/wsp/cft-swarm-targets", {
      data: [
        {
          org_id: "org_acme",
          org_name: "Acme Labs",
          swarms: [{ swarm_id: "swarm_support", name: "Support Desk" }],
        },
      ],
    });
    t.api.on("POST", path, sent);
    await t.time.pass(100);
    expect(t.shown()).toMatchObject({
      sent: [],
      targets: [{ grant_id: "trg_2" }],
      swarmSent: { data: [sent], next_cursor: null },
      swarmTargets: [{ org_id: "org_acme", swarms: [{ swarm_id: "swarm_support" }] }],
      error: false,
    });
    await t.client.call("taskRequests.sendSwarm", {
      workspace: "wsp",
      org: "org_acme",
      swarm: "swarm_support",
      content: "Review the sample sheet.",
      title: "Summarize Q3",
      key: "request-1",
    });
    expect(t.api.seen("POST", path)[0]?.body).toEqual({
      org_id: "org_acme",
      project_id: "swarm_support",
      content: "Review the sample sheet.",
      title: "Summarize Q3",
      client_request_id: "request-1",
    });

    const events = "/v1/comma/groups/g/conversations/events";
    t.api.on("GET", "/v1/comma/groups/g/conversations", { data: [] });
    t.api.onStream(events);
    t.client.subscribe(
      { topic: "tasks", workspace: "" },
      () => undefined,
      () => undefined
    );
    await t.time.pass(100);
    expect(t.api.requests.map((call) => call.path)).toContain(
      `${events}?with=station_tasks,task_requests,swarm_task_requests`
    );
    t.api.on("GET", path, {
      data: [{ ...sent, status: "completed", report_content: "The summary is ready." }],
      next_cursor: null,
    });
    t.api.open(events)!.event({ type: "swarm_task_requests_invalidated" });
    await t.time.pass(100);
    expect(t.shown()?.swarmSent?.data[0]).toMatchObject({
      status: "completed",
      report_content: "The summary is ready.",
    });
  });

  it("drops a Swarm the server stopped offering once a send to it is refused, and keeps one behind a whitelist", async () => {
    const t = setup("standard");
    const targets = "/v1/comma/workspaces/wsp/cft-swarm-targets";
    const path = "/v1/comma/workspaces/wsp/swarm-requests";
    const support = { swarm_id: "swarm_support", name: "Support Desk" };
    const leads = { swarm_id: "swarm_leads", name: "Leads" };
    t.api.on("GET", path, { data: [], next_cursor: null });
    t.api.on("GET", targets, swarmOrg([support, leads]));
    await t.time.pass(100);
    const send = (swarm: string) =>
      t.client.call("taskRequests.sendSwarm", {
        workspace: "wsp",
        org: "org_acme",
        swarm,
        content: "Review the sample sheet.",
        title: "Summarize Q3",
        key: `request-${swarm}`,
      });

    // The whitelist refuses this sender; the Swarm is still offered, so the list is not read again.
    const reads = t.api.seen("GET", targets).length;
    t.api.on("POST", path, () =>
      json(403, { error: "inbound_whitelist_denied", code: "inbound_whitelist_denied" })
    );
    await expect(send("swarm_leads")).rejects.toMatchObject({
      code: "inbound_whitelist_denied",
      status: 403,
    });
    await t.time.pass(100);
    expect(t.api.seen("GET", targets)).toHaveLength(reads);

    // The server hid the Swarm after the list was read: the refusal reads the list again and it goes.
    t.api.on("GET", targets, swarmOrg([support]));
    t.api.on("POST", path, () => json(403, { error: "forbidden" }));
    await expect(send("swarm_leads")).rejects.toMatchObject({ code: "forbidden" });
    await t.time.pass(100);
    expect(t.shown()?.swarmTargets).toEqual([
      { org_id: "org_acme", org_name: "Acme Labs", swarms: [support] },
    ]);
  });

  it("waits for a Team Workspace still being set up, then shows its people", async () => {
    const t = setup("team");
    const provisioning = json(202, {
      error: "workspace_provisioning",
      retry_after_seconds: 3,
    });
    const grants = "/v1/comma/workspaces/wsp/task-request-grants";
    for (const path of [
      "/v1/comma/workspaces/wsp/task-requests",
      grants,
      "/v1/comma/workspaces/wsp/task-request-own",
      "/v1/comma/workspaces/wsp/swarm-requests",
      "/v1/comma/workspaces/wsp/cft-swarm-targets",
    ])
      t.api.on("GET", path, () => provisioning);
    await t.time.pass(100);
    // Still loading, not failed: the people are not known yet.
    expect(t.shown()).toMatchObject({ people: null, error: false });
    const asked = t.api.seen("GET", grants).length;
    await t.time.pass(2_000);
    expect(t.api.seen("GET", grants).length).toBe(asked);

    // Ready: the next read, after `retry_after_seconds`, shows the people.
    t.api.on("GET", "/v1/comma/workspaces/wsp/task-requests", { data: [pending] });
    t.api.on("GET", grants, []);
    t.api.on("GET", "/v1/comma/workspaces/wsp/task-request-own", { mode: "review" });
    t.api.on("GET", "/v1/comma/workspaces/wsp/swarm-requests", {
      data: [],
      next_cursor: null,
    });
    t.api.on("GET", "/v1/comma/workspaces/wsp/cft-swarm-targets", { data: [] });
    await t.time.pass(1_500);
    expect(t.api.seen("GET", grants).length).toBe(asked + 1);
    expect(t.shown()).toMatchObject({
      people: [{ email: "owner@example.com" }],
      error: false,
    });
  });

  it("says a failed read and reads again by itself, waiting longer each time", async () => {
    const t = setup("team");
    const grants = "/v1/comma/workspaces/wsp/task-request-grants";
    t.api.on("GET", grants, () => json(503, { error: "task_requests_unavailable" }));
    await t.time.pass(100);
    expect(t.shown()).toMatchObject({ people: null, error: true });
    const asked = () => t.api.seen("GET", grants).length;
    const first = asked();
    // 5 s, then 10 s: one read each.

    await t.time.pass(5_000);
    expect(asked()).toBe(first + 1);
    await t.time.pass(9_000);
    expect(asked()).toBe(first + 1);
    t.api.on("GET", grants, []);
    await t.time.pass(1_100);
    expect(asked()).toBe(first + 2);
    expect(t.shown()).toMatchObject({
      people: [{ email: "owner@example.com" }],
      error: false,
    });
    // Read: no more retries.
    await t.time.pass(120_000);
    expect(asked()).toBe(first + 2);
  });

  it("shows the people of a read even while the task stream keeps asking for new reads", async () => {
    const t = setup();
    const grants = "/v1/comma/workspaces/wsp/task-request-grants";
    // Each read is slower than the stream's resyncs: a new one is asked for before the last one answers.
    const first = t.api.hold("GET", grants);
    await t.time.pass(100);
    const second = t.api.hold("GET", grants);
    void t.client.call("taskRequests.refresh", {});
    await t.time.pass(100);
    first();
    await t.time.pass(100);
    expect(t.shown()?.people).toEqual([
      expect.objectContaining({ email: "owner@example.com" }),
    ]);
    second();
    await t.time.pass(100);
    expect(t.shown()).toMatchObject({ error: false });
  });

  it("marks the colleagues a Team Workspace's owner blocked, and blocks and unblocks by user id", async () => {
    const t = setup("team");
    const blocks = "/v1/comma/workspaces/wsp/task-request-blocks";
    t.api.on("GET", blocks, { data: [owner] });
    await t.time.pass(100);
    expect(t.shown()?.people).toEqual([
      expect.objectContaining({ id: "u1", blocked: true }),
    ]);

    t.api.on("POST", blocks, { blocked: true, user_id: "u2" });
    await t.client.call("taskRequests.block", { workspace: "wsp", user: "u2" });
    expect(t.api.seen("POST", blocks)[0]?.body).toEqual({ user_id: "u2" });

    t.api.on("DELETE", `${blocks}/u1`, { blocked: false, user_id: "u1" });
    await t.client.call("taskRequests.unblock", { workspace: "wsp", user: "u1" });
    expect(t.api.seen("DELETE", `${blocks}/u1`)).toHaveLength(1);
  });

  it("does not read Swarm requests when the workspace does not expose that feature", async () => {
    const t = setup();
    await t.time.pass(100);
    expect(t.api.seen("GET", "/v1/comma/workspaces/wsp/swarm-requests")).toEqual([]);
    expect(t.shown()).toMatchObject({ sent: [], error: false });
  });

  it("keeps an answered request on its sender's page, out of the waiting list", async () => {
    const t = setup();
    const answered = {
      ...pending,
      id: "trq_0",
      title: "Book the venue",
      status: "accepted",
      task: { group_id: "g", id: "t0" },
    };
    // The server lists only waiting requests unless asked for every status.
    t.api.on("GET", "/v1/comma/workspaces/wsp/task-requests", (request) =>
      json(200, {
        data: request.path.includes("status=all") ? [pending, answered] : [pending],
      })
    );
    await t.time.pass(100);
    expect(t.shown()?.incoming).toEqual([expect.objectContaining({ id: "trq_1" })]);
    expect(t.shown()?.received).toEqual([
      expect.objectContaining({ id: "trq_1", status: "pending" }),
      expect.objectContaining({ id: "trq_0", status: "accepted" }),
    ]);
  });

  it("reads the requests again when the owner's task stream says one came", async () => {
    const t = setup();
    const events = "/v1/comma/groups/g/conversations/events";
    t.api.on("GET", "/v1/comma/groups/g/conversations", { data: [] });
    t.api.onStream(events);
    t.client.subscribe(
      { topic: "tasks", workspace: "" },
      () => undefined,
      () => undefined
    );
    await t.time.pass(100);
    // The task list's stream asks for request changes beside the stations'.
    expect(t.api.requests.map((r) => r.path)).toContain(
      `${events}?with=station_tasks,task_requests`
    );

    const arrived = { ...pending, id: "trq_2", content: "Draft the notes" };
    t.api.on("GET", "/v1/comma/workspaces/wsp/task-requests", {
      data: [arrived, pending],
    });
    t.api.open(events)!.event({ type: "task_requests_invalidated", group_id: "g" });
    await t.time.pass(100);
    expect(t.shown()?.incoming?.map((r) => r.id)).toEqual(["trq_2", "trq_1"]);

    // A request that came while the stream was down: the reconnected stream's resync reads them again.
    const gap = { ...pending, id: "trq_gap" };
    t.api.on("GET", "/v1/comma/workspaces/wsp/task-requests", {
      data: [gap, arrived, pending],
    });
    t.api.open(events)!.event({
      type: "conversation_list_resync_required",
      group_id: "g",
      kind: "agent_task",
      version: "v9",
    });
    await t.time.pass(100);
    expect(t.shown()?.incoming?.map((r) => r.id)).toEqual([
      "trq_gap",
      "trq_2",
      "trq_1",
    ]);
  });

  it("accepts into a coding sandbox as the New task window chose it", async () => {
    const t = setup();
    await t.time.pass(100);
    const path = "/v1/comma/workspaces/wsp/task-requests/trq_1/accept";
    t.api.on("POST", path, {
      ...pending,
      status: "accepted",
      task: { group_id: "g", id: "t2" },
    });
    await t.client.call("taskRequests.accept", {
      workspace: "wsp",
      request: "trq_1",
      content: "Fix the build",
      run: {
        kind: "sandbox",
        repo: { owner: "acme", name: "api", baseRef: "main" },
        provider: "codex",
        accountId: "p1",
      },
    });
    expect(t.api.seen("POST", path)[0]?.body).toEqual({
      to: "task",
      content: "Fix the build",
      runs_on: { kind: "sandbox" },
      repo: { owner: "acme", name: "api", base_ref: "main" },
      model: { kind: "runtime", provider: "codex" },
      account_id: "p1",
    });
  });

  it("accepts into Comma's cloud with the workspace's Task model when no catalog model is named", async () => {
    const t = setup();
    await t.time.pass(100);
    const path = "/v1/comma/workspaces/wsp/task-requests/trq_1/accept";
    t.api.on("POST", path, {
      ...pending,
      status: "accepted",
      task: { group_id: "g", id: "t3" },
    });
    await t.client.call("taskRequests.accept", {
      workspace: "wsp",
      request: "trq_1",
      content: "Summarize Q3",
      run: { kind: "cloud" },
    });
    expect(t.api.seen("POST", path)[0]?.body).toEqual({
      to: "task",
      content: "Summarize Q3",
      runs_on: { kind: "salix" },
    });
  });

  it("forwards reasoning_effort when accepting into cloud, sandbox, or station", async () => {
    const t = setup();
    await t.time.pass(100);
    const path = "/v1/comma/workspaces/wsp/task-requests/trq_1/accept";
    t.api.on("POST", path, {
      ...pending,
      status: "accepted",
      task: { group_id: "g", id: "t4" },
    });
    await t.client.call("taskRequests.accept", {
      workspace: "wsp",
      request: "trq_1",
      content: "Deep review",
      run: { kind: "cloud", model: "gpt-6-astra", effort: "xhigh" },
    });
    await t.client.call("taskRequests.accept", {
      workspace: "wsp",
      request: "trq_1",
      content: "Fix tests",
      run: {
        kind: "sandbox",
        repo: { owner: "acme", name: "api" },
        provider: "codex",
        model: "gpt-6-astra",
        effort: "xhigh",
      },
    });
    await t.client.call("taskRequests.accept", {
      workspace: "wsp",
      request: "trq_1",
      content: "Run locally",
      run: {
        kind: "station",
        station: "st_1",
        provider: "codex",
        model: "gpt-6-astra",
        effort: "xhigh",
      },
    });
    const bodies = t.api.seen("POST", path).map((r) => r.body);
    expect(bodies).toEqual([
      {
        to: "task",
        content: "Deep review",
        model: {
          kind: "catalog",
          model: "gpt-6-astra",
          reasoning_effort: "xhigh",
          allow_paid: true,
        },
      },
      {
        to: "task",
        content: "Fix tests",
        runs_on: { kind: "sandbox" },
        repo: { owner: "acme", name: "api" },
        model: {
          kind: "runtime",
          provider: "codex",
          model: "gpt-6-astra",
          reasoning_effort: "xhigh",
        },
      },
      {
        to: "task",
        content: "Run locally",
        runs_on: { kind: "station", device_id: "st_1" },
        model: {
          kind: "runtime",
          provider: "codex",
          model: "gpt-6-astra",
          reasoning_effort: "xhigh",
        },
      },
    ]);
  });

  it("accepts an invite from its link and sends through the grant once per key", async () => {
    const t = setup();
    await t.time.pass(100);
    const back = { workspace: { id: "wsp", name: "Mine" }, mode: "review" };
    t.api.on("GET", `/v1/comma/task-request-invites/${token}`, {
      workspace: target.workspace,
      mode: "review",
      own: false,
      back,
      expires_at: 1_720_600_000,
    });
    const link = `https://comma.test/#/settings?category=task-requests&invite=${token}`;
    await expect(
      t.client.call("taskRequests.invitePreview", { invite: link, workspace: "wsp" })
    ).resolves.toEqual({
      workspace: target.workspace,
      own: false,
      back,
      expiresAt: 1_720_600_000,
    });
    expect(t.api.seen("GET", `/v1/comma/task-request-invites/${token}`)[0]?.path).toBe(
      `/v1/comma/task-request-invites/${token}?workspace_id=wsp`
    );
    t.api.on("POST", `/v1/comma/task-request-invites/${token}/accept`, {
      ...target,
      reciprocal: true,
    });
    // Accepted in the person's own workspace, the inviter may send back to it.
    await expect(
      t.client.call("taskRequests.acceptInvite", { invite: link, workspace: "wsp" })
    ).resolves.toEqual({ reciprocal: true });
    const accepts = t.api.seen(
      "POST",
      `/v1/comma/task-request-invites/${token}/accept`
    );
    expect(accepts).toHaveLength(1);
    expect(accepts[0]?.body).toEqual({ workspace_id: "wsp" });

    t.api.on("POST", "/v1/comma/task-request-targets/trg_2/requests", {
      id: "trq_9",
      workspace: target.workspace,
      title: "Draft notes",
      content: "Draft notes",
      status: "pending",
      decline_reason: null,
      task_status: null,
      reply: null,
      created_at: 3,
    });
    const sent = await t.client.call("taskRequests.send", {
      grant: "trg_2",
      content: "  Draft notes ",
      key: "send-1",
      workspace: "wsp",
    });
    expect(sent).toEqual({ status: "pending" });
    expect(
      t.api.seen("POST", "/v1/comma/task-request-targets/trg_2/requests")[0]?.body
    ).toEqual({
      content: "Draft notes",
      client_request_id: "send-1",
      // The sender's own Workspace it was written in: its Router hears how it went.
      sender_workspace_id: "wsp",
    });
  });

  it("links a chat account from the link a bot posted", async () => {
    const t = setup();
    await t.time.pass(100);
    const path = `/v1/comma/provider-link-requests/${token}`;
    t.api.on("GET", path, { provider: "slack", name: "Sam" });
    t.api.on("POST", `${path}/accept`, {
      id: "pul_1",
      provider: "slack",
      name: "Sam",
      linked_at: 5,
    });
    const url = `https://comma.test/#/settings?category=task-requests&link=${token}`;
    expect(await t.client.call("taskRequests.linkPreview", { link: url })).toEqual({
      provider: "slack",
      name: "Sam",
    });
    t.api.on("GET", "/v1/comma/provider-links", {
      data: [
        {
          id: "pul_1",
          provider: "slack",
          name: "Sam",
          email: "sam@x.test",
          workspace: "Acme",
          linked_at: 5,
        },
      ],
    });
    await t.client.call("taskRequests.acceptLink", { link: url });
    await t.time.pass(100);
    expect(t.shown()?.links).toEqual([
      {
        id: "pul_1",
        provider: "slack",
        name: "Sam",
        email: "sam@x.test",
        workspace: "Acme",
        bot: null,
        linked_at: 5,
      },
    ]);
  });

  it("sets how the workspace takes its owner's own requests", async () => {
    const t = setup();
    await t.time.pass(100);
    expect(t.shown()?.own).toBe("review");
    const path = "/v1/comma/workspaces/wsp/task-request-own";
    t.api.on("PATCH", path, { mode: "auto_accept" });
    t.api.on("GET", path, { mode: "auto_accept" });
    await t.client.call("taskRequests.setOwnMode", {
      workspace: "wsp",
      mode: "auto_accept",
    });
    await t.time.pass(100);
    expect(t.api.seen("PATCH", path)[0]?.body).toEqual({ mode: "auto_accept" });
    expect(t.shown()?.own).toBe("auto_accept");
  });

  it("refuses what is not an invite link without a request", async () => {
    const t = setup();
    await t.time.pass(100);
    await expect(
      t.client.call("taskRequests.acceptInvite", { invite: "https://comma.test/s/abc" })
    ).rejects.toMatchObject({ code: "invalid_params" });
    expect(taskRequestInviteToken(token)).toBe(token);
    expect(
      taskRequestInviteToken(
        `https://x.test/#/settings?invite=${token}&category=task-requests`
      )
    ).toBe(token);
  });

  it("reads again once a new account's Workspace is ready, without a reload", async () => {
    const t = setup();
    // Signed in before the Workspace made at sign-in is there: the page has no workspace to invite from.
    t.api.on("GET", "/v1/comma/workspaces", { data: [] });
    await t.time.pass(100);
    expect(t.shown()).toMatchObject({ workspace: null });

    // The Workspace is ready and another surface reads the list: the page reads its lists for it.
    t.api.on("GET", "/v1/comma/workspaces", { data: [workspace] });
    t.client.subscribe(
      { topic: "workspace" },
      () => undefined,
      () => undefined
    );
    await t.time.pass(100);
    expect(t.shown()).toMatchObject({ workspace: "wsp", grants: [] });
  });

  it("hides a decided sent request on the server and resolves one-way grant avatars", async () => {
    const t = setup();
    t.api.on("GET", "/v1/comma/workspaces/wsp/task-request-grants", [
      {
        id: "trg_oneway",
        status: "active",
        mode: "review",
        daily_limit: 20,
        pending_limit: 10,
        grantee: {
          id: "u3",
          name: "Grantee",
          email: "g@example.com",
          avatar_id: "avt_3",
        },
        created_at: 10,
      },
    ]);
    await t.time.pass(100);
    expect(t.shown()?.people?.find((p) => p.id === "u3")?.avatar).toEqual({
      source: "grant-avatar",
      workspace: "wsp",
      grant: "trg_oneway",
      revision: "avt_3",
    });

    t.api.on("DELETE", "/v1/comma/sent-task-requests/trq_done", { hidden: true });
    await expect(
      t.client.call("taskRequests.hide", { request: "trq_done" })
    ).resolves.toBeNull();
    expect(t.api.seen("DELETE", "/v1/comma/sent-task-requests/trq_done")).toHaveLength(
      1
    );
  });

  it("keeps the lists it had and says a read failed", async () => {
    const t = setup();
    await t.time.pass(100);
    t.api.on("GET", "/v1/comma/sent-task-requests", offline());
    await t.client.call("taskRequests.refresh", {});
    await t.time.pass(100);
    expect(t.shown()).toMatchObject({
      incoming: [{ id: "trq_1" }],
      sent: [],
      error: true,
    });
  });

  it("enforces the 1000 UTF-8 byte limit on decline reasons", async () => {
    const t = setup();
    await t.time.pass(100);
    const overLimit = "中".repeat(334);
    await expect(
      t.client.call("taskRequests.decline", {
        workspace: "wsp",
        request: "trq_1",
        reason: overLimit,
      })
    ).rejects.toThrow(/reason is invalid/);
    expect(
      t.api.seen("POST", "/v1/comma/workspaces/wsp/task-requests/trq_1/decline")
    ).toHaveLength(0);

    const atLimit = "中".repeat(333);
    t.api.on("POST", "/v1/comma/workspaces/wsp/task-requests/trq_1/decline", {
      id: "trq_1",
      sender: { id: "u2", name: "Sender", email: "sender@example.com" },
      title: "Summarize Q3",
      content: "Summarize Q3 from the sheet",
      status: "declined",
      decline_reason: atLimit,
      task: null,
      created_at: 1,
      expires_at: 2,
    });
    await expect(
      t.client.call("taskRequests.decline", {
        workspace: "wsp",
        request: "trq_1",
        reason: atLimit,
      })
    ).resolves.toBeNull();
    expect(
      t.api.seen("POST", "/v1/comma/workspaces/wsp/task-requests/trq_1/decline")
    ).toHaveLength(1);
  });

  it("updates sender-owned sent request lifecycle and archives incoming requests", async () => {
    const t = setup();
    const sentItem = {
      id: "trq_sent_1",
      workspace: { id: "wsp2", name: "Theirs", owner },
      title: "Check weather",
      content: "Check weather today",
      status: "accepted",
      sender_status: "replied",
      sender_archived_at: null,
      decline_reason: null,
      task_status: "completed",
      reply: "Sunny 22C",
      created_at: 10,
      decided_at: 11,
      task_updated_at: 12,
    };
    const receivedItem = {
      ...pending,
      id: "trq_in_done",
      status: "accepted",
      task: { id: "t1", group_id: "g" },
      task_status: "archived",
      sender_cancelled: true,
      recipient_archived_at: null,
    };
    t.api.on("GET", "/v1/comma/sent-task-requests", { data: [sentItem] });
    t.api.on("GET", "/v1/comma/workspaces/wsp/task-requests", { data: [receivedItem] });
    await t.client.call("taskRequests.refresh", {});
    await t.time.pass(100);

    expect(t.shown()?.sent?.[0]).toMatchObject({
      id: "trq_sent_1",
      sender_status: "replied",
      sender_archived_at: null,
    });
    expect(t.shown()?.received?.[0]).toMatchObject({
      id: "trq_in_done",
      task_status: "archived",
      sender_cancelled: true,
      recipient_archived_at: null,
    });

    t.api.on("PATCH", "/v1/comma/sent-task-requests/trq_sent_1", {
      ...sentItem,
      sender_status: "cancelled",
      task_status: "cancelled",
    });
    await expect(
      t.client.call("taskRequests.updateSent", {
        request: "trq_sent_1",
        action: "cancel",
      })
    ).resolves.toMatchObject({
      id: "trq_sent_1",
      sender_status: "cancelled",
      task_status: "cancelled",
    });
    expect(
      t.api.seen("PATCH", "/v1/comma/sent-task-requests/trq_sent_1")[0]?.body
    ).toEqual({ action: "cancel" });

    t.api.on("POST", "/v1/comma/workspaces/wsp/task-requests/trq_in_done/archive", {
      ...receivedItem,
      recipient_archived_at: 20,
    });
    await expect(
      t.client.call("taskRequests.archiveIncoming", {
        workspace: "wsp",
        request: "trq_in_done",
      })
    ).resolves.toBeNull();
    expect(
      t.api.seen("POST", "/v1/comma/workspaces/wsp/task-requests/trq_in_done/archive")
    ).toHaveLength(1);
  });

  it("drops a paginated incoming request from incomingExtras before re-reading on archiveIncoming", async () => {
    const t = setup();
    const path = "/v1/comma/workspaces/wsp/task-requests";
    const page2Declined = {
      ...pending,
      id: "trq_page2_declined",
      status: "declined",
      recipient_archived_at: null,
    };
    let archived = false;
    t.api.on("GET", path, (request) =>
      json(
        200,
        request.path.includes("cursor=")
          ? { data: archived ? [] : [page2Declined], next_cursor: null }
          : { data: [pending], next_cursor: archived ? null : "cur_2" }
      )
    );
    t.api.on("POST", `${path}/${page2Declined.id}/archive`, () => {
      archived = true;
      return json(200, { ...page2Declined, recipient_archived_at: 99 });
    });

    await t.time.pass(100);
    await t.client.call("taskRequests.moreIncoming", { workspace: "wsp" });
    await t.time.pass(100);
    expect(t.shown()?.received?.map((r) => r.id)).toEqual([
      "trq_1",
      "trq_page2_declined",
    ]);

    await expect(
      t.client.call("taskRequests.archiveIncoming", {
        workspace: "wsp",
        request: page2Declined.id,
      })
    ).resolves.toBeNull();
    await t.time.pass(100);
    expect(t.shown()?.received?.map((r) => r.id)).toEqual(["trq_1"]);
  });
});
