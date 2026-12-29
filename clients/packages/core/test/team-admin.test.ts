import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { TeamAdminMembersValue, TeamAdminValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  offline,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const ADMIN = "/v1/comma/workspaces/ws_team/team-admin";

function overview(
  role: "owner" | "admin" | "member" = "owner",
  patch: { name?: string; slug?: string; soleOwner?: boolean } = {}
) {
  const admin = role !== "member";
  return {
    workspace_id: "ws_team",
    general: {
      org_id: "org_1",
      name: patch.name ?? "Acme",
      slug: patch.slug ?? "acme",
      status: "active",
      default_locale: "en",
      has_icon: false,
      icon_hash: null,
      icon_etag: null,
      my_role: role,
      member_count: 3,
      owner_count: 1,
      admin_count: 1,
      billing_tier: "managed",
      billing_available: true,
      subscription_active: true,
      seat_limit: 10,
      cft_dashboard_url: "https://teams.example.com/login?o=acme",
    },
    seats: {
      seat_consumption_rule: "org_membership",
      purchased_seats: 10,
      directory_member_count: 3,
      occupied_seats: 3,
      remaining_seats: 7,
      over_purchased_seats: false,
      active_bindings_count: 2,
      pending_bindings_count: 1,
    },
    permissions: {
      my_role: role,
      capabilities: {
        can_update_org: admin,
        can_manage_members: admin,
        can_manage_models: admin,
        can_leave_org: !(patch.soleOwner ?? false),
        is_sole_owner: patch.soleOwner ?? false,
      },
      model_policy: admin
        ? { allowed_models: [], default_router_model: null, default_task_model: null }
        : null,
      department_count: admin ? 0 : null,
      search_grant_count: admin ? 0 : null,
    },
    security: admin
      ? {
          sso_enabled: false,
          provider: null,
          allowed_domains: [],
          default_role: null,
          client_secret_configured: false,
          last_verified_at: null,
          cft_security_url: "https://teams.example.com/login?o=acme&sso",
        }
      : { sso_enabled: false },
    usage: {
      billing_tier: "managed",
      upgrade_placeholder: false,
      payer_label_kind: "company_pool",
      available: true,
      pool: {
        status: "active",
        period_start: "2026-12-01T00:00:00Z",
        period_end: "2027-01-01T00:00:00Z",
      },
      me: {
        status: "active",
        cap_credits: 20_000_000,
        cap_is_custom: false,
        monthly_used_credits: 5_000_000,
        remaining_credits: 15_000_000,
        effective_remaining_credits: 15_000_000,
      },
      exhaustion_state: "none",
    },
    plugins: { available: true, catalog_count: 4, installed_count: 1, installed: [] },
    skills: { available: true, count: 2 },
    mcp: {
      available: true,
      count: 0,
      by_status: { connected: 0, needs_authorization: 0, failed: 0 },
      servers: [],
    },
  };
}

function setup() {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [
      { id: "ws_personal", group_id: "g_p", name: "Personal", kind: "standard" },
      { id: "ws_team", group_id: "g_t", name: "Acme", kind: "team", org_name: "Acme" },
    ],
  });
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
    return () => values.get(k) as T;
  };
  core.observeSession(signedIn());
  return { host, client, time: host.time!, api: host.api, watch };
}

/** A member row as the server sends it, with the avatar it names. */
const memberRow = (id: string, isSelf: boolean, avatar: unknown) => ({
  bft_user_id: id,
  name: id,
  email: null,
  role: "member",
  joined_at: null,
  is_self: isSelf,
  avatar,
});

describe("team workspace admin", () => {
  it("shows the overview as the server shaped it, and keeps it with the code of a failed read", async () => {
    const t = setup();
    let up = true;
    t.api.on("GET", `${ADMIN}/overview`, () =>
      up
        ? json(200, overview("member"))
        : json(503, { error: "bft_subsystem_unavailable" })
    );
    const shown = t.watch<TeamAdminValue>({ topic: "teamAdmin", workspace: "ws_team" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      status: "ready",
      error: null,
      overview: {
        general: { name: "Acme", my_role: "member" },
        permissions: { model_policy: null, capabilities: { can_update_org: false } },
      },
    });
    up = false;
    await t.client.call("teamAdmin.refresh", { workspace: "ws_team" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      status: "ready",
      error: "bft_subsystem_unavailable",
      overview: { general: { name: "Acme" } },
    });
  });

  it("says why it cannot show a workspace it was never allowed to read", async () => {
    const t = setup();
    t.api.on("GET", `${ADMIN}/overview`, () =>
      json(403, { error: "not_team_workspace" })
    );
    const shown = t.watch<TeamAdminValue>({ topic: "teamAdmin", workspace: "ws_team" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      status: "error",
      overview: null,
      error: "not_team_workspace",
    });
  });

  it("saves only the org fields given, in the server's names, then reads the overview again", async () => {
    const t = setup();
    let current = overview("owner");
    t.api.on("GET", `${ADMIN}/overview`, () => json(200, current));
    t.api.on("PATCH", `${ADMIN}/general`, (request) => {
      const body = request.body as { name: string; slug: string };
      current = overview("owner", { name: body.name, slug: body.slug });
      return json(200, {
        org_id: "org_1",
        name: body.name,
        slug: body.slug,
        default_locale: "zh_Hans",
        has_icon: false,
        icon_hash: null,
        team_projection_version: 4,
      });
    });
    const shown = t.watch<TeamAdminValue>({ topic: "teamAdmin", workspace: "ws_team" });
    await t.time.pass(100);
    const saved = t.client.call("teamAdmin.updateGeneral", {
      workspace: "ws_team",
      name: " Acme Labs ",
      slug: "Acme-Labs",
      defaultLocale: "zh_Hans",
    });
    await t.time.pass(100);
    expect(await saved).toMatchObject({ name: "Acme Labs", slug: "acme-labs" });
    expect(t.api.seen("PATCH", `${ADMIN}/general`)[0]!.body).toEqual({
      name: "Acme Labs",
      slug: "acme-labs",
      default_locale: "zh_Hans",
    });
    expect(shown().overview?.general).toMatchObject({
      name: "Acme Labs",
      slug: "acme-labs",
    });
  });

  it("answers a refused value with the server's code and reads what is true now", async () => {
    const t = setup();
    t.api.on("GET", `${ADMIN}/overview`, () => json(200, overview("owner")));
    t.api.on("PATCH", `${ADMIN}/general`, () =>
      json(409, { error: "slug_taken", fields: { slug: ["has already been taken"] } })
    );
    t.watch<TeamAdminValue>({ topic: "teamAdmin", workspace: "ws_team" });
    await t.time.pass(100);
    const reads = t.api.seen("GET", `${ADMIN}/overview`).length;
    const saved = t.client
      .call("teamAdmin.updateGeneral", { workspace: "ws_team", slug: "globex" })
      .then(
        () => undefined,
        (error: unknown) => error
      );
    await t.time.pass(100);
    expect(await saved).toMatchObject({ code: "slug_taken", status: 409 });
    expect(t.api.seen("GET", `${ADMIN}/overview`).length).toBe(reads + 1);
  });

  it("checks a slug through the account's availability route", async () => {
    const t = setup();
    t.api.on("GET", "/v1/comma/me/team-workspaces/slug-availability", (request) => {
      const slug = new URLSearchParams(request.path.split("?")[1]).get("slug");
      return json(200, { slug, available: false, reason: "reserved" });
    });
    const answer = t.client.call("teamAdmin.checkSlug", { slug: "admin" });
    await t.time.pass(100);
    expect(await answer).toEqual({
      slug: "admin",
      available: false,
      reason: "reserved",
    });
  });

  it("leaves the org, then reads the workspace list again; the only owner is told to hand over first", async () => {
    const t = setup();
    let sole = true;
    t.api.on("POST", "/v1/comma/workspaces/ws_team/leave", () =>
      sole
        ? json(409, { error: "sole_owner_must_transfer" })
        : json(200, {
            status: "left",
            org_id: "org_1",
            workspace_id: "ws_team",
            binding_version: 3,
            sync: "converged",
          })
    );
    t.watch({ topic: "workspaces" });
    await t.time.pass(100);
    const refused = t.client.call("teamAdmin.leave", { workspace: "ws_team" }).then(
      () => undefined,
      (error: unknown) => error
    );
    await t.time.pass(100);
    expect(await refused).toMatchObject({ code: "sole_owner_must_transfer" });
    sole = false;
    const lists = t.api.seen("GET", "/v1/comma/workspaces").length;
    const left = t.client.call("teamAdmin.leave", { workspace: "ws_team" });
    await t.time.pass(100);
    expect(await left).toMatchObject({ status: "left", workspace_id: "ws_team" });
    expect(t.api.seen("GET", "/v1/comma/workspaces").length).toBeGreaterThan(lists);
  });

  it("reads a member page and reads it again after a member write", async () => {
    const t = setup();
    let role = "member";
    t.api.on("GET", `${ADMIN}/members`, () =>
      json(200, {
        view: "admin",
        members: [
          {
            bft_user_id: "u_lin",
            name: "Lin",
            email: "lin@example.com",
            role: "owner",
            joined_at: "2026-11-01T00:00:00Z",
            is_self: true,
          },
          {
            bft_user_id: "u_ada",
            name: "Ada",
            email: "ada@example.com",
            role,
            joined_at: "2026-11-02T00:00:00Z",
            is_self: false,
          },
        ],
        total: 2,
        limit: 20,
        offset: 0,
        next_offset: null,
        query: null,
      })
    );
    t.api.on("PATCH", `${ADMIN}/members/u_ada/role`, (request) => {
      role = (request.body as { role: string }).role;
      return json(200, { member: { bft_user_id: "u_ada", role } });
    });
    const page = t.watch<TeamAdminMembersValue>({
      topic: "teamAdminMembers",
      workspace: "ws_team",
      limit: "20",
    });
    await t.time.pass(100);
    expect(t.api.seen("GET", `${ADMIN}/members`)[0]!.path).toContain("limit=20");
    expect(page().page?.members.map((m) => m.role)).toEqual(["owner", "member"]);
    const changed = t.client.call("teamAdmin.updateMemberRole", {
      workspace: "ws_team",
      bftUserId: "u_ada",
      role: "admin",
    });
    await t.time.pass(100);
    await changed;
    expect(page().page?.members.map((m) => m.role)).toEqual(["owner", "admin"]);
  });

  it("reads each member's avatar where the row names it: the viewer's own, a colleague's through their workspace", async () => {
    const t = setup();
    t.api.on("GET", `${ADMIN}/members`, () =>
      json(200, {
        view: "directory",
        members: [
          memberRow("u_lin", true, { workspace_id: "ws_team", avatar_id: "avt_lin" }),
          memberRow("u_ada", false, { workspace_id: "ws_ada", avatar_id: "avt_ada" }),
          memberRow("u_new", false, null),
        ],
        total: 3,
        limit: 20,
        offset: 0,
      })
    );
    const page = t.watch<TeamAdminMembersValue>({
      topic: "teamAdminMembers",
      workspace: "ws_team",
      limit: "20",
    });
    await t.time.pass(100);
    expect(page().page?.members.map((m) => m.avatar)).toEqual([
      { source: "avatar", revision: "avt_lin" },
      {
        source: "colleague-avatar",
        workspace: "ws_team",
        colleague: "ws_ada",
        revision: "avt_ada",
      },
      null,
    ]);
  });

  it("sends a seat change with its operation key, reads the org again, and keeps the key on an unknown outcome", async () => {
    const t = setup();
    t.api.on("GET", `${ADMIN}/overview`, () => json(200, overview("owner")));
    let answer = json(503, {
      error: "team_seat_change_unknown",
      operation_key: "seat_add_0001",
    });
    t.api.on("PATCH", `${ADMIN}/seats`, () => answer);
    t.watch<TeamAdminValue>({ topic: "teamAdmin", workspace: "ws_team" });
    await t.time.pass(100);
    const reads = t.api.seen("GET", `${ADMIN}/overview`).length;
    const unknown = t.client
      .call("teamAdmin.changeSeats", {
        workspace: "ws_team",
        quantity: 5,
        operationKey: "seat_add_0001",
      })
      .then(
        () => undefined,
        (error: unknown) => error
      );
    await t.time.pass(100);
    expect(await unknown).toMatchObject({
      code: "team_seat_change_unknown",
      status: 503,
      detail: { operation_key: "seat_add_0001" },
    });
    answer = json(200, { operation_key: "seat_add_0001", quantity: 3, pending: true });
    const retried = t.client.call("teamAdmin.changeSeats", {
      workspace: "ws_team",
      quantity: 5,
      operationKey: "seat_add_0001",
    });
    await t.time.pass(100);
    expect(await retried).toEqual({
      operation_key: "seat_add_0001",
      quantity: 3,
      pending: true,
    });
    expect(t.api.seen("PATCH", `${ADMIN}/seats`).map((r) => r.body)).toEqual([
      { quantity: 5, operation_key: "seat_add_0001" },
      { quantity: 5, operation_key: "seat_add_0001" },
    ]);
    expect(t.api.seen("GET", `${ADMIN}/overview`).length).toBe(reads + 2);
    // A key the server would refuse is refused before it is sent.
    const invalid = t.client
      .call("teamAdmin.changeSeats", {
        workspace: "ws_team",
        quantity: 5,
        operationKey: "short",
      })
      .then(
        () => undefined,
        (error: unknown) => error
      );
    await t.time.pass(100);
    expect(await invalid).toMatchObject({ code: "invalid_params" });
    expect(t.api.seen("PATCH", `${ADMIN}/seats`)).toHaveLength(2);
  });

  it("opens the first seats' checkout and answers a quantity under the members with the seat limit", async () => {
    const t = setup();
    t.api.on("GET", `${ADMIN}/overview`, () => json(200, overview("owner")));
    t.api.on("POST", `${ADMIN}/seats/checkout`, (request) =>
      (request.body as { quantity: number }).quantity < 3
        ? json(402, {
            error: "team_seat_limit_reached",
            seat_limit: 2,
            occupied_seats: 3,
          })
        : json(200, {
            id: "cs_1",
            url: "https://checkout.example.com/cs_1",
            status: "open",
          })
    );
    const refused = t.client
      .call("teamAdmin.seatCheckout", { workspace: "ws_team", quantity: 2 })
      .then(
        () => undefined,
        (error: unknown) => error
      );
    await t.time.pass(100);
    expect(await refused).toMatchObject({
      code: "team_seat_limit_reached",
      status: 402,
      detail: { seat_limit: 2, occupied_seats: 3 },
    });
    const opened = t.client.call("teamAdmin.seatCheckout", {
      workspace: "ws_team",
      quantity: 3,
    });
    await t.time.pass(100);
    expect(await opened).toEqual({ url: "https://checkout.example.com/cs_1" });
  });

  it("keeps the last overview while the server cannot be reached", async () => {
    const t = setup();
    let up = true;
    t.api.on("GET", `${ADMIN}/overview`, () =>
      up ? json(200, overview()) : offline()
    );
    const shown = t.watch<TeamAdminValue>({ topic: "teamAdmin", workspace: "ws_team" });
    await t.time.pass(100);
    up = false;
    await t.client.call("teamAdmin.refresh", { workspace: "ws_team" });
    await t.time.pass(100);
    expect(shown().overview?.general.name).toBe("Acme");
    expect(shown().error).not.toBeNull();
  });

  it("throttled overview-only refresh coalesces trailing visits, cancels on leave, deduplicates cold start, and never re-reads members", async () => {
    const t = setup();
    let capCredits = 5_000_000;
    t.api.on("GET", `${ADMIN}/overview`, () => {
      const base = overview("member");
      return json(200, {
        ...base,
        usage: {
          ...base.usage,
          me: {
            ...base.usage.me!,
            cap_credits: capCredits,
            monthly_used_credits: 32_900_000,
            remaining_credits: 0,
            effective_remaining_credits: 0,
          },
          exhaustion_state: capCredits <= 32_900_000 ? "member_cap_exhausted" : "none",
        },
      });
    });
    t.api.on("GET", `${ADMIN}/members`, () =>
      json(200, {
        view: "directory",
        members: [],
        total: 0,
        limit: 20,
        offset: 0,
        next_offset: null,
        query: null,
      })
    );

    // 1. Cold subscription started elsewhere (e.g. General tab or sidebar hover) already generated $5 on the server;
    // backend raises cap to $80 and user enters Usage 10 ms later while $5 is still in flight ->
    // releasing $5 shows $5 first, then ONE coalesced trailing GET fires at 5 s and updates to $80.
    const releaseCold = t.api.holdBody("GET", `${ADMIN}/overview`);
    const shown = t.watch<TeamAdminValue>({
      topic: "teamAdmin",
      workspace: "ws_team",
    });
    t.watch<TeamAdminMembersValue>({
      topic: "teamAdminMembers",
      workspace: "ws_team",
      limit: "20",
    });
    await t.time.pass(10);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(1);
    capCredits = 80_000_000;
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
    });
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(1);
    releaseCold();
    await t.time.pass(100);
    expect(shown().overview?.usage.me?.cap_credits).toBe(5_000_000);
    await t.time.pass(4_800);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(1);
    await t.time.pass(200);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(2);
    expect(t.api.seen("GET", `${ADMIN}/members`)).toHaveLength(1);
    expect(shown().overview?.usage.me?.cap_credits).toBe(80_000_000);

    // 2. Past cooldown: entering Usage refreshes immediately (overview only).
    capCredits = 5_000_000;
    await t.time.pass(5_100);
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
    });
    await t.time.pass(100);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(3);
    expect(t.api.seen("GET", `${ADMIN}/members`)).toHaveLength(1);

    // 3. Backend raises cap to $80 and user visits Usage at +2 s (inside 5 s cooldown) and stays:
    // no immediate GET before 5 s, then one coalesced trailing GET fires at 5 s and shows $80 without re-clicking.
    capCredits = 80_000_000;
    await t.time.pass(1_900);
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
    });
    await t.time.pass(2_999);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(3);
    await t.time.pass(101);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(4);
    expect(t.api.seen("GET", `${ADMIN}/members`)).toHaveLength(1);
    expect(shown().overview?.usage.me?.cap_credits).toBe(80_000_000);
    expect(shown().overview?.usage.exhaustion_state).toBe("none");

    // 4. Leaving Usage (`cancel: true`) before the cooldown expires cancels the trailing GET completely.
    capCredits = 120_000_000;
    await t.time.pass(1_000);
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
    });
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      cancel: true,
    });
    await t.time.pass(6_000);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(4);

    // 5. While an older overview read is in flight, a throttled refresh coalesces into
    // one trailing GET after settle + cooldown rather than dropping the revisit; leaving cancels it.
    capCredits = 90_000_000;
    const releaseInFlight = t.api.holdBody("GET", `${ADMIN}/overview`);
    const first = t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
    });
    await t.time.pass(100);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(5);
    capCredits = 150_000_000;
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
    });
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(5);
    releaseInFlight();
    await t.time.pass(100);
    await first;
    expect(shown().overview?.usage.me?.cap_credits).toBe(90_000_000);
    await t.time.pass(5_100);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(6);
    expect(shown().overview?.usage.me?.cap_credits).toBe(150_000_000);
    expect(t.api.seen("GET", `${ADMIN}/members`)).toHaveLength(1);

    // Leaving Usage while an in-flight read is still running cancels the pending trailing read completely.
    await t.time.pass(5_100);
    const releaseCancel = t.api.holdBody("GET", `${ADMIN}/overview`);
    const inFlight2 = t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
    });
    await t.time.pass(10);
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
    });
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      cancel: true,
    });
    releaseCancel();
    await t.time.pass(6_000);
    await inFlight2;
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(7);
  });

  it("force refresh bypasses cooldown and ignores an older out-of-order overview response", async () => {
    const t = setup();
    let capCredits = 5_000_000;
    t.api.on("GET", `${ADMIN}/overview`, () => {
      const base = overview("member");
      return json(200, {
        ...base,
        usage: {
          ...base.usage,
          me: { ...base.usage.me!, cap_credits: capCredits },
        },
      });
    });
    const shown = t.watch<TeamAdminValue>({
      topic: "teamAdmin",
      workspace: "ws_team",
    });
    await t.time.pass(100);
    expect(shown().overview?.usage.me?.cap_credits).toBe(5_000_000);

    // Force refresh (no minIntervalMs) runs inside the 5 s cooldown window.
    capCredits = 40_000_000;
    const releaseStale = t.api.holdBody("GET", `${ADMIN}/overview`);
    const staleRefresh = t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
    });
    await t.time.pass(10);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(2);

    // A newer force refresh settles first with $80; while the stale $40 request is still in flight,
    // backend updates the cap to $140 and user enters Usage -> releasing stale $40 must neither overwrite $80
    // nor drop the queued trailing refresh (fires once after 5 s from $80 settle).
    capCredits = 80_000_000;
    const freshRefresh = t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
    });
    await t.time.pass(100);
    await freshRefresh;
    expect(shown().overview?.usage.me?.cap_credits).toBe(80_000_000);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(3);

    capCredits = 140_000_000;
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
    });
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(3);

    releaseStale();
    await t.time.pass(100);
    await staleRefresh;
    expect(shown().overview?.usage.me?.cap_credits).toBe(80_000_000);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(3);

    await t.time.pass(5_000);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(4);
    expect(shown().overview?.usage.me?.cap_credits).toBe(140_000_000);

    // Same out-of-order race, but user leaves Usage (`cancel: true`) before stale finishes -> 0 extra GETs.
    capCredits = 160_000_000;
    const releaseStale2 = t.api.holdBody("GET", `${ADMIN}/overview`);
    const staleRefresh2 = t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
    });
    await t.time.pass(10);
    capCredits = 180_000_000;
    const freshRefresh2 = t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
    });
    await t.time.pass(100);
    await freshRefresh2;
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(6);
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
    });
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      cancel: true,
    });
    releaseStale2();
    await t.time.pass(6_000);
    await staleRefresh2;
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(6);
    expect(shown().overview?.usage.me?.cap_credits).toBe(180_000_000);
  });

  it("reuseColdStart joins a fresh cold start (in-flight or just settled) but refreshes immediately on a warm Store cache replay", async () => {
    const t = setup();
    let capCredits = 5_000_000;
    t.api.on("GET", `${ADMIN}/overview`, () => {
      const base = overview("member");
      return json(200, {
        ...base,
        usage: {
          ...base.usage,
          me: { ...base.usage.me!, cap_credits: capCredits },
        },
      });
    });

    // 1. Cold direct entry onto Usage while cold start() GET is still in flight -> joins it (1 GET, 0 trailing).
    const releaseCold = t.api.holdBody("GET", `${ADMIN}/overview`);
    let latest: TeamAdminValue | undefined;
    const unsub1 = t.client.subscribe(
      { topic: "teamAdmin", workspace: "ws_team" },
      (v) => {
        latest = v as TeamAdminValue;
      },
      () => undefined
    );
    await t.time.pass(10);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(1);
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
      reuseColdStart: true,
    });
    releaseCold();
    await t.time.pass(6_000);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(1);
    expect(latest?.overview?.usage.me?.cap_credits).toBe(5_000_000);

    // 2. Unsubscribe and return after 40 s (within Store's 60 s eviction grace): Store replays $5 without calling
    // start(), so reuseColdStart: true must still fire an immediate GET and update to $80.
    unsub1();
    capCredits = 80_000_000;
    await t.time.pass(40_000);
    const unsub2 = t.client.subscribe(
      { topic: "teamAdmin", workspace: "ws_team" },
      (v) => {
        latest = v as TeamAdminValue;
      },
      () => undefined
    );
    await t.time.pass(10);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(1);
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
      reuseColdStart: true,
    });
    await t.time.pass(100);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(2);
    expect(t.api.seen("GET", `${ADMIN}/members`)).toHaveLength(0);
    expect(latest?.overview?.usage.me?.cap_credits).toBe(80_000_000);

    // 3. Unsubscribe past Store's 60 s eviction grace so re-subscribing triggers a fresh cold start() that settles
    // in 5 ms before reuseColdStart: true arrives -> joins the just-completed cold read (1 GET, 0 trailing).
    unsub2();
    capCredits = 120_000_000;
    await t.time.pass(65_000);
    const unsub3 = t.client.subscribe(
      { topic: "teamAdmin", workspace: "ws_team" },
      (v) => {
        latest = v as TeamAdminValue;
      },
      () => undefined
    );
    await t.time.pass(5);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(3);
    await t.client.call("teamAdmin.refresh", {
      workspace: "ws_team",
      overviewOnly: true,
      minIntervalMs: 5_000,
      reuseColdStart: true,
    });
    await t.time.pass(6_000);
    expect(t.api.seen("GET", `${ADMIN}/overview`)).toHaveLength(3);
    expect(latest?.overview?.usage.me?.cap_credits).toBe(120_000_000);
    unsub3();
  });
});
