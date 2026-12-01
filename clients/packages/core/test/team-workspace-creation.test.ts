import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { ResolvedWorkspace, WorkspacesValue } from "../src/contract.ts";
import {
  teamSlugFormatValid,
  teamSlugFromName,
  teamSlugInput,
} from "../src/team-workspace-slug.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const WORKSPACES_URL = "/v1/comma/workspaces";
const CREATE_URL = "/v1/comma/me/team-workspaces";
const SLUG_URL = "/v1/comma/me/team-workspaces/slug-availability";

const personal = {
  id: "ws_personal",
  group_id: "grp_p",
  name: "Personal",
  kind: "standard",
};
const acme = {
  id: "ws_acme",
  group_id: "grp_acme",
  name: "Acme",
  kind: "team",
  org_id: "org_acme",
  org_name: "Acme",
  status: "ready",
};
const created = {
  workspace: acme,
  organization: {
    id: "org_acme",
    name: "Acme",
    slug: "acme",
    billing_tier: "self_serve",
    role: "owner",
  },
};

function setup() {
  const host = new FakeHost();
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
  const api = host.api;
  api.on("GET", WORKSPACES_URL, { data: [personal] });
  /** Runs a call to its answer: the fake server answers as time passes. */
  const settle = async <T>(pending: Promise<T>) => {
    const outcome = pending.then(
      (ok) => ({ ok }),
      (error: unknown) => ({ error })
    );
    await host.time!.pass(200);
    return outcome;
  };
  return { client, api, time: host.time!, watch, settle };
}

const keyOf = (body: unknown) => (body as { idempotency_key: string }).idempotency_key;

describe("team workspace slug policy", () => {
  it("suggests the server's slug for a name and keeps typing usable", () => {
    expect(teamSlugFromName("  Acme Robotics, Inc. ")).toBe("acme-robotics-inc");
    // A name in another script suggests nothing: the server picks a slug.
    expect(teamSlugFromName("研发部")).toBe("");
    expect(teamSlugFromName("AB")).toBe("");
    expect(teamSlugFromName("x".repeat(60))).toHaveLength(40);
    expect(teamSlugInput("Acme Labs_")).toBe("acme-labs-");
    expect(teamSlugInput("--acme")).toBe("acme");
    expect(teamSlugFormatValid("acme-")).toBe(false);
    expect(teamSlugFormatValid("ac--me")).toBe(false);
    expect(teamSlugFormatValid("acme-labs")).toBe(true);
  });
});

describe("teamWorkspaces.checkSlug", () => {
  it("asks the server for a slug in format and answers why one is not free", async () => {
    const t = setup();
    t.api.on("GET", SLUG_URL, (request) => {
      const slug = new URL(`https://x${request.path}`).searchParams.get("slug");
      return json(200, {
        slug,
        available: slug === "acme",
        reason: slug === "acme" ? null : "taken",
      });
    });

    expect(
      await t.settle(t.client.call("teamWorkspaces.checkSlug", { slug: " Acme " }))
    ).toEqual({ ok: { available: true, normalizedSlug: "acme", reason: null } });
    expect(
      await t.settle(t.client.call("teamWorkspaces.checkSlug", { slug: "globex" }))
    ).toEqual({ ok: { available: false, normalizedSlug: "globex", reason: "taken" } });
    expect(t.api.seen("GET", SLUG_URL).map((r) => r.path)).toEqual([
      `${SLUG_URL}?slug=acme`,
      `${SLUG_URL}?slug=globex`,
    ]);
  });

  it("answers a slug out of format without a request", async () => {
    const t = setup();
    expect(
      await t.settle(t.client.call("teamWorkspaces.checkSlug", { slug: "a-" }))
    ).toEqual({
      ok: { available: false, normalizedSlug: "a-", reason: "invalid_format" },
    });
    expect(t.api.seen("GET", SLUG_URL)).toHaveLength(0);
  });

  it("fails with the server's code when it limits checks", async () => {
    const t = setup();
    t.api.on("GET", SLUG_URL, () => json(429, { error: "rate_limited" }));
    const outcome = await t.settle(
      t.client.call("teamWorkspaces.checkSlug", { slug: "acme" })
    );
    expect(outcome).toMatchObject({ error: { code: "rate_limited", status: 429 } });
  });
});

describe("teamWorkspaces.create", () => {
  it("creates the workspace, reads the list again and works in the new workspace", async () => {
    const t = setup();
    const list = t.watch<WorkspacesValue>({ topic: "workspaces" });
    const active = t.watch<ResolvedWorkspace>({ topic: "workspace" });
    await t.time.pass(100);
    expect(active()?.workspace?.id).toBe("ws_personal");

    t.api.on("POST", CREATE_URL, () => {
      t.api.on("GET", WORKSPACES_URL, { data: [personal, acme] });
      return json(201, created);
    });
    const outcome = await t.settle(
      t.client.call("teamWorkspaces.create", { name: " Acme ", slug: "Acme" })
    );

    expect(outcome).toEqual({
      ok: {
        workspace: {
          id: "ws_acme",
          groupId: "grp_acme",
          name: "Acme",
          kind: "team",
          orgId: "org_acme",
          orgName: "Acme",
        },
        organization: { id: "org_acme", name: "Acme", slug: "acme" },
      },
    });
    const [request] = t.api.seen("POST", CREATE_URL);
    expect(request?.body).toMatchObject({ name: "Acme", slug: "acme" });
    expect(keyOf(request?.body)).toMatch(/^[0-9a-f]{32}$/);
    expect(list()?.workspaces.map((w) => w.id)).toEqual(["ws_personal", "ws_acme"]);
    expect(list()?.activeWorkspaceId).toBe("ws_acme");
    expect(active()?.workspace?.id).toBe("ws_acme");
  });

  it("leaves the slug to the server when none is given", async () => {
    const t = setup();
    t.api.on("POST", CREATE_URL, () => json(201, created));
    await t.settle(
      t.client.call("teamWorkspaces.create", { name: "研发部", slug: "" })
    );
    const body = t.api.seen("POST", CREATE_URL)[0]?.body as Record<string, unknown>;
    expect(body.name).toBe("研发部");
    expect("slug" in body).toBe(false);
  });

  it("sends a failed create's key again for the same name and slug, and a new key otherwise", async () => {
    const t = setup();
    t.api.on("POST", CREATE_URL, () =>
      json(503, { error: "team_workspace_provisioning_failed" })
    );
    const first = await t.settle(
      t.client.call("teamWorkspaces.create", { name: "Acme", slug: "acme" })
    );
    expect(first).toMatchObject({
      error: { code: "team_workspace_provisioning_failed", status: 503 },
    });
    await t.settle(
      t.client.call("teamWorkspaces.create", { name: "Acme", slug: "acme" })
    );
    await t.settle(
      t.client.call("teamWorkspaces.create", { name: "Acme Labs", slug: "acme" })
    );

    t.api.on("POST", CREATE_URL, () => json(201, created));
    await t.settle(
      t.client.call("teamWorkspaces.create", { name: "Acme Labs", slug: "acme" })
    );
    // After a success the same form makes a new Organization, under a new key.
    await t.settle(
      t.client.call("teamWorkspaces.create", { name: "Acme Labs", slug: "acme" })
    );

    const keys = t.api.seen("POST", CREATE_URL).map((r) => keyOf(r.body));
    expect(keys[1]).toBe(keys[0]);
    expect(keys[2]).not.toBe(keys[1]);
    expect(keys[3]).toBe(keys[2]);
    expect(keys[4]).not.toBe(keys[3]);
  });

  it("fails with the server's code and keeps the workspace the app works in", async () => {
    const refusals: [number, string][] = [
      [409, "slug_taken"],
      [422, "reserved_slug"],
      [422, "invalid_slug"],
      [422, "invalid_name"],
      [429, "self_serve_org_limit_reached"],
      [429, "rate_limited"],
      [403, "forbidden"],
    ];
    const t = setup();
    const active = t.watch<ResolvedWorkspace>({ topic: "workspace" });
    await t.time.pass(100);
    for (const [status, code] of refusals) {
      t.api.on("POST", CREATE_URL, () => json(status, { error: code }));
      const outcome = await t.settle(
        t.client.call("teamWorkspaces.create", { name: "Acme", slug: "acme" })
      );
      expect(outcome).toMatchObject({ error: { code, status } });
    }
    expect(active()?.workspace?.id).toBe("ws_personal");
  });

  it("refuses a blank name before any request", async () => {
    const t = setup();
    const outcome = await t.settle(
      t.client.call("teamWorkspaces.create", { name: "  " })
    );
    expect(outcome).toMatchObject({ error: { code: "invalid_params" } });
    expect(t.api.seen("POST", CREATE_URL)).toHaveLength(0);
  });
});
