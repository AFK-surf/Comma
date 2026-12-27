import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { ResolvedWorkspace, WorkspacesValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  offline,
  signedIn,
  signedOut,
  startTestCore,
} from "../src/testing/index.ts";
import { SWITCH_PREPARE_MS } from "../src/workspaces.ts";

const FLAGS = "/v1/comma/me/desktop-flags";
const LIST = "/v1/comma/workspaces";
/** A workspace's balance as the server answers it. */
const balance = (id: string) => ({
  billing_account_id: `billing-${id}`,
  current_credits: 1,
  active_grants: [],
});
const ws = (id: string) => ({ id, group_id: `grp_${id}`, name: id });

function setup(host = new FakeHost()) {
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const watch = (topic: Topic) => {
    const k = topicKey(topic);
    client.subscribe(
      topic,
      (v) => values.set(k, v),
      () => undefined
    );
    return () => values.get(k) as ResolvedWorkspace;
  };
  core.observeSession(signedIn());
  return { core, client, time: host.time!, api: host.api, watch };
}

describe("the workspace a surface works in", () => {
  it("loads a workspace already watched before the session is ready", async () => {
    const t = setup();
    t.core.observeSession(signedOut());
    t.api.on("GET", LIST, { data: [ws("a")] });
    const active = t.watch({ topic: "workspace" });
    await t.time.pass(100);
    expect(active().status).toBe("loading");

    t.core.observeSession(signedIn("user-1", { generation: 3 }));
    await t.time.pass(100);
    expect(active()).toEqual({
      status: "ready",
      workspace: { id: "a", groupId: "grp_a", name: "a" },
      selected: false,
    });
  });

  it("is the preferred one when the account has it, else the first", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("a"), ws("b")] });
    const kept = t.watch({ topic: "workspace", prefer: "b" });
    const gone = t.watch({ topic: "workspace", prefer: "deleted" });
    await t.time.pass(100);
    expect(kept()).toEqual({
      status: "ready",
      workspace: { id: "b", groupId: "grp_b", name: "b" },
    });
    expect(gone()).toEqual({
      status: "ready",
      workspace: { id: "a", groupId: "grp_a", name: "a" },
    });
  });

  it("is read once for the surfaces that ask while a read of it is under way", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("a"), ws("b")] });
    const answer = t.api.hold("GET", LIST);
    const first = t.watch({ topic: "workspace" });
    await t.time.pass(100);
    const second = t.watch({ topic: "workspace", prefer: "b" });
    await t.time.pass(100);
    answer();
    await t.time.pass(100);
    expect(first().workspace?.id).toBe("a");
    expect(second().workspace?.id).toBe("b");
    expect(t.api.seen("GET", LIST)).toHaveLength(1);
  });

  it("is none when the account has no workspace, and says when the list could not be read", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [] });
    const none = t.watch({ topic: "workspace", prefer: "a" });
    await t.time.pass(100);
    expect(none()).toEqual({ status: "ready", workspace: null });

    const u = setup();
    u.api.on("GET", LIST, () => offline());
    const failed = u.watch({ topic: "workspace", prefer: "a" });
    await u.time.pass(100);
    expect(failed()).toEqual({ status: "error", workspace: null });
  });
});

describe("a Team Workspace's org", () => {
  it("carries the org's slug, icon URL and role, and nothing on a workspace from an older server", async () => {
    const t = setup();
    const icon = "/v1/comma/workspaces/ws_team/org-icon?v=abc";
    t.api.on("GET", LIST, {
      data: [
        {
          ...ws("ws_team"),
          kind: "team",
          org_id: "org_1",
          org_name: "Acme",
          org_slug: "acme",
          org_icon_url: icon,
          org_icon_hash: "abc",
          org_role: "admin",
          org_status: "active",
        },
        {
          ...ws("mine"),
          kind: "standard",
          org_slug: null,
          org_icon_url: null,
          org_role: null,
        },
        ws("old"),
      ],
    });
    const team = t.watch({ topic: "workspace", prefer: "ws_team" });
    const mine = t.watch({ topic: "workspace", prefer: "mine" });
    const old = t.watch({ topic: "workspace", prefer: "old" });
    await t.time.pass(100);
    expect(team().workspace).toEqual({
      id: "ws_team",
      groupId: "grp_ws_team",
      name: "ws_team",
      kind: "team",
      orgId: "org_1",
      orgName: "Acme",
      orgSlug: "acme",
      orgIconUrl: icon,
      orgIconHash: "abc",
      orgRole: "admin",
      orgStatus: "active",
    });
    expect(mine().workspace).toEqual({
      id: "mine",
      groupId: "grp_mine",
      name: "mine",
      kind: "standard",
    });
    expect(old().workspace).toEqual({ id: "old", groupId: "grp_old", name: "old" });
  });
});

describe("a Team Workspace's org changed by another member", () => {
  it("shows when the window comes back, read at most once per interval", async () => {
    const t = setup();
    const team = (hash: string) => ({
      ...ws("ws_team"),
      kind: "team",
      org_id: "org_1",
      org_name: "Acme",
      org_icon_hash: hash,
    });
    t.api.on("GET", LIST, { data: [team("haowen")] });
    const list = t.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    await t.time.pass(100);
    expect(list().workspaces[0]?.orgIconHash).toBe("haowen");

    // An admin puts the icon back; this client's sidebar stays shown, so nothing restarts its read.
    t.api.on("GET", LIST, { data: [team("original")] });
    await t.time.pass(60_000);
    expect(list().workspaces[0]?.orgIconHash).toBe("haowen");

    await t.client.call("workspace.refresh", { minIntervalMs: 30_000 });
    await t.time.pass(100);
    expect(list().workspaces[0]?.orgIconHash).toBe("original");
    expect(t.api.seen("GET", LIST)).toHaveLength(2);

    // Focus again soon after: no second read.
    await t.client.call("workspace.refresh", { minIntervalMs: 30_000 });
    await t.time.pass(100);
    expect(t.api.seen("GET", LIST)).toHaveLength(2);
  });
});

describe("the workspace the app works in", () => {
  it("is the selected one on every surface that prefers none, until the account signs out", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("a"), ws("b")] });
    const active = t.watch({ topic: "workspace" });
    const preferred = t.watch({ topic: "workspace", prefer: "a" });
    await t.time.pass(100);
    expect(active().workspace?.id).toBe("a");

    await t.client.call("workspace.select", { workspace: "b" });
    await t.time.pass(100);
    expect(active().workspace?.id).toBe("b");
    expect(preferred().workspace?.id).toBe("a");

    t.core.observeSession(signedOut());
    await t.time.pass(100);
    t.core.observeSession(signedIn("user-1", { generation: 3 }));
    // A surface shown after signing in again, preferring one the account does not have.
    const again = t.watch({ topic: "workspace", prefer: "deleted" });
    await t.time.pass(100);
    expect(again().workspace?.id).toBe("a");
  });

  it("falls back to the first when the selected one is revoked", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("a"), ws("b")] });
    const active = t.watch({ topic: "workspace" });
    await t.time.pass(100);
    await t.client.call("workspace.select", { workspace: "b" });
    await t.time.pass(100);
    expect(active().workspace?.id).toBe("b");

    t.api.on("GET", LIST, { data: [ws("a")] });
    // Opening another workspace view triggers a UI-driven refresh (replay-safe).
    t.watch({ topic: "workspace", prefer: "a" });
    await t.time.pass(100);
    expect(active().workspace?.id).toBe("a");
  });

  it("says whether the server lets the account create a team workspace, and not when it does not say", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("own")] });
    const list = t.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    await t.time.pass(100);
    expect(list()).toMatchObject({ status: "ready", canCreateTeamWorkspace: false });

    t.api.on("GET", LIST, { data: [ws("own")], can_create_team_workspace: true });
    await t.client.call("workspace.refresh", {});
    await t.time.pass(100);
    expect(list()).toMatchObject({ status: "ready", canCreateTeamWorkspace: true });
  });

  it("serializes desktop flags and publishes both effective values without another list read", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("own")] });
    const list = t.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    await t.time.pass(100);
    const reads = t.api.seen("GET", LIST).length;
    t.api.on("PUT", FLAGS, ({ body }) =>
      json(200, {
        ok: true,
        proactivity_enabled: true,
        point_to_ask_enabled: Object.hasOwn(body as object, "point_to_ask_enabled"),
      })
    );
    const release = t.api.hold("PUT", FLAGS);
    const first = t.client.call("workspace.updateDesktopFlags", {
      proactivity_enabled: true,
    });
    const second = t.client.call("workspace.updateDesktopFlags", {
      point_to_ask_enabled: true,
    });
    await t.time.pass(100);
    const writes = () => t.api.seen("PUT", FLAGS).map((r) => r.body);
    expect(writes()).toEqual([{ proactivity_enabled: true }]);
    expect(list().proactivityEnabled).toBeUndefined();
    release();
    await t.time.pass(100);
    await Promise.all([first, second]);
    expect(writes()[1]).toEqual({ point_to_ask_enabled: true });
    expect(list()).toMatchObject({ proactivityEnabled: true, pointToAskEnabled: true });
    expect(t.api.seen("GET", LIST)).toHaveLength(reads);
  });

  it("keeps effective desktop flags on failure and honors an admin stop despite a late list", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("own")], proactivity_enabled: true });
    const list = t.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    const ask = () =>
      t.client.call("workspace.updateDesktopFlags", { point_to_ask_enabled: true });
    await t.time.pass(100);
    t.api.on("PUT", FLAGS, json(403, { error: "forbidden" }));
    await expect(ask()).rejects.toMatchObject({ status: 403 });
    expect(list().proactivityEnabled).toBe(true);
    expect(list().pointToAskEnabled).toBe(true);
    const release = t.api.hold("GET", LIST);
    const reading = t.client.call("workspace.refresh", {});
    await t.time.pass(100);
    t.api.on("PUT", FLAGS, {
      ok: true,
      proactivity_enabled: false,
      point_to_ask_enabled: false,
    });
    const saving = ask();
    await t.time.pass(100);
    expect(list().proactivityEnabled).toBeUndefined();
    expect(list().pointToAskEnabled).toBe(true);
    release();
    await t.time.pass(100);
    await Promise.all([reading, saving]);
    expect(list().proactivityEnabled).toBeUndefined();
  });

  it("drops desktop flags and pending writes across sign-out and account changes", async () => {
    const t = setup();
    t.api.on("GET", LIST, {
      data: [ws("own")],
      proactivity_enabled: true,
      point_to_ask_enabled: true,
    });
    const list = t.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    await t.time.pass(100);
    t.api.on("PUT", FLAGS, {
      ok: true,
      proactivity_enabled: false,
      point_to_ask_enabled: true,
    });
    const release = t.api.hold("PUT", FLAGS);
    const write = () =>
      t.client.call("workspace.updateDesktopFlags", { proactivity_enabled: false });
    const writes = Promise.allSettled([write(), write()]);
    await t.time.pass(100);
    t.core.observeSession(signedOut());
    await t.time.pass(100);
    expect(list().proactivityEnabled).toBeUndefined();
    expect(list().pointToAskEnabled).toBeUndefined();
    t.api.on("GET", LIST, { data: [ws("next")] });
    t.core.observeSession(signedIn("user-2", { generation: 3 }));
    release();
    await t.time.pass(100);
    expect((await writes).map((result) => result.status)).toEqual([
      "rejected",
      "rejected",
    ]);
    expect(t.api.seen("PUT", FLAGS)).toHaveLength(1);
    expect(list().workspaces[0]?.id).toBe("next");
    expect(list().proactivityEnabled).toBeUndefined();
    expect(list().pointToAskEnabled).toBe(true);
    expect(list().homeSpacesEnabled).toBeUndefined();
  });

  it("tracks home_spaces_enabled (default off) and updates via workspace.updateDesktopFlags", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("own")], home_spaces_enabled: false });
    const list = t.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    await t.time.pass(100);
    expect(list().homeSpacesEnabled).toBeUndefined();

    t.api.on("PUT", FLAGS, ({ body }) =>
      json(200, {
        ok: true,
        proactivity_enabled: false,
        point_to_ask_enabled: true,
        home_spaces_enabled:
          (body as { home_spaces_enabled?: boolean }).home_spaces_enabled === true,
      })
    );

    await t.client.call("workspace.updateDesktopFlags", { home_spaces_enabled: true });
    await t.time.pass(50);
    expect(list().homeSpacesEnabled).toBe(true);

    await t.client.call("workspace.updateDesktopFlags", { home_spaces_enabled: false });
    await t.time.pass(50);
    expect(list().homeSpacesEnabled).toBeUndefined();
  });

  it("keeps Point to Ask enabled when ready regardless of Proactivity or wire flag", async () => {
    const t = setup();
    const data = [ws("own")];
    t.api.on("GET", LIST, { data, proactivity_enabled: true });
    const list = t.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    await t.time.pass(100);
    expect(list().pointToAskEnabled).toBe(true);
    expect(list().proactivityEnabled).toBe(true);

    for (const value of [true, false, "true", 1, null, undefined]) {
      t.api.on("GET", LIST, { data, point_to_ask_enabled: value });
      await t.client.call("workspace.refresh", {});
      await t.time.pass(100);
      expect(list().pointToAskEnabled).toBe(true);
      expect(list().proactivityEnabled).toBeUndefined();
    }
    t.api.on("GET", LIST, () => offline());
    await t.client.call("workspace.refresh", {}).catch(() => undefined);
    await t.time.pass(100);
    expect(list().status).toBe("ready");
    expect(list().pointToAskEnabled).toBe(true);
  });

  it("offers Proactivity only while the server's list says so", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("own")] });
    const list = t.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    await t.time.pass(100);
    expect(list().status).toBe("ready");
    expect(list().proactivityEnabled).toBeUndefined();

    t.api.on("GET", LIST, { data: [ws("own")], proactivity_enabled: true });
    await t.client.call("workspace.refresh", {});
    await t.time.pass(100);
    expect(list().proactivityEnabled).toBe(true);

    // A read that fails is no answer: Proactivity is off until the server says so again.
    t.api.on("GET", LIST, () => offline());
    await t.client.call("workspace.refresh", {}).catch(() => undefined);
    await t.time.pass(100);
    expect(list()).toMatchObject({ status: "ready" });
    expect(list().proactivityEnabled).toBeUndefined();

    t.api.on("GET", LIST, { data: [ws("own")], proactivity_enabled: true });
    await t.client.call("workspace.refresh", {});
    await t.time.pass(100);
    expect(list().proactivityEnabled).toBe(true);

    // The server turned it off again (or stopped saying): the next list ends it.
    t.api.on("GET", LIST, { data: [ws("own")] });
    await t.client.call("workspace.refresh", {});
    await t.time.pass(100);
    expect(list().proactivityEnabled).toBeUndefined();
  });

  it("keeps Point to Ask enabled after switching accounts", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("own")], point_to_ask_enabled: true });
    const list = t.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    await t.time.pass(100);
    expect(list().pointToAskEnabled).toBe(true);
    t.api.on("GET", LIST, { data: [ws("next")], proactivity_enabled: true });
    t.core.observeSession(signedOut());
    t.core.observeSession(signedIn("user-2", { generation: 3 }));
    await t.time.pass(100);
    expect(list().workspaces[0]?.id).toBe("next");
    expect(list().pointToAskEnabled).toBe(true);
    expect(list().proactivityEnabled).toBe(true);
  });

  it("keeps Proactivity off after a restart until the server says so again, while Point to Ask stays enabled", async () => {
    const host = new FakeHost();
    const t = setup(host);
    t.api.on("GET", LIST, {
      data: [ws("own")],
      proactivity_enabled: true,
      point_to_ask_enabled: true,
    });
    const list = t.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    await t.time.pass(100);
    expect(list().proactivityEnabled).toBe(true);
    expect(list().pointToAskEnabled).toBe(true);

    // The server turns it off while this core is closed, and the next start cannot read the list yet.
    t.client.close();
    await t.core.close();
    t.api.on("GET", LIST, () => offline());
    const u = setup(host);
    const again = u.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    await u.time.pass(100);
    expect(again()).toMatchObject({ status: "ready", workspaces: [{ id: "own" }] });
    expect(again().proactivityEnabled).toBeUndefined();
    expect(again().pointToAskEnabled).toBe(true);

    u.api.on("GET", LIST, { data: [ws("own")] });
    await u.client.call("workspace.refresh", {});
    await u.time.pass(100);
    expect(again().proactivityEnabled).toBeUndefined();
    expect(again().pointToAskEnabled).toBe(true);
  });

  it("falls back to no other workspace when the selected team workspace is revoked, until one is selected", async () => {
    const t = setup();
    const team = { ...ws("team"), kind: "team", org_id: "org", org_name: "Acme" };
    t.api.on("GET", LIST, { data: [ws("own"), team] });
    const active = t.watch({ topic: "workspace" });
    const list = t.watch({ topic: "workspaces" }) as unknown as () => WorkspacesValue;
    await t.time.pass(100);
    await t.client.call("workspace.select", { workspace: "team" });
    await t.time.pass(100);
    expect(active().workspace?.id).toBe("team");

    // The person left the organization: the next read no longer has it.
    t.api.on("GET", LIST, { data: [ws("own")] });
    await t.client.call("workspace.refresh", {});
    await t.time.pass(100);
    const lost = {
      id: "team",
      groupId: "grp_team",
      name: "team",
      kind: "team",
      orgId: "org",
      orgName: "Acme",
    };
    expect(active()).toEqual({
      status: "ready",
      workspace: null,
      selected: true,
      lost,
    });
    expect(list()).toMatchObject({ activeWorkspaceId: null, lost });
    // A surface that prefers a workspace the account has still works in it.
    const own = t.watch({ topic: "workspace", prefer: "own" });
    await t.time.pass(100);
    expect(own().workspace?.id).toBe("own");
    const message = await t.client
      .call("quickChat.sendMessage", {
        client_request_id: "0b8f2c4e-4f1a-4c6d-9b7e-2a1d3c5e7f90",
        text: "the plan",
      })
      .catch((error: { code: string }) => error);
    expect(message).toMatchObject({ code: "workspace_lost" });
    expect(t.api.requests.filter((r) => r.method === "POST")).toEqual([]);

    // Kept with the account: a later read keeps saying so.
    await t.client.call("workspace.refresh", {});
    await t.time.pass(100);
    expect(active().lost?.id).toBe("team");

    await t.client.call("workspace.select", { workspace: "own" });
    await t.time.pass(100);
    expect(active()).toEqual({
      status: "ready",
      workspace: { id: "own", groupId: "grp_own", name: "own" },
      selected: true,
    });
    expect(list().lost).toBeUndefined();
  });

  it("switches every surface that follows it at once, after what they show of the new one is read", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("a"), ws("b")] });
    t.api.on("GET", "/v1/comma/billing/plans", { data: [] });
    t.api.on("GET", "/v1/comma/workspaces/a/billing/summary", balance("a"));
    t.api.on("GET", "/v1/comma/workspaces/b/billing/summary", balance("b"));
    const answerB = t.api.hold("GET", "/v1/comma/workspaces/b/billing/summary");
    const active = t.watch({ topic: "workspace" });
    const billing = t.watch({ topic: "billing" }) as unknown as () => {
      status: string;
      workspace?: { id: string };
    };
    // What a window shows between two emissions: the workspace, and the balance of the one it follows.
    const shown = () => {
      const b = billing();
      return `${active().workspace?.id}/${b.status === "ready" ? b.workspace!.id : b.status}`;
    };
    const watchFor = async (ms: number) => {
      const seen = new Set<string>();
      for (let at = 0; at < ms; at += 10) {
        await t.time.pass(10);
        seen.add(shown());
      }
      return [...seen];
    };
    await t.time.pass(100);
    expect(shown()).toBe("a/a");

    await t.client.call("workspace.select", { workspace: "b" });
    // While the new workspace's balance is read, the window stays on the one before, whole.
    expect(await watchFor(300)).toEqual(["a/a"]);

    answerB();
    // Then both at once: never the new workspace beside the old one's balance, or beside one loading.
    const after = await watchFor(300);
    expect(after.at(-1)).toBe("b/b");
    expect(after.filter((state) => state !== "a/a" && state !== "b/b")).toEqual([]);
  });

  it("reads first what a surface shows of the active workspace by naming it", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("a"), ws("b")] });
    t.api.on("GET", "/v1/comma/billing/plans", { data: [] });
    t.api.on("GET", "/v1/comma/workspaces/a/billing/summary", balance("a"));
    t.api.on("GET", "/v1/comma/workspaces/b/billing/summary", balance("b"));
    const answerB = t.api.hold("GET", "/v1/comma/workspaces/b/billing/summary");
    const active = t.watch({ topic: "workspace" });
    // As Settings does: the balance of the workspace the app works in, by its id.
    t.watch({ topic: "billing", prefer: "a" });
    await t.time.pass(100);

    await t.client.call("workspace.select", { workspace: "b" });
    await t.time.pass(300);
    expect(active().workspace?.id).toBe("a");
    answerB();
    await t.time.pass(100);
    expect(active().workspace?.id).toBe("b");
  });

  it("does not wait on a surface whose answer is that there is nothing to show", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("a"), ws("b")] });
    t.api.on("GET", "/v1/comma/billing/plans", { data: [] });
    t.api.on("GET", "/v1/comma/workspaces/a/billing/summary", balance("a"));
    t.api.on("GET", "/v1/comma/workspaces/b/billing/summary", balance("b"));
    const active = t.watch({ topic: "workspace" });
    // The low-credit warning of the workspace the app works in: none (`null`).
    const warning = t.watch({ topic: "creditWarning", workspace: "a" });
    await t.time.pass(100);
    expect(warning()).toBeNull();

    await t.client.call("workspace.select", { workspace: "b" });
    await t.time.pass(200);
    expect(active().workspace?.id).toBe("b");
  });

  it("switches anyway when what a surface shows of the new workspace takes too long", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("a"), ws("b")] });
    t.api.on("GET", "/v1/comma/billing/plans", { data: [] });
    t.api.on("GET", "/v1/comma/workspaces/a/billing/summary", {
      billing_account_id: "billing-a",
      current_credits: 1,
      active_grants: [],
    });
    t.api.hold("GET", "/v1/comma/workspaces/b/billing/summary");
    const active = t.watch({ topic: "workspace" });
    t.watch({ topic: "billing" });
    await t.time.pass(100);

    await t.client.call("workspace.select", { workspace: "b" });
    await t.time.pass(SWITCH_PREPARE_MS - 100);
    expect(active().workspace?.id).toBe("a");
    await t.time.pass(200);
    expect(active().workspace?.id).toBe("b");
  });

  it("refuses selecting a workspace absent from the active list", async () => {
    const t = setup();
    t.api.on("GET", LIST, { data: [ws("a"), ws("b")] });
    t.watch({ topic: "workspace" });
    await t.time.pass(100);
    await expect(
      t.client.call("workspace.select", { workspace: "missing" })
    ).rejects.toMatchObject({
      code: "invalid_params",
    });
  });

  it("refuses a selection without a workspace", async () => {
    const t = setup();
    await expect(
      t.client.call("workspace.select", { workspace: "" })
    ).rejects.toMatchObject({
      code: "invalid_params",
    });
  });
});
