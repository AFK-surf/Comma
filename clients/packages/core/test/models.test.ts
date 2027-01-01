import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { ModelsValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  offline,
  signedIn,
  startTestCore,
  type SeenRequest,
} from "../src/testing/index.ts";

const WS = "wsp_models";
const base = `/v1/comma/workspaces/${WS}`;
const profilesPath = `${base}/subscription-accounts`;

const catalog = {
  sources: {
    openai: { name: "OpenAI", kind: "api_key" },
    codex: { name: "ChatGPT", kind: "subscription" },
    "github-copilot": { name: "GitHub Copilot", kind: "subscription" },
    custom: {
      name: "Custom",
      kind: "api_key",
      endpoint_required: true,
      protocols: ["chat_completions", "responses", "anthropic"],
    },
  },
  models: [
    {
      id: "gpt-5.4",
      name: "GPT-5.4",
      family: "GPT",
      vendor: "openai",
      efforts: ["low", "high"],
      routes: { codex: { model: "gpt-5.4", protocol: "responses" } },
    },
    {
      id: "gpt-5.5",
      name: "GPT-5.5",
      family: "GPT",
      vendor: "openai",
      efforts: ["low", "high"],
      routes: {
        openai: { model: "gpt-5.5", protocol: "responses" },
        codex: { model: "gpt-5.5", protocol: "responses" },
        // Copilot speaks Chat Completions, so it cannot run this one.
        "github-copilot": { model: "gpt-5.5", protocol: "responses" },
      },
    },
  ],
};

const codex = {
  id: "profile-codex",
  credential_kind: "subscription_oauth",
  source: "codex",
  name: "member@example.com",
  disabled: false,
  status: "active",
  version: "v1",
  quota: {
    plan_type: "pro",
    reset_credits: { available_count: 2 },
    windows: [
      { period: "weekly", remaining_percent: 8.4 },
      { period: "five_hour", remaining_percent: 62 },
      // A window for one model is not the account's.
      { period: "5h", remaining_percent: 1, model: "gpt-5.5" },
    ],
  },
};
const openaiKey = {
  id: "profile-key",
  credential_kind: "provider_api_key",
  source: "openai",
  name: "Team key",
  key_hint: "sk-…42",
  disabled: true,
  status: "active",
  version: "v1",
};
const tokenDance = {
  id: "profile-td",
  credential_kind: "provider_api_key",
  source: "custom",
  name: "TokenDance",
  models: ["gpt-5.5", "local-llm"],
  connection: {
    endpoint: "https://tokendance.space/gateway/v1/chat/completions",
    protocol: "openai_completions",
  },
  disabled: false,
  status: "active",
  version: "v1",
};
const router = {
  agent_id: "router",
  name: "Router",
  role: "router",
  selection: { kind: "builtin" },
};
const taskModel = {
  kind: "catalog",
  model: "gpt-5.5",
  reasoning_effort: "high",
  allow_paid: false,
  profile_id: null,
};

type Json = Record<string, unknown>;

/** What a workspace still being set up answers on its own routes. */
const provisioningAnswer = () =>
  json(202, { error: "workspace_provisioning", retry_after_seconds: 3 });

/**
 * The profile and Agent endpoints over `state`: writes change it, as the server would. Without `taskPlace` the Agents
 * read leaves the place out, as a server older than it does.
 */
function setup(
  state: {
    profiles: Json[];
    taskModel?: Json;
    taskPlace?: Json;
    sandboxes?: boolean;
    sandboxRuntimes?: string[];
    replyStyle?: string;
    routerName?: string;
    team?: boolean;
    /** The workspace is still being set up: its own routes answer 202 `workspace_provisioning`. */
    provisioning?: boolean;
  },
  host = new FakeHost()
) {
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [
      {
        id: WS,
        group_id: "grp",
        name: "Acme",
        ...(state.team ? { kind: "team" } : {}),
      },
    ],
  });
  host.api.on("GET", "/v1/comma/model-catalog", (request) =>
    state.team && request.path.endsWith(`?workspace_id=${WS}`)
      ? json(200, { ...catalog, models: [catalog.models[1]] })
      : json(200, catalog)
  );
  host.api.on("GET", profilesPath, () =>
    state.provisioning
      ? provisioningAnswer()
      : json(200, { accounts: state.profiles, next: "" })
  );
  host.api.on("GET", `${base}/agent-models`, () =>
    state.provisioning
      ? provisioningAnswer()
      : json(200, {
          workspace_id: WS,
          agents: {
            router: {
              ...router,
              ...(state.routerName ? { name: state.routerName } : {}),
              ...(state.replyStyle ? { reply_style: state.replyStyle } : {}),
            },
          },
          task_model: { selection: state.taskModel ?? taskModel },
          ...(state.team ? { cloud_task_model_ids: ["gpt-5.5"] } : {}),
          ...(state.taskPlace
            ? {
                task_place: {
                  place: state.taskPlace,
                  ...(state.sandboxes === undefined
                    ? {}
                    : { sandboxes: state.sandboxes }),
                  ...(state.sandboxRuntimes
                    ? { sandbox_runtimes: state.sandboxRuntimes }
                    : {}),
                },
              }
            : {}),
        })
  );
  host.api.on("PATCH", `${profilesPath}/*`, (request: SeenRequest) => {
    const id = request.path.split("/").at(-1)!;
    const at = state.profiles.findIndex((p) => p.id === id);
    const { version, ...patch } = request.body as Json;
    if (state.profiles[at]!.version !== version)
      return json(409, { error: "conflict" });
    state.profiles[at] = {
      ...state.profiles[at],
      ...patch,
      version: `${version as string}+`,
    };
    return json(200, state.profiles[at]);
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
  return { host, core, client, time: host.time!, api: host.api, watch, state };
}

const profileOf = (value: ModelsValue, id: string) =>
  value.profiles?.find((p) => p.id === id);

describe("Settings › Model & API", () => {
  it("keeps the full catalog for Team settings and offers only runnable cloud Task models", async () => {
    const t = setup({ team: true, profiles: [], taskModel: { kind: "builtin" } });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);

    expect(shown()).toMatchObject({
      profiles: [],
      catalog: { models: [{ id: "gpt-5.4" }, { id: "gpt-5.5" }] },
      models: [
        { id: "gpt-5.4", serving: [] },
        { id: "gpt-5.5", serving: [] },
      ],
      cloudTaskModels: [
        { id: null, explicit: true },
        { id: "gpt-5.5", name: "GPT-5.5", vendor: "openai", efforts: ["low", "high"] },
      ],
    });
    expect(t.api.seen("GET", "/v1/comma/model-catalog").map((r) => r.path)).toEqual([
      "/v1/comma/model-catalog",
    ]);

    t.api.on("POST", `${base}/tasks`, json(201, { task_id: "task", group_id: "grp" }));
    const created = t.client.call("chat.startTask", {
      workspaceId: WS,
      key: "team-task",
      text: "Plan the offsite",
      model: { id: "gpt-5.5", name: "GPT-5.5", effort: "high" },
    });
    await t.time.pass(100);
    await expect(created).resolves.toEqual({ conversationId: "task", groupId: "grp" });
    expect(t.api.seen("POST", `${base}/tasks`)[0]?.body).toEqual({
      client_request_id: "team-task",
      text: "Plan the offsite",
      model: { id: "gpt-5.5", effort: "high" },
    });

    const personal = setup({ profiles: [], taskModel: { kind: "builtin" } });
    const personalModels = personal.watch<ModelsValue>({ topic: "models", prefer: WS });
    await personal.time.pass(100);
    expect(personalModels()).toMatchObject({
      models: [{ id: "gpt-5.4" }, { id: "gpt-5.5" }],
      cloudTaskModels: [{ id: null }],
    });
  });

  it("reads the catalog, profiles and Agents, and works out what serves each model", async () => {
    const t = setup({ profiles: [codex, openaiKey, tokenDance] });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const value = shown();
    expect(value).toMatchObject({ workspace: WS, error: false, moreProfiles: false });
    // Tiles for the catalog's sources only: OpenAI with its plan (a device code), Copilot, Custom and Ollama.
    expect(value.presets.map((p) => p.id)).toEqual([
      "openai",
      "github-copilot",
      "ollama",
      "custom",
    ]);
    expect(value.presets[0]).toMatchObject({
      keySource: "openai",
      subscriptionSource: "codex",
      deviceSignIn: true,
    });
    expect(profileOf(value, "profile-codex")).toMatchObject({
      subscription: true,
      usable: true,
      preset: "openai",
      tokenDance: false,
      meters: [
        { window: "5h", percent: 62 },
        { window: "week", percent: 8 },
      ],
      servable: [
        { model: "gpt-5.4", request: "gpt-5.4" },
        { model: "gpt-5.5", request: "gpt-5.5" },
      ],
    });
    expect(profileOf(value, "profile-key")).toMatchObject({ usable: false });
    expect(profileOf(value, "profile-td")).toMatchObject({
      tokenDance: true,
      servable: [
        { model: "gpt-5.5", request: "gpt-5.5" },
        { model: "local-llm", request: "local-llm" },
      ],
    });
    // An off key serves nothing; an id only the Custom endpoint lists runs as listed.
    expect(value.models.map((m) => [m.id, m.serving, m.custom ?? false])).toEqual([
      ["gpt-5.4", ["profile-codex"], false],
      ["gpt-5.5", ["profile-codex", "profile-td"], false],
      ["local-llm", ["profile-td"], true],
    ]);
    // The server leaves out the default place: Tasks run inside Comma's cloud, and it has no sandboxes.
    expect(value.agents).toEqual({
      workspace_id: WS,
      agents: { router },
      task_model: { selection: taskModel },
      task_place: { place: { kind: "salix" }, sandboxes: false },
    });
  });

  it("says when a read fails, and keeps what was read", async () => {
    const t = setup({ profiles: [] });
    const page = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    expect(page()).toMatchObject({ error: false, agents: { workspace_id: WS } });

    t.api.on("GET", "/v1/comma/model-catalog", offline());
    const refreshed = t.client.call("models.refresh", {});
    await t.time.pass(100);
    await refreshed;
    // What was read stays on the page next to the failure.
    expect(page()).toMatchObject({ error: true, agents: { workspace_id: WS } });
  });

  it("keeps a new team workspace's page loading while it is set up, then shows its models", async () => {
    const t = setup({ profiles: [], team: true, provisioning: true });
    const page = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    expect(page()).toMatchObject({ error: false, agents: null });

    t.state.provisioning = false;
    await t.time.pass(3_000, 100);
    expect(page()).toMatchObject({ error: false, agents: { workspace_id: WS } });
  });

  it("reads once for a page refreshed as it opens, and again for a refresh after that read", async () => {
    const t = setup({ profiles: [codex] });
    const reads = () =>
      ["/v1/comma/model-catalog", profilesPath, `${base}/agent-models`].map(
        (path) => t.api.seen("GET", path).length
      );
    // The page starts the topic, and its entry asks again while that read runs.
    const release = t.api.hold("GET", "/v1/comma/model-catalog");
    const page = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const entered = t.client.call("models.refresh", {});
    await t.time.pass(100);
    release();
    await t.time.pass(100);
    await entered;
    expect(page()).toMatchObject({ workspace: WS, error: false });
    expect(reads()).toEqual([1, 1, 1]);

    const again = t.client.call("models.refresh", {});
    await t.time.pass(100);
    await again;
    expect(reads()).toEqual([2, 2, 2]);
  });

  /** `count` working plans and, last, one that was signed out, in the server's pages of 25. */
  function paged(count: number) {
    const t = setup({ profiles: [] });
    const all = [
      ...Array.from({ length: count }, (_, i) => ({ ...codex, id: `profile-${i}` })),
      { ...codex, id: "profile-lapsed", status: "expired" },
    ];
    t.api.on("GET", profilesPath, (request) => {
      const from = Number(new URLSearchParams(request.path.split("?")[1]).get("after"));
      const next = from + 25;
      return json(200, {
        accounts: all.slice(from, next),
        next: next < all.length ? `${next}` : "",
      });
    });
    return { ...t, all, shown: t.watch<ModelsValue>({ topic: "models", prefer: WS }) };
  }

  it.each([{ profile: "profile-lapsed", source: "codex" }, { source: "codex" }])(
    "finds a profile past the first page, as read now: %j",
    async (wanted) => {
      const t = paged(25);
      await t.time.pass(100);
      expect(t.shown().profiles).toHaveLength(25);
      const found = await t.client.call("models.findProfile", {
        workspace: WS,
        ...wanted,
      });
      await t.time.pass(100);
      expect(found).toMatchObject({
        id: "profile-lapsed",
        status: "expired",
        subscription: true,
      });
      // Its page can open: it shows among the others.
      expect(profileOf(t.shown(), "profile-lapsed")).toBeDefined();

      t.all.at(-1)!.status = "active";
      const again = await t.client.call("models.findProfile", {
        workspace: WS,
        ...wanted,
      });
      if (wanted.profile) expect(again).toMatchObject({ status: "active" });
      else expect(again).toBeNull();
    }
  );

  it("stops looking for a profile after a bounded number of pages, and says when one cannot be read", async () => {
    const t = paged(25 * 30);
    await t.time.pass(100);
    const find = () =>
      t.client.call("models.findProfile", {
        workspace: WS,
        profile: "profile-lapsed",
      });
    const before = t.api.seen("GET", profilesPath).length;
    expect(await find()).toBeNull();
    expect(t.api.seen("GET", profilesPath)).toHaveLength(before + 20);
    t.api.on("GET", profilesPath, () => offline());
    await expect(find()).rejects.toBeDefined();
  });

  it.each(
    [
      { was: "active", now: "expired" },
      { was: "expired", now: "active" },
    ].flatMap((plan) => [
      { ...plan, late: "first" },
      { ...plan, late: "last" },
    ])
  )(
    "a next page asked for before the profiles were read again is not taken: $was, now $now, it came $late",
    async ({ was, now, late }) => {
      const t = setup({ profiles: [] });
      let second = { ...codex, id: "profile-second", status: was, version: "v1" };
      t.api.on("GET", profilesPath, (request) =>
        json(
          200,
          request.path.endsWith("after=25")
            ? { accounts: [second], next: "" }
            : {
                accounts: Array.from({ length: 25 }, (_, i) => ({
                  ...codex,
                  id: `profile-${i}`,
                })),
                next: "25",
              }
        )
      );
      const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
      await t.time.pass(100);
      const oldPage = t.api.holdBody("GET", profilesPath);
      const more = t.client.call("models.moreProfiles", { workspace: WS });
      await t.time.pass(100);
      second = { ...second, status: now, version: "v2" };

      const firstPage = t.api.holdBody("GET", profilesPath);
      const finding = t.client.call("models.findProfile", {
        workspace: WS,
        source: "codex",
      });
      await t.time.pass(100);
      const newPage = t.api.holdBody("GET", profilesPath);
      firstPage();
      await t.time.pass(100);
      for (const answer of late === "first" ? [oldPage, newPage] : [newPage, oldPage]) {
        answer();
        await t.time.pass(100);
      }
      await more;
      const found = await finding;
      if (now === "expired")
        expect(found).toMatchObject({
          id: "profile-second",
          status: now,
          version: "v2",
        });
      else expect(found).toBeNull();
      expect(shown().profiles).toHaveLength(26);
      expect(profileOf(shown(), "profile-second")).toMatchObject({
        status: now,
        version: "v2",
      });
      expect(shown().moreProfiles).toBe(false);
    }
  );

  it("profiles read again twice show the later read's, whichever comes first", async () => {
    const t = setup({ profiles: [{ ...codex }] });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const again = () => t.client.call("models.refresh", { only: "profiles" });
    const earlier = t.api.holdBody("GET", profilesPath);
    const first = again();
    await t.time.pass(100);
    t.state.profiles = [{ ...codex, status: "expired", version: "v2" }];
    const second = again();
    await t.time.pass(100);
    earlier();
    await t.time.pass(100);
    await Promise.all([first, second]);
    expect(profileOf(shown(), "profile-codex")).toMatchObject({
      status: "expired",
      version: "v2",
    });
  });

  it("saves a profile's model choices in order, each with the version the last answered, showing the latest at once", async () => {
    const t = setup({ profiles: [structuredClone(codex)] });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const release = t.api.hold("PATCH", `${profilesPath}/profile-codex`);
    const offer = (models: string[], on: boolean) =>
      t.client.call("models.offer", {
        workspace: WS,
        profile: "profile-codex",
        models,
        on,
      });
    const first = offer(["gpt-5.5"], false);
    const second = offer(["gpt-5.4"], false);
    await t.time.pass(100);
    expect(profileOf(shown(), "profile-codex")?.disabled_models).toEqual([
      "gpt-5.5",
      "gpt-5.4",
    ]);
    // Neither model serves through the profile while they are off.
    expect(shown().models.every((m) => m.serving.length === 0)).toBe(true);
    release();
    await first;
    await second;
    await t.time.pass(100);
    const bodies = t.api
      .seen("PATCH", `${profilesPath}/profile-codex`)
      .map((r) => r.body);
    expect(bodies).toEqual([
      { version: "v1", disabled_models: ["gpt-5.5"] },
      { version: "v1+", disabled_models: ["gpt-5.5", "gpt-5.4"] },
    ]);
    expect(profileOf(shown(), "profile-codex")).toMatchObject({
      version: "v1++",
      disabled_models: ["gpt-5.5", "gpt-5.4"],
    });

    // Changed elsewhere: the save is refused, and the profiles are read again.
    t.state.profiles[0]!.version = "v9";
    const reads = t.api.seen("GET", profilesPath).length;
    const refused = expect(offer(["gpt-5.5"], true)).rejects.toMatchObject({
      code: "conflict",
      status: 409,
    });
    await t.time.pass(100);
    await refused;
    expect(t.api.seen("GET", profilesPath)).toHaveLength(reads + 1);
    expect(profileOf(shown(), "profile-codex")?.version).toBe("v9");
  });

  it("keeps a quota reset's request id on the device until the provider's outcome is known", async () => {
    const host = new FakeHost();
    const first = setup({ profiles: [structuredClone(codex)] }, host);
    first.api.on("POST", `${profilesPath}/profile-codex/quota/reset`, json(503, {}));
    first.watch({ topic: "models", prefer: WS });
    await first.time.pass(100);
    const reset = () =>
      first.client.call("models.resetQuota", {
        workspace: WS,
        profile: "profile-codex",
      });
    const lost = expect(reset()).rejects.toMatchObject({ status: 503 });
    await first.time.pass(100);
    await lost;
    first.core.close();

    // The next run asks with the same id; the provider answers.
    const again = setup({ profiles: [structuredClone(codex)] }, host);
    again.api.on("POST", `${profilesPath}/profile-codex/quota/reset`, {
      outcome: "reset",
      account: { ...codex, version: "v2" },
      quota_refreshed: false,
    });
    const shown = again.watch<ModelsValue>({ topic: "models", prefer: WS });
    await again.time.pass(100);
    const done = again.client.call("models.resetQuota", {
      workspace: WS,
      profile: "profile-codex",
    });
    await again.time.pass(100);
    await expect(done).resolves.toEqual({ outcome: "reset", quota_refreshed: false });
    const ids = host.api
      .seen("POST", `${profilesPath}/profile-codex/quota/reset`)
      .map((r) => (r.body as { request_id: string }).request_id);
    expect(ids).toHaveLength(2);
    expect(ids[0]).toBe(ids[1]);
    expect(profileOf(shown(), "profile-codex")?.version).toBe("v2");
  });

  it("meters a Claude plan's Fable week and uses the reset kind a person picks", async () => {
    const claude = {
      ...codex,
      id: "profile-claude",
      source: "claude",
      quota: {
        plan_type: "ultra",
        windows: [
          { period: "week", remaining_percent: 61 },
          { period: "week", remaining_percent: 46, model: "fable" },
          { period: "short", remaining_percent: 8 },
        ],
        resets: [
          { kind: "session", left: 1, usable: true },
          {
            kind: "model",
            model: "Fable",
            left: 2,
            expiries: ["2026-12-01T00:00:00Z"],
            usable: true,
          },
        ],
      },
    };
    const t = setup({ profiles: [claude] });
    t.api.on("POST", `${profilesPath}/profile-claude/quota/reset`, {
      outcome: "unavailable",
      account: claude,
      quota_refreshed: true,
    });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    expect(profileOf(shown(), "profile-claude")?.meters).toEqual([
      { window: "5h", percent: 8 },
      { window: "week", percent: 61 },
      { window: "model", percent: 46, model: "Fable" },
    ]);
    const done = t.client.call("models.resetQuota", {
      workspace: WS,
      profile: "profile-claude",
      kind: "model",
    });
    await t.time.pass(100);
    await expect(done).resolves.toEqual({
      outcome: "unavailable",
      quota_refreshed: true,
    });
    expect(
      t.api.seen("POST", `${profilesPath}/profile-claude/quota/reset`)[0]!.body
    ).toMatchObject({ version: "v1", kind: "model" });
    await expect(
      t.client.call("models.resetQuota", {
        workspace: WS,
        profile: "profile-claude",
        kind: "all",
      })
    ).rejects.toMatchObject({ code: "invalid_params" });
  });

  it("asks again with the server's pending reset, and reads the profiles again on a 409", async () => {
    const t = setup({
      profiles: [
        { ...codex, reset_attempt: { request_id: "req-pending", outcome: "pending" } },
      ],
    });
    t.api.on(
      "POST",
      `${profilesPath}/profile-codex/quota/reset`,
      json(409, {
        error: "reset_in_progress",
      })
    );
    t.watch({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const reads = t.api.seen("GET", profilesPath).length;
    const refused = expect(
      t.client.call("models.resetQuota", { workspace: WS, profile: "profile-codex" })
    ).rejects.toMatchObject({ code: "reset_in_progress", status: 409 });
    await t.time.pass(100);
    await refused;
    expect(
      t.api.seen("POST", `${profilesPath}/profile-codex/quota/reset`)[0]!.body
    ).toEqual({ version: "v1", request_id: "req-pending" });
    expect(t.api.seen("GET", profilesPath)).toHaveLength(reads + 1);
  });

  it("adds an endpoint's profile with the models it lists, named for its host", async () => {
    const t = setup({ profiles: [] });
    const listed = [
      { id: "llama3.2:3b" },
      { id: "llama3.2:3b" },
      { id: "x".repeat(201) },
    ];
    t.api.on("POST", `${base}/model-discovery`, () => json(200, { data: listed }));
    t.api.on("POST", profilesPath, (request: SeenRequest) =>
      json(201, {
        ...(request.body as Json),
        id: "profile-new",
        disabled: false,
        status: "active",
        version: "v1",
      })
    );
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const create = () =>
      t.client.call("models.createProfile", {
        workspace: WS,
        source: "custom",
        base_url: "https://llm.example.com/v1",
        protocol: "chat_completions",
        discover: true,
      });
    const created = create();
    await t.time.pass(100);
    await created;
    expect(t.api.seen("POST", `${base}/model-discovery`)[0]!.body).toEqual({
      base_url: "https://llm.example.com/v1",
      protocol: "chat_completions",
    });
    expect(t.api.seen("POST", profilesPath)[0]!.body).toEqual({
      credential_kind: "provider_api_key",
      source: "custom",
      name: "llm.example.com",
      base_url: "https://llm.example.com/v1",
      protocol: "chat_completions",
      models: ["llama3.2:3b"],
    });
    expect(shown().profiles?.map((p) => p.id)).toEqual(["profile-new"]);

    // An endpoint that lists nothing usable adds nothing.
    listed.splice(0, 2);
    const none = expect(create()).rejects.toMatchObject({ code: "no_models" });
    await t.time.pass(100);
    await none;
    expect(t.api.seen("POST", profilesPath)).toHaveLength(1);
  });

  it("reads again which runtimes a sandbox can run after an API key is added, turned off or removed", async () => {
    const t = setup({
      profiles: [],
      taskPlace: { kind: "salix" },
      sandboxes: true,
      sandboxRuntimes: ["codex"],
    });
    t.api.on("POST", profilesPath, (request: SeenRequest) => {
      const created = {
        ...(request.body as Json),
        id: "profile-anthropic",
        disabled: false,
        status: "active",
        version: "v1",
      };
      t.state.profiles.push(created);
      return json(201, created);
    });
    t.api.on("DELETE", `${profilesPath}/*`, () => {
      t.state.profiles.length = 0;
      return json(200, { deleted: true });
    });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const lent = () => shown().agents?.task_place.sandbox_runtimes;
    const runs = () => shown().sandboxTaskRuns;
    expect(lent()).toEqual(["codex"]);
    expect(runs()).toEqual([{ runtime: "codex" }]);

    // The server lends sandboxes the new Anthropic key: Claude runs there now.
    t.state.sandboxRuntimes = ["claude", "codex"];
    const created = t.client.call("models.createProfile", {
      workspace: WS,
      source: "anthropic",
      api_key: "sk-ant-1",
    });
    await t.time.pass(100);
    await created;
    expect(lent()).toEqual(["claude", "codex"]);
    expect(runs()).toEqual([{ runtime: "codex" }, { runtime: "claude" }]);

    t.state.sandboxRuntimes = ["codex"];
    const off = t.client.call("models.updateProfile", {
      workspace: WS,
      profile: "profile-anthropic",
      disabled: true,
    });
    await t.time.pass(100);
    await off;
    expect(lent()).toEqual(["codex"]);
    expect(runs()).toEqual([{ runtime: "codex" }]);

    t.state.sandboxRuntimes = ["claude", "codex"];
    const on = t.client.call("models.updateProfile", {
      workspace: WS,
      profile: "profile-anthropic",
      disabled: false,
    });
    await t.time.pass(100);
    await on;
    t.state.sandboxRuntimes = ["codex"];
    const removed = t.client.call("models.deleteProfile", {
      workspace: WS,
      profile: "profile-anthropic",
    });
    await t.time.pass(100);
    await removed;
    expect(lent()).toEqual(["codex"]);
  });

  it("offers only served models on a sandbox subscription and keeps its default first", async () => {
    const t = setup({
      profiles: [
        { ...codex, disabled_models: ["gpt-5.4"] },
        { ...codex, id: "signed-out", status: "reauthorization_required" },
        { ...openaiKey, disabled: false },
      ],
      taskPlace: { kind: "salix" },
      sandboxRuntimes: ["claude", "codex"],
    });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const account = { runtime: "codex", accountId: codex.id, accountName: codex.name };
    expect(shown().sandboxTaskRuns).toEqual([
      account,
      {
        ...account,
        model: "gpt-5.5",
        modelName: "GPT-5.5",
        modelFamily: "GPT",
        efforts: ["low", "high"],
      },
      { runtime: "claude" },
    ]);
  });

  it("lets a ChatGPT plan spend its credits once its quota runs out", async () => {
    const plan = {
      ...structuredClone(codex),
      quota: {
        ...structuredClone(codex.quota),
        credits: { has_credits: true, unlimited: false, balance: "60470" },
      },
    };
    const t = setup({ profiles: [plan] });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    expect(shown().profiles?.[0]?.quota?.credits?.balance).toBe("60470");
    const saved = t.client.call("models.updateProfile", {
      workspace: WS,
      profile: "profile-codex",
      use_credits: true,
    });
    await t.time.pass(100);
    await saved;
    expect(t.api.seen("PATCH", `${profilesPath}/profile-codex`)[0]!.body).toEqual({
      version: "v1",
      use_credits: true,
    });
    expect(shown().profiles?.[0]?.use_credits).toBe(true);
  });

  it("keeps a new API key out of every topic while it is saved", async () => {
    const t = setup({ profiles: [structuredClone(openaiKey)] });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    const doing = t.watch<unknown>({ topic: "doing" });
    await t.time.pass(100);
    const release = t.api.hold("PATCH", `${profilesPath}/profile-key`);
    const saved = t.client.call("models.updateProfile", {
      workspace: WS,
      profile: "profile-key",
      api_key: "sk-secret-123",
    });
    await t.time.pass(100);
    expect(JSON.stringify([shown(), doing()])).not.toContain("sk-secret-123");
    release();
    await t.time.pass(100);
    await saved;
    expect(t.api.seen("PATCH", `${profilesPath}/profile-key`)[0]!.body).toEqual({
      version: "v1",
      api_key: "sk-secret-123",
    });
  });

  it("shows an Agent's choice at once, saves one Agent's choices in order, and reads the Agents again after a refusal", async () => {
    const t = setup({ profiles: [codex] });
    const selections: unknown[] = [];
    t.api.on("PUT", `${base}/agents/router/model`, (request: SeenRequest) => {
      const { selection } = request.body as { selection: { model?: string } };
      if (selection.model === "gpt-5.4")
        return json(400, { error: "invalid_model_configuration" });
      selections.push(selection);
      return json(200, {});
    });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const choose = (model: string) =>
      t.client.call("models.setAgentModel", {
        workspace: WS,
        agent: "router",
        selection: {
          kind: "catalog",
          model,
          reasoning_effort: "low",
          allow_paid: false,
          profile_id: null,
        },
      });
    const release = t.api.hold("PUT", `${base}/agents/router/model`);
    const refused = expect(choose("gpt-5.4")).rejects.toMatchObject({ status: 400 });
    const later = choose("gpt-5.5");
    await t.time.pass(100);
    expect(shown().agents?.agents.router.selection).toMatchObject({
      model: "gpt-5.5",
      reasoning_effort: "low",
    });
    const reads = t.api.seen("GET", `${base}/agent-models`).length;
    release();
    await refused;
    await later;
    await t.time.pass(100);
    // The refusal read the Agents again; the later choice, saved after it, is what shows.
    expect(t.api.seen("GET", `${base}/agent-models`)).toHaveLength(reads + 1);
    expect(selections).toEqual([expect.objectContaining({ model: "gpt-5.5" })]);
    expect(shown().agents?.agents.router.selection).toMatchObject({
      model: "gpt-5.5",
    });
  });

  it("shows the default Task model at once, saves a workspace's choices in order, and reads the Agents again after a refusal", async () => {
    const t = setup({ profiles: [codex], taskModel: { kind: "builtin" } });
    const sent: unknown[] = [];
    t.api.on("PUT", `${base}/task-model`, (request: SeenRequest) => {
      const { selection } = request.body as { selection: Json };
      sent.push(selection);
      if (selection.model === "gpt-5.4")
        return json(400, { error: "invalid_model_configuration" });
      // The server stores the choice with the effort it settles on.
      t.state.taskModel = { ...selection, reasoning_effort: "high" };
      return json(200, { selection: t.state.taskModel });
    });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    expect(shown().agents?.task_model).toEqual({ selection: { kind: "builtin" } });

    await expect(
      t.client.call("models.setTaskModel", {
        workspace: WS,
        // A runtime's model is an Agent's, never the workspace default.
        selection: { kind: "runtime", model: "gpt-5.5", reasoning_effort: null },
      } as never)
    ).rejects.toMatchObject({ code: "invalid_params" });

    const choose = (model: string) =>
      t.client.call("models.setTaskModel", {
        workspace: WS,
        selection: {
          kind: "catalog",
          model,
          reasoning_effort: null,
          allow_paid: true,
          profile_id: "profile-codex",
        },
      });
    const release = t.api.hold("PUT", `${base}/task-model`);
    const refused = expect(choose("gpt-5.4")).rejects.toMatchObject({ status: 400 });
    const later = choose("gpt-5.5");
    await t.time.pass(100);
    expect(shown().agents?.task_model.selection).toEqual({
      kind: "catalog",
      model: "gpt-5.5",
      reasoning_effort: null,
      allow_paid: true,
      profile_id: "profile-codex",
    });
    const reads = t.api.seen("GET", `${base}/agent-models`).length;
    release();
    await refused;
    await later;
    await t.time.pass(100);
    // In the order chosen; the refusal read the Agents again, and the later save shows what the server stored.
    expect(sent.map((s) => (s as Json).model)).toEqual(["gpt-5.4", "gpt-5.5"]);
    expect(t.api.seen("GET", `${base}/agent-models`)).toHaveLength(reads + 1);
    expect(shown().agents?.task_model.selection).toEqual({
      kind: "catalog",
      model: "gpt-5.5",
      reasoning_effort: "high",
      allow_paid: true,
      profile_id: "profile-codex",
    });
  });

  it("shows the default place to run Tasks at once, saves a workspace's places in order, and reads the Agents again after a refusal", async () => {
    const t = setup({
      profiles: [],
      taskPlace: { kind: "station", device_id: "dev-old" },
    });
    const sent: Json[] = [];
    t.api.on("PUT", `${base}/task-place`, (request: SeenRequest) => {
      const { place } = request.body as { place: Json };
      sent.push(place);
      if (place.kind === "cloud_vm") return json(400, { error: "cloud_vm_disabled" });
      t.state.taskPlace = place;
      return json(200, { place });
    });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    expect(shown().agents?.task_place).toEqual({
      place: { kind: "station", device_id: "dev-old" },
    });

    await expect(
      t.client.call("models.setTaskPlace", {
        workspace: WS,
        // A station names its computer.
        place: { kind: "station" },
      } as never)
    ).rejects.toMatchObject({ code: "invalid_params" });

    const choose = (place: Json) =>
      t.client.call("models.setTaskPlace", { workspace: WS, place } as never);
    const release = t.api.hold("PUT", `${base}/task-place`);
    const refused = expect(choose({ kind: "cloud_vm" })).rejects.toMatchObject({
      code: "cloud_vm_disabled",
      status: 400,
    });
    const later = choose({ kind: "salix" });
    await t.time.pass(100);
    expect(shown().agents?.task_place).toEqual({ place: { kind: "salix" } });
    const reads = t.api.seen("GET", `${base}/agent-models`).length;
    release();
    await refused;
    await later;
    await t.time.pass(100);
    // In the order chosen; the refusal read the Agents again, and the later save shows what the server stored.
    expect(sent).toEqual([{ kind: "cloud_vm" }, { kind: "salix" }]);
    expect(t.api.seen("GET", `${base}/agent-models`)).toHaveLength(reads + 1);
    expect(shown().agents?.task_place).toEqual({ place: { kind: "salix" } });
    expect(t.state.taskPlace).toEqual({ kind: "salix" });
  });

  it("offers a sandbox as a place where sandboxes are set up, and keeps that after a save answers the place alone", async () => {
    const t = setup({ profiles: [], taskPlace: { kind: "salix" }, sandboxes: true });
    t.api.on("PUT", `${base}/task-place`, (request: SeenRequest) => {
      const { place } = request.body as { place: Json };
      t.state.taskPlace = place;
      return json(200, { place });
    });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    expect(shown().agents?.task_place).toEqual({
      place: { kind: "salix" },
      sandboxes: true,
    });

    await t.client.call("models.setTaskPlace", {
      workspace: WS,
      place: { kind: "sandbox" },
    } as never);
    await t.time.pass(100);
    expect(shown().agents?.task_place).toEqual({
      place: { kind: "sandbox" },
      sandboxes: true,
    });
    expect(t.state.taskPlace).toEqual({ kind: "sandbox" });
  });

  it("renames the Router by the id its read gave, and shows the name to every window", async () => {
    const t = setup({ profiles: [] });
    t.api.on("PATCH", `${base}/agents/router`, {});
    const name = t.watch<{ name: string } | null>({ topic: "router", workspace: WS });
    await t.time.pass(100);
    expect(name()).toMatchObject({ name: "Router" });
    expect(t.api.seen("GET", `${base}/agent-models`)).toHaveLength(1);
    const renamed = t.client.call("models.renameAgent", {
      workspace: WS,
      name: " Atlas ",
    });
    await t.time.pass(100);
    await renamed;
    expect(t.api.seen("PATCH", `${base}/agents/router`)[0]!.body).toEqual({
      name: "Atlas",
    });
    expect(name()).toMatchObject({ agent: "router", name: "Atlas" });
    expect(t.api.seen("GET", `${base}/agent-models`)).toHaveLength(1);
  });

  it("renaming preserves the selected reply style", async () => {
    const t = setup({ profiles: [], replyStyle: "chat" });
    t.api.on("PATCH", `${base}/agents/router`, {});
    const shown = t.watch<{ name: string; reply_style?: string }>({
      topic: "router",
      workspace: WS,
      read: "settings",
    });
    await t.time.pass(100);
    expect(shown().reply_style).toBe("chat");
    const renamed = t.client.call("models.renameAgent", {
      workspace: WS,
      name: "Atlas",
    });
    await t.time.pass(100);
    await renamed;
    expect(shown().name).toBe("Atlas");
    expect(shown().reply_style).toBe("chat");
  });

  it("refreshes the Router for every window, and a refresh read before a rename does not bring the old name back", async () => {
    const t = setup({ profiles: [], replyStyle: "concise" });
    t.api.on("PATCH", `${base}/agents/router`, {});
    const shown = t.watch<{ name: string; reply_style?: string } | null>({
      topic: "router",
      workspace: WS,
      read: "settings",
    });
    await t.time.pass(100);
    expect(await t.client.call("router.refresh", { workspace: WS })).toMatchObject({
      name: "Router",
      reply_style: "chat",
    });

    // The server answers the old name; its body arrives after the rename.
    const release = t.api.holdBody("GET", `${base}/agent-models`);
    const refreshed = t.client.call("router.refresh", { workspace: WS });
    await t.time.pass(100);
    await t.client.call("models.renameAgent", { workspace: WS, name: "Atlas" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ name: "Atlas" });
    t.state.routerName = "Atlas";
    release();
    expect(await refreshed).toMatchObject({ name: "Atlas" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ name: "Atlas", reply_style: "chat" });
  });

  it("shows the Router's reply style at once, saves it, and reads the Router again after a refusal", async () => {
    const t = setup({ profiles: [], replyStyle: "default" });
    let refuse = false;
    t.api.on("PUT", `${base}/reply-style`, (request: SeenRequest) => {
      if (refuse) return json(500, { error: "unavailable" });
      const { reply_style } = request.body as { reply_style: string };
      t.state.replyStyle = reply_style;
      return json(200, { reply_style });
    });
    const shown = t.watch<{ reply_style?: string } | null>({
      topic: "router",
      workspace: WS,
      read: "settings",
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ reply_style: "default" });

    await expect(
      t.client.call("models.setReplyStyle", { workspace: WS, style: "terse" } as never)
    ).rejects.toMatchObject({ code: "invalid_params" });

    const release = t.api.hold("PUT", `${base}/reply-style`);
    const saved = t.client.call("models.setReplyStyle", {
      workspace: WS,
      style: "chat",
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ reply_style: "chat" });
    release();
    await saved;
    expect(t.api.seen("PUT", `${base}/reply-style`)[0]!.body).toEqual({
      reply_style: "chat",
    });
    expect(t.state.replyStyle).toBe("chat");

    refuse = true;
    const reads = t.api.seen("GET", `${base}/agent-models`).length;
    await expect(
      t.client.call("models.setReplyStyle", { workspace: WS, style: "default" })
    ).rejects.toMatchObject({ status: 500 });
    await t.time.pass(100);
    // The refusal read the Router again: it shows what the server holds.
    expect(t.api.seen("GET", `${base}/agent-models`).length).toBeGreaterThan(reads);
    expect(shown()).toMatchObject({ reply_style: "chat" });
  });

  it("normalizes a legacy cached concise reply style to chat when opening offline", async () => {
    const host = new FakeHost();
    const prep = startTestCore(host);
    prep.observeSession(signedIn());
    prep.session
      .current()!
      .putDoc(
        `router:${WS}`,
        { agent: "router", name: "Router", reply_style: "concise" },
        0
      );
    prep.runner.shutdown();

    const t = setup({ profiles: [], replyStyle: "chat" }, host);
    t.api.on("GET", `${base}/agent-models`, () => offline());
    const shown = t.watch<{ name: string; reply_style?: string } | null>({
      topic: "router",
      workspace: WS,
      read: "settings",
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ name: "Router", reply_style: "chat" });
  });

  it("waits on a device-code sign-in at the server's interval until it expires", async () => {
    const t = setup({ profiles: [] });
    const expires = new Date(t.time.now() + 60_000).toISOString();
    t.api.on("POST", `${profilesPath}/oauth`, {
      id: "attempt-1",
      url: "https://example.com/device",
      expires_at: expires,
      mode: "device",
      user_code: "ABCD-1234",
      interval: 5,
    });
    t.api.on("POST", `${profilesPath}/oauth/attempt-1`, {
      status: "pending",
      interval: 20,
    });
    t.watch({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const begun = t.client.call("models.signIn.begin", {
      workspace: WS,
      provider: "codex",
      account: "profile-codex",
      version: "v1",
    });
    await t.time.pass(100);
    await expect(begun).resolves.toMatchObject({ user_code: "ABCD-1234" });
    expect(t.api.seen("POST", `${profilesPath}/oauth`)[0]!.body).toEqual({
      provider: "codex",
      mode: "device",
      account_id: "profile-codex",
      version: "v1",
    });
    const waited = expect(
      t.client.call("models.signIn.wait", { workspace: WS, attempt: "attempt-1" })
    ).rejects.toMatchObject({ code: "authorization_expired" });
    const polls = () => t.api.seen("POST", `${profilesPath}/oauth/attempt-1`).length;
    await t.time.pass(4_900, 100);
    expect(polls()).toBe(0);
    await t.time.pass(200, 100);
    expect(polls()).toBe(1);
    // Then every 20 s, as the server said: at 25 s and 45 s; at 65 s it has expired.
    await t.time.pass(70_000, 1_000);
    await waited;
    expect(polls()).toBe(3);
  });

  it("finishes a device-code sign-in with the new profile, and reads the profiles again", async () => {
    const t = setup({ profiles: [] });
    t.api.on("POST", `${profilesPath}/oauth`, {
      id: "attempt-2",
      url: "https://example.com/device",
      expires_at: new Date(t.time.now() + 600_000).toISOString(),
      mode: "device",
      user_code: "WXYZ-0000",
    });
    t.api.on("POST", `${profilesPath}/oauth/attempt-2`, () => {
      t.state.profiles.push(codex);
      return json(200, codex);
    });
    const shown = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const begun = t.client.call("models.signIn.begin", {
      workspace: WS,
      provider: "codex",
    });
    await t.time.pass(100);
    await begun;
    const waited = t.client.call("models.signIn.wait", {
      workspace: WS,
      attempt: "attempt-2",
    });
    await t.time.pass(5_100, 100);
    await expect(waited).resolves.toMatchObject({ id: "profile-codex" });
    expect(shown().profiles?.map((p) => p.id)).toEqual(["profile-codex"]);
  });

  it("reloads lent agent-models after subscription callback and device reauthorization", async () => {
    const t = setup({ profiles: [structuredClone(codex)] });
    t.api.on("POST", `${profilesPath}/oauth`, {
      id: "attempt-reauth",
      url: "https://example.com/oauth",
      expires_at: new Date(t.time.now() + 600_000).toISOString(),
    });
    t.api.on("POST", `${profilesPath}/oauth/attempt-reauth`, () =>
      json(200, { ...codex, version: "v2", status: "active" })
    );
    t.watch({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const beforeComplete = t.api.seen("GET", `${base}/agent-models`).length;
    const begun = t.client.call("models.signIn.begin", {
      workspace: WS,
      provider: "claude",
      account: "profile-codex",
      version: "v1",
    });
    await t.time.pass(100);
    await begun;
    const completed = t.client.call("models.signIn.complete", {
      workspace: WS,
      attempt: "attempt-reauth",
      code: "auth-code-ok",
    });
    await t.time.pass(100);
    await expect(completed).resolves.toMatchObject({
      id: "profile-codex",
      status: "active",
    });
    expect(t.api.seen("GET", `${base}/agent-models`).length).toBeGreaterThan(
      beforeComplete
    );
  });

  it("hides unlisted models from task pickers while keeping catalog metadata, custom dedup, and explicit defaults", async () => {
    const withListed = {
      ...catalog,
      models: catalog.models.map((m) => ({
        ...m,
        listed: m.id !== "gpt-5.4",
      })),
    };
    const customGateway = {
      id: "profile-custom",
      credential_kind: "provider_api_key",
      source: "custom",
      name: "Gateway",
      status: "ok",
      disabled: false,
      version: "1",
      connection: {
        endpoint: "https://gw.example/v1",
        protocol: "openai_completions",
      },
      models: ["gpt-5.4", "custom-only"],
    };
    const t = setup({
      profiles: [structuredClone(codex), customGateway],
      taskModel: { kind: "builtin" },
    });
    t.api.on("GET", "/v1/comma/model-catalog", json(200, withListed));
    const watch = t.watch<ModelsValue>({ topic: "models", prefer: WS });
    await t.time.pass(100);
    const val = watch();

    // Full catalog metadata stays in `models` for lookup/warnings, and custom
    // endpoints do not re-add hidden catalog models as raw `vendor: "custom"` entries.
    expect(val.models.find((m) => m.id === "gpt-5.4")?.vendor).toBe("openai");
    expect(val.models.find((m) => m.id === "gpt-5.4")?.listed).toBe(false);
    expect(val.models.find((m) => m.id === "custom-only")?.vendor).toBe("custom");
    expect(val.cloudTaskModels.map((m) => m.id)).not.toContain("gpt-5.4");
    expect(val.cloudTaskModels.map((m) => m.id)).toContain("gpt-5.5");
    expect(val.cloudTaskModels.map((m) => m.id)).toContain("custom-only");
    expect(val.sandboxTaskRuns.map((r) => r.model)).not.toContain("gpt-5.4");
    expect(val.sandboxTaskRuns.map((r) => r.model)).toContain("gpt-5.5");

    // An unlisted model stays in cloudTaskModels when it is the workspace's chosen default.
    const tDefault = setup({
      profiles: [structuredClone(codex)],
      taskModel: {
        kind: "catalog",
        model: "gpt-5.4",
        reasoning_effort: null,
        allow_paid: false,
        profile_id: null,
      },
    });
    tDefault.api.on("GET", "/v1/comma/model-catalog", json(200, withListed));
    const watchDefault = tDefault.watch<ModelsValue>({ topic: "models", prefer: WS });
    await tDefault.time.pass(100);
    expect(watchDefault().cloudTaskModels.map((m) => m.id)).toContain("gpt-5.4");
  });
});
