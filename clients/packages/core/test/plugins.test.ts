import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type {
  McpServersValue,
  PluginNotice,
  PluginsValue,
  OnboardingPluginList,
  PluginSourcesValue,
  PluginStationsValue,
  PluginToolGroupsValue,
} from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  offline,
  signedIn,
  signedOut,
  startTestCore,
} from "../src/testing/index.ts";

const WS = "ws-1";
const plugin = (id: string, extra: Record<string, unknown> = {}) => ({
  id,
  name: id[0]!.toUpperCase() + id.slice(1),
  summary: `${id} for Comma`,
  brand: id,
  category: "",
  installed: false,
  locked: false,
  mcps: [],
  skills: [],
  ...extra,
});
const catalogPath = `/v1/comma/workspaces/${WS}/plugins`;
const workspace = { id: WS, group_id: "g-1", name: "Mine", status: "ready" };

function setup(host = new FakeHost()) {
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
      (e) => values.set(key, { error: e.code })
    );
    return () => values.get(key) as T;
  };
  return { host, core, client, time: host.time!, api: host.api, watch };
}

const mcpServerRow = (status: string, tools = 0) => ({
  id: "b1",
  name: "Shengcai",
  url: "https://shengcai.example/mcp",
  status,
  tools,
});

describe("MCP servers", () => {
  const path = `/v1/comma/workspaces/${WS}/mcp-servers`;

  it("follows a sign-in in the browser until the server is connected, then stops reading", async () => {
    const { client, core, time, api, watch } = setup();
    api.on("GET", path, { servers: [] });
    api.on("POST", path, {
      servers: [mcpServerRow("needs_authorization")],
      authorizationUrl: "https://auth.example/go",
    });
    core.observeSession(signedIn());
    const value = watch<McpServersValue>({ topic: "mcpServers", workspace: WS });
    await time.pass(100);
    expect(value()).toEqual({ servers: [], error: null });

    const answer = await client.call("mcpServer.add", {
      workspace: WS,
      url: "https://shengcai.example/mcp",
    });
    expect(answer).toEqual({ authorizationUrl: "https://auth.example/go" });
    expect(api.seen("POST", path).at(-1)?.body).toEqual({
      url: "https://shengcai.example/mcp",
    });
    await time.pass(100);
    expect(value().servers?.[0]?.status).toBe("needs_authorization");

    api.on("GET", path, { servers: [mcpServerRow("needs_authorization")] });
    await time.pass(2_000, 100);
    expect(value().servers?.[0]?.status).toBe("needs_authorization");

    api.on("GET", path, { servers: [mcpServerRow("connected", 3)] });
    await time.pass(2_000, 100);
    expect(value().servers?.[0]).toMatchObject({ status: "connected", tools: 3 });

    const reads = api.seen("GET", path).length;
    await time.pass(60_000, 1_000);
    expect(api.seen("GET", path)).toHaveLength(reads);
  });

  it("gives the server's reason to whoever asked, and reads what is there", async () => {
    const { client, core, time, api, watch } = setup();
    api.on("GET", path, { servers: [mcpServerRow("connected", 1)] });
    api.on("POST", path, json(400, { error: "mcp_server_exists" }));
    core.observeSession(signedIn());
    const value = watch<McpServersValue>({ topic: "mcpServers", workspace: WS });
    await time.pass(100);

    await expect(
      client.call("mcpServer.add", {
        workspace: WS,
        url: "https://shengcai.example/mcp",
      })
    ).rejects.toMatchObject({ code: "mcp_server_exists" });
    await time.pass(100);
    expect(value().servers).toHaveLength(1);
  });

  it("removes a server and shows the list the server answers", async () => {
    const { client, core, time, api, watch } = setup();
    api.on("GET", path, { servers: [mcpServerRow("connected", 1)] });
    api.on("DELETE", `${path}/b1`, { servers: [] });
    core.observeSession(signedIn());
    const value = watch<McpServersValue>({ topic: "mcpServers", workspace: WS });
    await time.pass(100);

    await client.call("mcpServer.remove", { workspace: WS, server: "b1" });
    await time.pass(100);
    expect(value().servers).toEqual([]);
  });

  it("keeps the organization catalog and workspace bindings together across MCP changes", async () => {
    const { client, core, time, api, watch } = setup();
    const server = "mcp_docs";
    const definition = {
      id: server,
      name: "Acme Docs",
      url: "https://docs.example.com/mcp",
      transport: "streamable-http",
      bound: false,
      bound_groups_count: 1,
    };
    const bound = { ...definition, bound: true, bound_groups_count: 2 };
    const connected = mcpServerRow("connected", 4);
    const updated = { ...bound, name: "Acme Handbook", transport: "sse" };
    const local = { ...definition, id: "mcp_local", url: null, transport: null };
    api.on("GET", path, { servers: [], organization_servers: [definition, local] });
    api.on("POST", `${path}/${server}/bind`, {
      servers: [mcpServerRow("needs_authorization")],
      organization_servers: [bound],
      authorizationUrl: "https://auth.example/go",
    });
    api.on("PATCH", `${path}/${server}/definition`, {
      servers: [connected],
      organization_servers: [updated],
    });
    api.on("DELETE", `${path}/${server}/definition`, {
      servers: [],
      organization_servers: [],
      removed_bindings_count: 2,
    });

    core.observeSession(signedIn());
    const value = watch<McpServersValue>({ topic: "mcpServers", workspace: WS });
    await time.pass(100);
    expect(value()).toMatchObject({
      servers: [],
      organizationServers: [definition, local],
    });

    await expect(
      client.call("mcpServer.bind", { workspace: WS, server })
    ).resolves.toEqual({
      authorizationUrl: "https://auth.example/go",
    });
    await time.pass(100);
    expect(value()).toMatchObject({
      servers: [{ status: "needs_authorization" }],
      organizationServers: [bound],
    });

    const { name, url, transport } = updated;
    await client.call("mcpServer.editDefinition", {
      workspace: WS,
      server,
      name,
      url,
      transport,
    });
    await time.pass(100);
    expect(api.seen("PATCH", `${path}/${server}/definition`).at(-1)?.body).toEqual({
      name,
      url,
      transport,
    });
    expect(value()).toMatchObject({
      servers: [connected],
      organizationServers: [updated],
    });

    const disconnected = { ...updated, bound: false, bound_groups_count: 1 };
    api.on("DELETE", `${path}/b1`, { servers: [] });
    api.on("GET", path, { servers: [], organization_servers: [disconnected] });
    await client.call("mcpServer.remove", { workspace: WS, server: "b1" });
    await time.pass(100);
    expect(value()).toMatchObject({ servers: [], organizationServers: [disconnected] });

    await client.call("mcpServer.removeDefinition", { workspace: WS, server });
    await time.pass(100);
    expect(value()).toEqual({ servers: [], organizationServers: [], error: null });
  });
});

describe("the plugin catalog", () => {
  it("lists local-computer plugins in a Team Workspace while keeping mac-apps unlisted", async () => {
    const host = new FakeHost();
    host.api.on("GET", "/v1/comma/workspaces", {
      data: [{ ...workspace, kind: "team", org_name: "Acme" }],
    });
    host.api.on("GET", catalogPath, {
      data: [
        plugin("github", { installed: true }),
        plugin("stillfail", { installed: true }),
        plugin("mac-apps", { installed: true }),
        plugin("blender"),
        plugin("notion"),
      ],
    });
    const t = setup(host);
    t.core.observeSession(signedIn());
    t.watch({ topic: "workspaces" });
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);
    const value = shown();
    expect(value).toMatchObject({
      status: "ready",
      installed: ["github", "stillfail"],
    });
    expect(
      value.status === "ready" ? value.categories.flatMap((c) => c.plugins) : []
    ).toEqual(["blender", "notion"]);
  });

  it("shows what the device kept at once, offline, and what the server says once it answers", async () => {
    const host = new FakeHost();
    host.api.on("GET", catalogPath, {
      data: [plugin("github"), plugin("notion", { installed: true })],
    });
    const first = setup(host);
    first.core.observeSession(signedIn());
    const shown = first.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await first.time.pass(100);
    expect(shown()).toMatchObject({ status: "ready", installed: ["notion"] });
    first.core.close();

    // The app starts again with no network: the catalog comes from the device.
    host.api.on("GET", catalogPath, offline());
    const again = setup(host);
    again.core.observeSession(signedIn());
    const cached = again.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await again.time.pass(50);
    expect(cached()).toMatchObject({ status: "ready", installed: ["notion"] });

    // The network is back: the next try (10 s later) brings the server's catalog in.
    host.api.on("GET", catalogPath, {
      data: [
        plugin("github", { installed: true }),
        plugin("notion", { installed: true }),
      ],
    });
    await again.time.pass(10_000, 500);
    expect(cached()).toMatchObject({
      status: "ready",
      installed: ["github", "notion"],
    });
  });

  it("tells the server what the app is and what this core can do, so it offers nothing an older app cannot use", async () => {
    const host = new FakeHost();
    host.client = { kind: "electron", platform: "macos", version: "1.0.8" };
    host.api.on("GET", catalogPath, { data: [plugin("github")] });
    const t = setup(host);
    t.core.observeSession(signedIn());
    t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);
    const [request] = t.api.seen("GET", catalogPath);
    expect(request?.headers).toEqual(
      expect.arrayContaining([
        ["x-comma-client", "electron/macos/1.0.8"],
        [
          "x-comma-client-capabilities",
          "device-plugins,blender-plugin,plugin-oauth-code",
        ],
      ])
    );
  });

  it("groups both China Services names and keeps custom categories distinct", async () => {
    const t = setup();
    const names = [
      "中国服务",
      "China Services",
      "Design",
      "Compute",
      "Developer",
      "Integrations",
      "其他",
      "更多",
      "Mac",
    ];
    t.api.on("GET", catalogPath, {
      data: names.map((category, i) => plugin(`example-${i}`, { category })),
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      status: "ready",
      categories: [
        { id: "china-services", plugins: ["example-0", "example-1"] },
        { id: "design" },
        { id: "compute" },
        { id: "developer" },
        { id: "integrations", name: null },
        { id: "custom-" + encodeURIComponent("其他"), name: "其他" },
        { id: "custom-" + encodeURIComponent("更多"), name: "更多" },
        { id: "mac" },
      ],
    });
  });

  it("says why a first read failed, and reads again every 10 s until it can", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, json(503, { error: "upstream_unavailable" }));
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      status: "error",
      error: { code: "upstream_unavailable", status: 503 },
    });
    t.api.on("GET", catalogPath, { data: [plugin("github")] });
    await t.time.pass(9_000, 500);
    expect(t.api.seen("GET", catalogPath)).toHaveLength(1);
    await t.time.pass(1_500, 500);
    expect(t.api.seen("GET", catalogPath)).toHaveLength(2);
    expect(shown()).toMatchObject({
      status: "ready",
      categories: [{ id: "integrations", name: null, plugins: ["github"] }],
    });
  });

  it("picks the preferred workspace when it can have plugins, and the first ready one when not", async () => {
    const t = setup();
    t.api.on("GET", "/v1/comma/workspaces", {
      data: [
        { ...workspace, id: "ws-0", status: "provisioning" },
        workspace,
        { ...workspace, id: "ws-2" },
      ],
    });
    t.api.on("GET", "/v1/comma/workspaces/*", { data: [] });
    t.core.observeSession(signedIn());
    const preferred = t.watch<PluginsValue>({ topic: "plugins", prefer: "ws-2" });
    const fallback = t.watch<PluginsValue>({ topic: "plugins", prefer: "ws-0" });
    await t.time.pass(100);
    expect(preferred()).toMatchObject({ status: "ready", workspace: "ws-2" });
    expect(fallback()).toMatchObject({ status: "ready", workspace: WS });
  });

  it("without a preference shows the active workspace's catalog, and follows a switch", async () => {
    const t = setup();
    t.api.on("GET", "/v1/comma/workspaces", {
      data: [workspace, { ...workspace, id: "ws-team", kind: "team", org_id: "org" }],
    });
    t.api.on("GET", "/v1/comma/workspaces/*", { data: [] });
    t.core.observeSession(signedIn());
    const list = t.watch({ topic: "workspaces" });
    await t.time.pass(100);
    expect(list()).toMatchObject({ status: "ready" });
    await t.client.call("workspace.select", { workspace: "ws-team" });
    const shown = t.watch<PluginsValue>({ topic: "plugins" });
    await t.time.pass(100);
    // The active Team workspace's catalog, not the first (Personal) one's.
    expect(shown()).toMatchObject({ status: "ready", workspace: "ws-team" });
    expect(t.api.seen("GET", catalogPath)).toHaveLength(0);

    await t.client.call("workspace.select", { workspace: WS });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ status: "ready", workspace: WS });
    expect(t.api.seen("GET", catalogPath)).toHaveLength(1);
    expect(t.api.seen("GET", "/v1/comma/workspaces/ws-team/plugins")).toHaveLength(1);
  });

  it("never falls back to personal plugins when the active Team Workspace is lost or provisioning", async () => {
    const t = setup();
    let list: Array<Record<string, unknown>> = [
      workspace,
      {
        ...workspace,
        id: "ws-team",
        kind: "team",
        org_id: "org",
        status: "provisioning",
      },
    ];
    t.api.on("GET", "/v1/comma/workspaces", () => json(200, { data: list }));
    t.api.on("GET", "/v1/comma/workspaces/*", { data: [] });
    t.core.observeSession(signedIn());
    const workspaces = t.watch({ topic: "workspaces" });
    await t.time.pass(100);
    expect(workspaces()).toMatchObject({ status: "ready" });

    // Selecting a provisioning Team Workspace must not fall back to the personal catalog.
    await t.client.call("workspace.select", { workspace: "ws-team" });
    const shown = t.watch<PluginsValue>({ topic: "plugins" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ status: "empty" });
    expect(t.api.seen("GET", catalogPath)).toHaveLength(0);

    // Losing an active Team Workspace must also not fall back to the personal catalog.
    list = [workspace, { ...workspace, id: "ws-team", kind: "team", org_id: "org" }];
    await t.client.call("workspace.refresh", {});
    await t.time.pass(100);
    expect(shown()).toMatchObject({ status: "ready", workspace: "ws-team" });

    list = [workspace];
    await t.client.call("workspace.refresh", {});
    await t.time.pass(100);
    expect(shown()).toMatchObject({ status: "empty" });
    expect(t.api.seen("GET", catalogPath)).toHaveLength(0);
  });

  it("never falls back to a Team Workspace catalog when a personal workspace is provisioning", async () => {
    const t = setup();
    t.api.on("GET", "/v1/comma/workspaces", {
      data: [
        { ...workspace, status: "provisioning" },
        { ...workspace, id: "ws-team", kind: "team", org_id: "org" },
      ],
    });
    t.api.on("GET", "/v1/comma/workspaces/*", { data: [] });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ status: "empty" });
    expect(t.api.seen("GET", "/v1/comma/workspaces/ws-team/plugins")).toHaveLength(0);
  });

  it("keeps nothing of an account that signed out, and shows another account none of it", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("github", { installed: true })] });
    t.core.observeSession(signedIn("alice"));
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ status: "ready" });
    const alicesDb = [...t.host.dbs.keys()][0]!;

    t.api.on("GET", catalogPath, offline());
    t.core.observeSession(signedIn("bob"));
    await t.time.pass(100);
    expect(shown()).toMatchObject({ status: "error" });
    expect(t.host.deleted).toEqual([alicesDb]);
    t.core.observeSession(signedOut());
    await t.time.pass(100);
    expect(t.host.dbs.size).toBe(0);
  });

  it("lists Lark and Feishu, which install by a scan", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, {
      data: [plugin("feishu", { installed: true }), plugin("lark"), plugin("github")],
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      status: "ready",
      installed: ["feishu"],
      categories: [{ id: "integrations", name: null, plugins: ["lark", "github"] }],
    });
  });
});

describe("installing a plugin", () => {
  it("requests a credential, reports a rejected token, and installs on retry without publishing the token", async () => {
    const t = setup();
    const credentialSetup = {
      key: "X_BEARER_TOKEN",
      label: "App-only Bearer Token",
      helpUrl: "https://console.x.com/",
    };
    const x = plugin("x", { credentialSetup });
    const installPath = `${catalogPath}/x/install`;
    const rejected = "rejected-test-token";
    const accepted = "accepted-test-token";
    let installed = false;
    t.api.on("GET", catalogPath, () => json(200, { data: [{ ...x, installed }] }));
    t.api.on("POST", installPath, (request) => {
      const token = (request.body as { config_values?: Record<string, string> })
        .config_values?.X_BEARER_TOKEN;
      if (!token)
        return json(200, {
          plugin: x,
          authorization: null,
          configuration: credentialSetup,
        });
      if (token === rejected)
        return json(422, { error: "plugin_credential_rejected", message: rejected });
      installed = true;
      return json(200, { plugin: { ...x, installed }, authorization: null });
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    const doing = t.watch<unknown>({ topic: "doing" });
    await t.time.pass(100);
    await t.client.call("plugin.install", { workspace: WS, plugin: "x" });
    await t.time.pass(100);
    expect(notices().notices).toMatchObject([
      {
        kind: "configure",
        configuration: { workspace: WS, plugin: { id: "x" }, setup: credentialSetup },
      },
    ]);
    const submit = (token: string) =>
      t.client.call("plugin.install", {
        workspace: WS,
        plugin: "x",
        configValues: { X_BEARER_TOKEN: token },
      });
    await expect(submit(rejected)).resolves.toEqual({ failure: "credential_rejected" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ status: "ready", installed: [] });
    await expect(submit(accepted)).resolves.toEqual({});
    await t.time.pass(100);
    expect(shown()).toMatchObject({ status: "ready", installed: ["x"] });
    expect(t.api.seen("POST", installPath).at(-1)?.body).toEqual({
      contract: "unified_v1",
      config_values: { X_BEARER_TOKEN: accepted },
    });
    const published = JSON.stringify([shown(), notices(), doing()]);
    expect(published).not.toContain(rejected);
    expect(published).not.toContain(accepted);
    t.core.close();
    t.api.on("GET", catalogPath, offline());
    const again = setup(t.host);
    again.core.observeSession(signedIn());
    const cached = again.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await again.time.pass(100);
    expect(cached()).toMatchObject({ status: "ready", installed: ["x"] });
    expect(JSON.stringify(cached())).not.toContain(accepted);
  });

  it("opens its authorization, backs off its checks, and shows it installed once the browser is done", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("github")] });
    let authorized = false;
    t.api.on("POST", `${catalogPath}/github/install`, () =>
      json(
        200,
        authorized
          ? { plugin: plugin("github", { installed: true }), authorization: null }
          : {
              plugin: plugin("github"),
              authorization: {
                state: "attempt-1",
                authorizationUrl: "https://github.test/authorize",
              },
            }
      )
    );
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);

    const answer = t.client.call("plugin.install", { workspace: WS, plugin: "github" });
    await t.time.pass(100);
    await expect(answer).resolves.toEqual({
      authorizationUrl: "https://github.test/authorize",
      authorizationState: "attempt-1",
    });
    expect(shown()).toMatchObject({
      plugins: [{ id: "github", activity: "authorizing" }],
    });

    await t.time.pass(6_000, 250);
    const checks = t.api.seen("POST", `${catalogPath}/github/install`).slice(1);
    expect(checks.length).toBe(2);
    expect(checks[0]!.body).toEqual({
      contract: "unified_v1",
      authorization_state: "attempt-1",
      verify_only: true,
    });

    authorized = true;
    await t.time.pass(5_100, 250);
    expect(shown()).toMatchObject({
      plugins: [{ id: "github", installed: true, activity: "idle" }],
      installed: ["github"],
    });
  });

  it("shows a scan's code, asks at its interval with the registration sealed again, and shows it installed once the member confirmed", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("lark")] });
    const asked: unknown[] = [];
    let made = false;
    t.api.on("POST", `${catalogPath}/lark/install`, (request) => {
      const body = request.body as { registration?: string };
      asked.push(body);
      if (made)
        return json(200, {
          plugin: plugin("lark", { installed: true }),
          authorization: null,
        });
      return json(200, {
        plugin: plugin("lark"),
        authorization: null,
        registration: body.registration
          ? { state: "waiting", token: `${body.registration}+` }
          : {
              state: "waiting",
              url: "https://open.larksuite.com/page/cli?user_code=ABCD",
              intervalS: 5,
              expiresInS: 600,
              token: "sealed",
            },
      });
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);

    const answer = t.client.call("plugin.install", { workspace: WS, plugin: "lark" });
    await t.time.pass(100);
    await expect(answer).resolves.toEqual({});
    expect(shown()).toMatchObject({
      plugins: [
        {
          id: "lark",
          activity: "scanning",
          scan: { url: "https://open.larksuite.com/page/cli?user_code=ABCD" },
        },
      ],
    });

    // A window getting the focus back (from Lark, after confirming) asks nothing sooner: Lark throttles it.
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(100);
    expect(asked).toHaveLength(1);

    // Asked at 5 s and 13 s, each time with what the server sealed last.
    await t.time.pass(12_900, 250);
    expect(asked.slice(1)).toEqual([
      { contract: "unified_v1", registration: "sealed" },
      { contract: "unified_v1", registration: "sealed+" },
    ]);
    expect(shown()).toMatchObject({ plugins: [{ id: "lark", activity: "scanning" }] });

    made = true;
    await t.time.pass(8_000, 250);
    expect(shown()).toMatchObject({
      plugins: [{ id: "lark", installed: true, activity: "idle" }],
      installed: ["lark"],
    });
    expect(shown()).not.toMatchObject({ plugins: [{ scan: expect.anything() }] });
  });

  it("after the scan made the app, shows the member's own sign-in in the same dialog until they confirm it", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("lark")] });
    const asked: unknown[] = [];
    let step: "scan" | "member" | "signed_in" = "scan";
    t.api.on("POST", `${catalogPath}/lark/install`, (request) => {
      const body = request.body as { registration?: string };
      asked.push(body);
      if (!body.registration)
        return json(200, {
          plugin: plugin("lark"),
          authorization: null,
          registration: {
            state: "waiting",
            url: "https://open.larksuite.com/page/cli?user_code=ABCD",
            intervalS: 5,
            expiresInS: 600,
            token: "sealed-scan",
          },
        });
      if (step === "scan") {
        step = "member";
        return json(200, {
          plugin: plugin("lark", { installed: true }),
          authorization: null,
          registration: {
            state: "waiting",
            step: "member",
            url: "https://accounts.larksuite.com/verify?code=WXYZ",
            intervalS: 5,
            expiresInS: 240,
            token: "sealed-member",
          },
        });
      }
      if (step === "member")
        return json(200, {
          plugin: plugin("lark", { installed: true }),
          authorization: null,
          registration: { state: "waiting", step: "member", token: "sealed-member" },
        });
      return json(200, {
        plugin: plugin("lark", { installed: true }),
        authorization: null,
      });
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);

    void t.client.call("plugin.install", { workspace: WS, plugin: "lark" });
    await t.time.pass(5_200, 250);
    expect(shown()).toMatchObject({
      plugins: [
        {
          id: "lark",
          installed: true,
          activity: "scanning",
          scan: {
            url: "https://accounts.larksuite.com/verify?code=WXYZ",
            step: "member",
          },
        },
      ],
    });

    await t.time.pass(5_000, 250);
    expect(asked.at(-1)).toEqual({
      contract: "unified_v1",
      registration: "sealed-member",
    });
    expect(shown()).toMatchObject({ plugins: [{ id: "lark", activity: "scanning" }] });

    step = "signed_in";
    await t.time.pass(8_000, 250);
    expect(shown()).toMatchObject({
      plugins: [{ id: "lark", installed: true, activity: "idle" }],
    });
    expect(shown()).not.toMatchObject({ plugins: [{ scan: expect.anything() }] });
  });

  it("says a declined sign-in after the scan ended only the sign-in", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("lark")] });
    t.api.on("POST", `${catalogPath}/lark/install`, (request) =>
      json(200, {
        plugin: plugin("lark", { installed: true }),
        authorization: null,
        registration: (request.body as { registration?: string }).registration
          ? { state: "denied", step: "member" }
          : {
              state: "waiting",
              step: "member",
              url: "https://accounts.larksuite.com/verify?code=WXYZ",
              intervalS: 5,
              token: "sealed-member",
            },
      })
    );
    t.core.observeSession(signedIn());
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);

    void t.client.call("plugin.install", { workspace: WS, plugin: "lark" });
    await t.time.pass(5_200, 250);
    expect(notices().notices).toMatchObject([
      { kind: "scan_failed", plugin: "lark", scan: "denied", scanStep: "member" },
    ]);
  });

  it("says why a Team member's sign-in was refused before it began, and asks no more", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("feishu")] });
    t.api.on("POST", `${catalogPath}/feishu/install`, () =>
      json(200, {
        plugin: plugin("feishu", { installed: true }),
        authorization: null,
        registration: {
          state: "failed",
          step: "member",
          error: "member_not_in_directory",
        },
      })
    );
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);

    void t.client.call("plugin.install", { workspace: WS, plugin: "feishu" });
    await t.time.pass(200);
    expect(notices().notices).toMatchObject([
      {
        kind: "scan_failed",
        plugin: "feishu",
        scan: "failed",
        scanStep: "member",
        message: "member_not_in_directory",
      },
    ]);
    expect(shown()).toMatchObject({
      plugins: [{ id: "feishu", installed: true, activity: "idle" }],
    });

    await t.time.pass(20_000, 1_000);
    expect(t.api.seen("POST", `${catalogPath}/feishu/install`).length).toBe(1);
  });

  it("ends a scan the member declined with one notice, and asks no more", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("lark")] });
    t.api.on("POST", `${catalogPath}/lark/install`, (request) =>
      json(200, {
        plugin: plugin("lark"),
        authorization: null,
        registration: (request.body as { registration?: string }).registration
          ? { state: "denied" }
          : {
              state: "waiting",
              url: "https://lark.test/c",
              intervalS: 5,
              token: "sealed",
            },
      })
    );
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);

    void t.client.call("plugin.install", { workspace: WS, plugin: "lark" });
    await t.time.pass(5_200, 250);
    expect(notices().notices).toMatchObject([
      { kind: "scan_failed", plugin: "lark", scan: "denied" },
    ]);
    expect(shown()).toMatchObject({ plugins: [{ id: "lark", activity: "idle" }] });

    await t.time.pass(20_000, 1_000);
    expect(t.api.seen("POST", `${catalogPath}/lark/install`).length).toBe(2);
  });

  it("gives what the server said when a scan failed", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("lark")] });
    t.api.on("POST", `${catalogPath}/lark/install`, (request) =>
      json(200, {
        plugin: plugin("lark"),
        authorization: null,
        registration: (request.body as { registration?: string }).registration
          ? { state: "failed", error: "This is a Feishu account." }
          : {
              state: "waiting",
              url: "https://lark.test/c",
              intervalS: 5,
              token: "sealed",
            },
      })
    );
    t.core.observeSession(signedIn());
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);

    void t.client.call("plugin.install", { workspace: WS, plugin: "lark" });
    await t.time.pass(5_200, 250);
    expect(notices().notices).toMatchObject([
      { kind: "scan_failed", scan: "failed", message: "This is a Feishu account." },
    ]);
  });

  describe("a scan whose checks fail", () => {
    const waiting = {
      plugin: plugin("lark"),
      authorization: null,
      registration: {
        state: "waiting",
        url: "https://lark.test/c",
        intervalS: 5,
        token: "sealed",
      },
    };
    const installPath = `${catalogPath}/lark/install`;
    function scan(check: () => unknown) {
      const t = setup();
      t.api.on("GET", catalogPath, { data: [plugin("lark")] });
      t.api.on("POST", installPath, (request) =>
        (request.body as { registration?: string }).registration
          ? check()
          : json(200, waiting)
      );
      t.core.observeSession(signedIn());
      const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
      const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
      return { t, shown, notices };
    }

    it("ends after three server failures in a row and says why", async () => {
      const { t, shown, notices } = scan(() =>
        json(503, { error: "plugins_unavailable" })
      );
      await t.time.pass(100);
      void t.client.call("plugin.install", { workspace: WS, plugin: "lark" });
      await t.time.pass(16_200, 250);
      expect(notices().notices).toEqual([]);
      expect(shown()).toMatchObject({
        plugins: [{ id: "lark", activity: "scanning" }],
      });

      await t.time.pass(5_000, 250);
      expect(notices().notices).toMatchObject([
        { kind: "scan_failed", plugin: "lark", scan: "failed", reason: "unavailable" },
      ]);
      expect(shown()).toMatchObject({ plugins: [{ id: "lark", activity: "idle" }] });

      await t.time.pass(20_000, 1_000);
      expect(t.api.seen("POST", installPath).length).toBe(4);
    });

    it("ends after three checks the server leaves unanswered", async () => {
      const { t, notices } = scan(() => new Promise(() => {}));
      await t.time.pass(100);
      void t.client.call("plugin.install", { workspace: WS, plugin: "lark" });
      await t.time.pass(115_000, 1_000);
      expect(notices().notices).toMatchObject([
        { kind: "scan_failed", plugin: "lark", scan: "failed" },
      ]);
    });

    it("counts only failures in a row", async () => {
      let checks = 0;
      const { t, shown, notices } = scan(() =>
        (checks += 1) % 3 === 0
          ? json(200, waiting)
          : json(503, { error: "plugins_unavailable" })
      );
      await t.time.pass(100);
      void t.client.call("plugin.install", { workspace: WS, plugin: "lark" });
      await t.time.pass(50_000, 250);
      expect(checks).toBeGreaterThanOrEqual(6);
      expect(notices().notices).toEqual([]);
      expect(shown()).toMatchObject({
        plugins: [{ id: "lark", activity: "scanning" }],
      });
    });

    it("asks through a lost connection and says the code expired at its deadline", async () => {
      const { t, notices } = scan(() => offline());
      await t.time.pass(100);
      void t.client.call("plugin.install", { workspace: WS, plugin: "lark" });
      await t.time.pass(590_000, 5_000);
      expect(notices().notices).toEqual([]);

      await t.time.pass(11_000, 1_000);
      expect(notices().notices).toMatchObject([
        { kind: "scan_failed", plugin: "lark", scan: "expired" },
      ]);
    });
  });

  it("starts a new install when Add is pressed again while one waits on the browser, and stops checking the old one", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    t.api.on("POST", `${catalogPath}/linear/install`, (request) =>
      json(200, {
        plugin: plugin("linear"),
        authorization: {
          state:
            (request.body as { authorization_state?: string }).authorization_state ??
            `attempt-${t.api.seen("POST", `${catalogPath}/linear/install`).length}`,
        },
      })
    );
    t.core.observeSession(signedIn());
    await t.time.pass(100);
    await t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(1_000, 100);
    await t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(2_100, 100);
    const states = t.api
      .seen("POST", `${catalogPath}/linear/install`)
      .map(
        (r) => (r.body as { authorization_state?: string }).authorization_state ?? "new"
      );
    // Two installs, then the checks of the second attempt only.
    expect(states).toEqual(["new", "new", "attempt-2"]);
  });

  it("gives an authorization up after two minutes, and one window says so", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("github")] });
    t.api.on("POST", `${catalogPath}/github/install`, {
      plugin: plugin("github"),
      authorization: { state: "attempt-1" },
    });
    t.core.observeSession(signedIn());
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);
    void t.client.call("plugin.install", {
      workspace: WS,
      plugin: "github",
      origin: "onboarding",
    });
    await t.time.pass(120_500, 1_000);
    const checks = t.api.seen("POST", `${catalogPath}/github/install`).length - 1;
    expect(checks).toBe(16);
    expect(notices().notices).toMatchObject([
      {
        kind: "authorization_timed_out",
        origin: "onboarding",
        workspace: WS,
        plugin: "github",
      },
    ]);
    const id = notices().notices[0]!.id;
    const claims = await Promise.all([
      t.client.call("plugin.notice.claim", { id }),
      t.client.call("plugin.notice.claim", { id }),
    ]);
    expect(claims).toEqual([true, false]);
  });

  it("words a refused install by the server's code, and an unanswered one as timed out after 30 s", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("github"), plugin("linear")] });
    t.api.on(
      "POST",
      `${catalogPath}/github/install`,
      json(412, { error: "missing_oauth_client" })
    );
    t.core.observeSession(signedIn());
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);
    void t.client.call("plugin.install", { workspace: WS, plugin: "github" });
    await t.time.pass(100);
    expect(notices().notices).toMatchObject([
      { kind: "install_failed", reason: "not_configured" },
    ]);

    t.api.hold("POST", `${catalogPath}/linear/install`);
    void t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(30_100, 500);
    expect(notices().notices.at(-1)).toMatchObject({
      kind: "install_timed_out",
      plugin: "linear",
    });
  });

  it("stops an install under way when it is cancelled, without a notice", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("github")] });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);
    t.api.hold("POST", `${catalogPath}/github/install`);
    const install = t.client.call("plugin.install", {
      workspace: WS,
      plugin: "github",
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ plugins: [{ activity: "installing" }] });
    await t.client.call("plugin.cancel", { workspace: WS, plugin: "github" });
    await expect(install).rejects.toMatchObject({ code: "cancelled" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ plugins: [{ activity: "idle" }] });
    expect(notices().notices).toEqual([]);
  });

  it("uninstalls, and reports the server code and status when it could not", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("github", { installed: true })] });
    t.api.on("DELETE", `${catalogPath}/github`, json(500, { error: "storage_failed" }));
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);
    await expect(
      t.client.call("plugin.uninstall", { workspace: WS, plugin: "github" })
    ).rejects.toMatchObject({ code: "storage_failed" });
    await t.time.pass(100);
    expect(notices().notices).toMatchObject([
      { kind: "uninstall_failed", failure: { code: "storage_failed", status: 500 } },
    ]);
    t.api.on("DELETE", `${catalogPath}/github`, plugin("github"));
    await t.client.call("plugin.uninstall", { workspace: WS, plugin: "github" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ installed: [] });
  });

  it("lets an install that never answered go after 30 s, and keeps nothing of its late answer", async () => {
    const t = setup();
    const installPath = `${catalogPath}/linear/install`;
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    const late = Promise.withResolvers<ReturnType<typeof json>>();
    let aborted = false;
    t.api.on("POST", installPath, (_request, signal) => {
      signal.addEventListener("abort", () => (aborted = true));
      return late.promise;
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);
    const answer = t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      plugins: [{ id: "linear", activity: "installing" }],
    });
    await t.time.pass(30_000, 500);
    await expect(answer).resolves.toEqual({});
    expect(aborted).toBe(true);
    expect(notices().notices).toMatchObject([
      { kind: "install_timed_out", plugin: "linear" },
    ]);
    expect(shown()).toMatchObject({ plugins: [{ id: "linear", activity: "idle" }] });

    late.resolve(
      json(200, { plugin: plugin("linear", { installed: true }), authorization: null })
    );
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      installed: [],
      plugins: [{ id: "linear", installed: false, activity: "idle" }],
    });

    // Added again, and answered: it is installed.
    t.api.on("POST", installPath, {
      plugin: plugin("linear", { installed: true }),
      authorization: null,
    });
    const retry = t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(100);
    await expect(retry).resolves.toEqual({});
    expect(shown()).toMatchObject({ installed: ["linear"] });
  });

  it("stops an install under way when another account signs in, and says nothing of it", async () => {
    const t = setup();
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    let aborted = false;
    t.api.on(
      "POST",
      `${catalogPath}/linear/install`,
      (_request, signal) =>
        new Promise(() => {
          signal.addEventListener("abort", () => (aborted = true));
        })
    );
    t.core.observeSession(signedIn());
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);
    const outcome = t.client
      .call("plugin.install", { workspace: WS, plugin: "linear" })
      .then(
        (answer) => ({ answer }),
        (error: { code?: string }) => ({ error: error.code })
      );
    await t.time.pass(100);
    t.core.observeSession(signedIn("someone-else"));
    await t.time.pass(100);
    expect(aborted).toBe(true);
    expect(await outcome).toEqual({ error: "cancelled" });
    expect(notices().notices).toEqual([]);
  });

  it("stops checking a rejected authorization even on focus", async () => {
    const t = setup();
    const path = `${catalogPath}/linear/install`;
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    t.api.on("POST", path, (request) =>
      (request.body as { verify_only?: boolean }).verify_only
        ? json(403, { error: "plugin_forbidden" })
        : json(200, { plugin: plugin("linear"), authorization: { state: "attempt" } })
    );
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);
    void t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(3_000, 250);
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(15_000, 250);
    expect(t.api.seen("POST", path)).toHaveLength(2);
    expect(shown()).toMatchObject({ plugins: [{ id: "linear", activity: "idle" }] });
  });

  it("checks an authorization at once when a window gets the focus back", async () => {
    const t = setup();
    const installPath = `${catalogPath}/linear/install`;
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    t.api.on("POST", installPath, {
      plugin: plugin("linear"),
      authorization: { state: "attempt-1", authorizationUrl: "https://linear.test/a" },
    });
    t.core.observeSession(signedIn());
    await t.time.pass(100);
    const answer = t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(100);
    await answer;
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(100);
    // Well before the 2 s check.
    expect(t.api.seen("POST", installPath).map((r) => r.body)).toEqual([
      { contract: "unified_v1" },
      { contract: "unified_v1", authorization_state: "attempt-1", verify_only: true },
    ]);
  });

  it("lets an authorization go when a check finds it unfinished, and checks nothing more", async () => {
    const t = setup();
    const installPath = `${catalogPath}/linear/install`;
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    t.api.on("POST", installPath, (request) =>
      json(
        200,
        (request.body as { verify_only?: boolean }).verify_only
          ? // The person closed the page: the attempt is over, nothing was connected.
            { plugin: plugin("linear"), authorization: null }
          : {
              plugin: plugin("linear"),
              authorization: {
                state: "attempt-1",
                authorizationUrl: "https://linear.test/a",
              },
            }
      )
    );
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);
    const answer = t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(100);
    await answer;
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(100);
    expect(t.api.seen("POST", installPath)).toHaveLength(2);
    expect(shown()).toMatchObject({
      installed: [],
      plugins: [{ id: "linear", installed: false, activity: "idle" }],
    });
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(4_100, 250);
    expect(t.api.seen("POST", installPath)).toHaveLength(2);
  });

  it("checks the same attempt again after a check that failed", async () => {
    const t = setup();
    const installPath = `${catalogPath}/linear/install`;
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    const answers = [
      json(200, {
        plugin: plugin("linear"),
        authorization: {
          state: "attempt-1",
          authorizationUrl: "https://linear.test/a",
        },
      }),
      offline("provider unavailable"),
      json(200, { plugin: plugin("linear", { installed: true }), authorization: null }),
    ];
    t.api.on("POST", installPath, () => answers.shift()!);
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);
    const answer = t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(100);
    await answer;
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(100);
    expect(t.api.seen("POST", installPath)).toHaveLength(2);
    expect(shown()).toMatchObject({
      plugins: [{ id: "linear", activity: "authorizing" }],
    });
    await t.time.pass(2_100, 250);
    const checks = t.api.seen("POST", installPath);
    expect(checks).toHaveLength(3);
    expect(checks[2]!.body).toMatchObject({ authorization_state: "attempt-1" });
    expect(shown()).toMatchObject({
      installed: ["linear"],
      plugins: [{ id: "linear", activity: "idle" }],
    });
  });

  it("has one window open the next attempt a check finds, and checks that one", async () => {
    const t = setup();
    const installPath = `${catalogPath}/google/install`;
    t.api.on("GET", catalogPath, { data: [plugin("google")] });
    const attempt = (state: string) => ({
      plugin: plugin("google"),
      authorization: { state, authorizationUrl: `https://google.test/${state}` },
    });
    t.api.on("POST", installPath, (request) => {
      const state = (request.body as { authorization_state?: string })
        .authorization_state;
      if (!state) return json(200, attempt("gmail"));
      // Gmail is done; the server starts Calendar's.
      if (state === "gmail") return json(200, attempt("calendar"));
      return json(200, {
        plugin: plugin("google", { installed: true }),
        authorization: null,
      });
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);
    const answer = t.client.call("plugin.install", { workspace: WS, plugin: "google" });
    await t.time.pass(100);
    await expect(answer).resolves.toEqual({
      authorizationUrl: "https://google.test/gmail",
      authorizationState: "gmail",
    });
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(100);
    expect(notices().notices).toMatchObject([
      { kind: "authorize", plugin: "google", url: "https://google.test/calendar" },
    ]);
    expect(shown()).toMatchObject({
      plugins: [{ id: "google", activity: "authorizing" }],
    });
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(100);
    expect(t.api.seen("POST", installPath).at(-1)!.body).toMatchObject({
      authorization_state: "calendar",
      verify_only: true,
    });
    expect(shown()).toMatchObject({ installed: ["google"] });
  });

  it("lets a check still under way at the deadline go, and keeps nothing of its late answer", async () => {
    const t = setup();
    const installPath = `${catalogPath}/linear/install`;
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    const lateCheck = Promise.withResolvers<ReturnType<typeof json>>();
    let asked = 0;
    t.api.on("POST", installPath, () => {
      asked += 1;
      if (asked === 1)
        return json(200, {
          plugin: plugin("linear"),
          authorization: { state: "attempt-1" },
        });
      // The first check hangs; so does each after it.
      return asked === 2 ? lateCheck.promise : new Promise(() => {});
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);
    void t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(2_100, 100);
    expect(shown()).toMatchObject({
      plugins: [{ id: "linear", activity: "verifying" }],
    });
    await t.time.pass(118_500, 1_000);
    expect(notices().notices).toMatchObject([
      { kind: "authorization_timed_out", plugin: "linear" },
    ]);
    expect(shown()).toMatchObject({ plugins: [{ id: "linear", activity: "idle" }] });

    // Added again while the first check's answer comes in late.
    const next = Promise.withResolvers<ReturnType<typeof json>>();
    t.api.on("POST", installPath, () => next.promise);
    void t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(100);
    lateCheck.resolve(
      json(200, { plugin: plugin("linear", { installed: true }), authorization: null })
    );
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      installed: [],
      plugins: [{ id: "linear", installed: false, activity: "installing" }],
    });
    next.resolve(json(200, { plugin: plugin("linear"), authorization: null }));
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      installed: [],
      plugins: [{ id: "linear", activity: "idle" }],
    });
  });

  it("keeps checking an authorization while no page shows the catalog", async () => {
    const t = setup();
    const installPath = `${catalogPath}/linear/install`;
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    let authorized = false;
    t.api.on("POST", installPath, () =>
      json(
        200,
        authorized
          ? { plugin: plugin("linear", { installed: true }), authorization: null }
          : {
              plugin: plugin("linear"),
              authorization: {
                state: "attempt-1",
                authorizationUrl: "https://linear.test/a",
              },
            }
      )
    );
    t.core.observeSession(signedIn());
    const page = { topic: "plugins", workspace: WS };
    const stop = t.client.subscribe(
      page,
      () => undefined,
      () => undefined
    );
    await t.time.pass(100);
    const answer = t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(100);
    await answer;
    stop();
    await t.time.pass(5_100, 250);
    expect(t.api.seen("POST", installPath)).toHaveLength(3);
    authorized = true;
    await t.time.pass(5_100, 250);
    expect(t.api.seen("POST", installPath)).toHaveLength(4);

    // Shown again with the server out of reach: what the check found is kept.
    t.api.on("GET", catalogPath, offline());
    const shown = t.watch<PluginsValue>(page);
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      installed: ["linear"],
      plugins: [{ id: "linear", activity: "idle" }],
    });
  });

  it("words a 503 '…_unavailable' as unavailable, and a code with no wording of its own as general", async () => {
    const t = setup();
    const installPath = `${catalogPath}/linear/install`;
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    t.api.on("POST", installPath, json(503, { error: "upstream_unavailable" }));
    t.core.observeSession(signedIn());
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);
    void t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(100);
    t.api.on("POST", installPath, json(500, { error: "internal_error" }));
    void t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(100);
    expect(notices().notices).toMatchObject([
      { kind: "install_failed", reason: "unavailable" },
      { kind: "install_failed", reason: "generic" },
    ]);
  });
});

describe("a server from before the one install", () => {
  it("finishes its authorize step as part of the one install", async () => {
    const t = setup();
    const installed = plugin("linear", { installed: true });
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    t.api.on("POST", `${catalogPath}/linear/install`, installed);
    t.api.on("POST", `${catalogPath}/linear/authorize`, {
      state: "legacy-state",
      authorizationUrl: "https://linear.test/authorize?state=legacy-state",
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);
    await expect(
      t.client.call("plugin.install", { workspace: WS, plugin: "linear" })
    ).resolves.toEqual({
      authorizationUrl: "https://linear.test/authorize?state=legacy-state",
      authorizationState: "legacy-state",
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      plugins: [{ id: "linear", installed: false, activity: "authorizing" }],
    });
  });

  it("rolls its install back when a check would start another authorization", async () => {
    const t = setup();
    const installed = plugin("linear", { installed: true });
    t.api.on("GET", catalogPath, { data: [plugin("linear")] });
    t.api.on("POST", `${catalogPath}/linear/install`, installed);
    t.api.on("POST", `${catalogPath}/linear/authorize`, { state: "replacement" });
    t.api.on("DELETE", `${catalogPath}/linear`, plugin("linear"));
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    await t.time.pass(100);
    await t.client.call("plugin.install", { workspace: WS, plugin: "linear" });
    await t.time.pass(2_100, 100);
    expect(t.api.seen("DELETE", `${catalogPath}/linear`)).toHaveLength(1);
    expect(shown()).toMatchObject({
      plugins: [{ id: "linear", installed: false, activity: "idle" }],
    });
  });
});

describe("the onboarding's apps", () => {
  it("waits for the workspace, saying when the network is gone, then lists the integrations most people connect first", async () => {
    const t = setup();
    let ready = false;
    let reachable = false;
    t.api.on("POST", "/v1/comma/me/bootstrap", () =>
      !reachable
        ? offline()
        : json(
            200,
            ready
              ? { status: "ready", workspace }
              : { status: "provisioning", retry_after_seconds: 30, workspace }
          )
    );
    t.api.on("GET", catalogPath, {
      data: [
        plugin("zendesk"),
        plugin("github"),
        plugin("figma", { category: "Design" }),
        plugin("google"),
        plugin("locked", { locked: true }),
      ],
    });
    t.core.observeSession(signedIn());
    const apps = t.watch<OnboardingPluginList>({ topic: "onboardingApps" });
    await t.time.pass(100);
    expect(apps()).toEqual({ status: "preparing", unreachable: true });

    reachable = true;
    await t.time.pass(10_000, 500);
    expect(apps()).toEqual({ status: "preparing" });
    // retry_after is clamped to 10 s.
    ready = true;
    await t.time.pass(10_000, 500);
    expect(t.api.seen("POST", "/v1/comma/me/bootstrap")).toHaveLength(3);
    expect(apps()).toMatchObject({
      status: "ready",
      rows: [{ id: "google" }, { id: "github" }, { id: "zendesk" }],
    });
  });

  it("gives an app connected by a scan its code while the member confirms", async () => {
    const t = setup();
    t.api.on("POST", "/v1/comma/me/bootstrap", () =>
      json(200, { status: "ready", workspace })
    );
    t.api.on("GET", catalogPath, { data: [plugin("lark"), plugin("github")] });
    t.api.on("POST", `${catalogPath}/lark/install`, () =>
      json(200, {
        plugin: plugin("lark"),
        authorization: null,
        registration: {
          state: "waiting",
          url: "https://open.larksuite.com/page/cli?user_code=ABCD",
          intervalS: 5,
          expiresInS: 600,
          token: "sealed",
        },
      })
    );
    t.core.observeSession(signedIn());
    const apps = t.watch<OnboardingPluginList>({ topic: "onboardingApps" });
    await t.time.pass(100);
    expect(apps()).toMatchObject({
      status: "ready",
      rows: [{ id: "github" }, { id: "lark" }],
    });

    const answer = t.client.call("plugin.install", {
      workspace: WS,
      plugin: "lark",
      origin: "onboarding",
    });
    await t.time.pass(100);
    await expect(answer).resolves.toEqual({});
    expect(apps()).toMatchObject({
      rows: [
        { id: "github", connection: "idle" },
        {
          id: "lark",
          connection: "connecting",
          scan: { url: "https://open.larksuite.com/page/cli?user_code=ABCD" },
        },
      ],
    });
  });
});

const source = (state: string) => ({
  connectionId: "c-1",
  toolkit: "gmail",
  kind: "composio",
  state,
  candidates: [{ id: "acct-1" }],
});

describe("a plugin's personal sources", () => {
  it("confirms an account, and reads the connections again once it is confirmed", async () => {
    const t = setup();
    const sourcesPath = `${catalogPath}/google/personal-sources`;
    let confirmed = false;
    t.api.on("GET", sourcesPath, () =>
      json(200, {
        pluginId: "google",
        sources: [source(confirmed ? "ready" : "needs_confirmation")],
      })
    );
    t.api.on("POST", `${sourcesPath}/prepare`, {
      state: "confirm-1",
      toolkit: "gmail",
      connectionId: "c-1",
      identity: "me@example.test",
    });
    t.api.on("POST", `${sourcesPath}/confirm`, () => {
      confirmed = true;
      return json(200, { state: "ready", toolkit: "gmail", connectionId: "c-1" });
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginSourcesValue>({
      topic: "pluginSources",
      workspace: WS,
      plugin: "google",
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      sources: [{ state: "needs_confirmation" }],
      confirmation: null,
    });
    await t.client.call("plugin.sources.prepare", {
      workspace: WS,
      plugin: "google",
      toolkit: "gmail",
      account: "acct-1",
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      confirmation: { identity: "me@example.test" },
      pending: null,
    });
    await t.client.call("plugin.sources.confirm", { workspace: WS, plugin: "google" });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      sources: [{ state: "ready" }],
      confirmation: null,
      pending: null,
      error: null,
    });
  });
});

describe("a plugin's tool groups", () => {
  it("reads them, turns one off, and keeps them when a change fails", async () => {
    const t = setup();
    const groupsPath = `${catalogPath}/posthog/tool-groups`;
    let flags = true;
    const answer = () =>
      json(200, {
        pluginId: "posthog",
        groups: [
          { id: "insights", name: "Insights", enabled: true },
          { id: "flags", name: "Feature flags", enabled: flags },
        ],
      });
    t.api.on("GET", groupsPath, answer);
    t.api.on("PUT", `${groupsPath}/flags`, (request) => {
      flags = (request.body as { enabled: boolean }).enabled;
      return answer();
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginToolGroupsValue>({
      topic: "pluginToolGroups",
      workspace: WS,
      plugin: "posthog",
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      groups: [
        { id: "insights", enabled: true },
        { id: "flags", enabled: true },
      ],
      error: null,
      pending: null,
    });

    await t.client.call("plugin.toolGroup.set", {
      workspace: WS,
      plugin: "posthog",
      group: "flags",
      enabled: false,
    });
    await t.time.pass(100);
    expect(t.api.seen("PUT", `${groupsPath}/flags`).at(-1)?.body).toEqual({
      enabled: false,
    });
    expect(shown()).toMatchObject({
      groups: [
        { id: "insights", enabled: true },
        { id: "flags", enabled: false },
      ],
      pending: null,
    });

    const reads = t.api.seen("GET", groupsPath).length;
    t.api.on(
      "PUT",
      `${groupsPath}/insights`,
      json(503, { error: "plugins_unavailable" })
    );
    await expect(
      t.client.call("plugin.toolGroup.set", {
        workspace: WS,
        plugin: "posthog",
        group: "insights",
        enabled: false,
      })
    ).rejects.toMatchObject({ status: 503 });
    // The change may have been made all the same, so the groups are read again.
    await t.time.pass(100);
    expect(t.api.seen("GET", groupsPath)).toHaveLength(reads + 1);
    expect(shown()).toMatchObject({
      groups: [
        { id: "insights", enabled: true },
        { id: "flags", enabled: false },
      ],
      pending: null,
    });
  });

  it("drops the answer to a read that a change overtook", async () => {
    const t = setup();
    const groupsPath = `${catalogPath}/posthog/tool-groups`;
    let flags = true;
    const answer = () =>
      json(200, {
        pluginId: "posthog",
        groups: [{ id: "flags", name: "Feature flags", enabled: flags }],
      });
    t.api.on("GET", groupsPath, answer);
    t.api.on("PUT", `${groupsPath}/flags`, (request) => {
      flags = (request.body as { enabled: boolean }).enabled;
      return answer();
    });
    // The server answers the read while flags are on; its answer arrives after the change.
    const releaseRead = t.api.holdBody("GET", groupsPath);
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginToolGroupsValue>({
      topic: "pluginToolGroups",
      workspace: WS,
      plugin: "posthog",
    });
    await t.time.pass(100);
    expect(t.api.seen("GET", groupsPath)).toHaveLength(1);

    await t.client.call("plugin.toolGroup.set", {
      workspace: WS,
      plugin: "posthog",
      group: "flags",
      enabled: false,
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({ groups: [{ id: "flags", enabled: false }] });

    releaseRead();
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      groups: [{ id: "flags", enabled: false }],
      pending: null,
    });
  });
});

describe("a plugin's still.fail stations", () => {
  it("lists them, disconnects one and keeps the list when a disconnect fails", async () => {
    const t = setup();
    const stationsPath = `${catalogPath}/stillfail/stillfail-stations`;
    let stations = [
      {
        id: "dev_a",
        name: "Acme · desk",
        connected: true,
        // The server sends epoch milliseconds.
        connected_at: Date.UTC(2026, 10, 8, 10) as number | null,
        task_models: { claude: ["claude-opus-5-5"], codex: [] },
      },
      { id: "dev_b", name: null, connected: false, connected_at: null },
      {
        id: "dev_c",
        name: "Old name · mini",
        connected: false,
        connected_at: Date.UTC(2026, 10, 7, 22) as number | null,
        task_models: { claude: ["claude-opus-5-5"], agy: ["gemini-4-neon"] },
        // What the station says of its workspace now wins over the name it connected with.
        workspace: {
          name: "Labs",
          emoji: "🦊",
          station: "mini",
          station_count: 3,
          stations: [
            { id: "st_mini", name: "mini" },
            { id: "st_build", name: "build" },
          ],
        },
      },
    ];
    t.api.on("GET", stationsPath, () => json(200, { stations }));
    t.api.on("DELETE", `${stationsPath}/dev_b`, () => {
      stations = stations.filter((s) => s.id !== "dev_b");
      return json(200, { stations });
    });
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginStationsValue>({
      topic: "pluginStations",
      workspace: WS,
      plugin: "stillfail",
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      stations: [
        {
          id: "dev_a",
          name: "Acme · desk",
          connected: true,
          connectedAt: "2026-11-08T10:00:00.000Z",
          // A station from before it said its workspace: read from the name it connected with.
          workspace: "Acme",
          station: "desk",
          emoji: null,
          stationCount: null,
          taskModels: { claude: ["claude-opus-5-5"], codex: [] },
        },
        {
          id: "dev_b",
          name: null,
          connected: false,
          connectedAt: null,
          workspace: null,
          station: null,
        },
        {
          id: "dev_c",
          workspace: "Labs",
          emoji: "🦊",
          station: "mini",
          stationCount: 3,
          stations: [
            { id: "st_mini", name: "mini" },
            { id: "st_build", name: "build" },
          ],
          taskModels: { claude: ["claude-opus-5-5"], agy: ["gemini-4-neon"] },
        },
      ],
      error: null,
      pending: null,
    });

    await t.client.call("plugin.station.disconnect", {
      workspace: WS,
      plugin: "stillfail",
      station: "dev_b",
    });
    await t.time.pass(100);
    expect(shown()).toMatchObject({
      stations: [{ id: "dev_a" }, { id: "dev_c" }],
      pending: null,
    });

    const reads = t.api.seen("GET", stationsPath).length;
    t.api.on(
      "DELETE",
      `${stationsPath}/dev_a`,
      json(503, { error: "plugins_unavailable" })
    );
    await expect(
      t.client.call("plugin.station.disconnect", {
        workspace: WS,
        plugin: "stillfail",
        station: "dev_a",
      })
    ).rejects.toMatchObject({ status: 503 });
    // It may have gone all the same, so the stations are read again.
    await t.time.pass(100);
    expect(t.api.seen("GET", stationsPath)).toHaveLength(reads + 1);
    expect(shown()).toMatchObject({
      stations: [{ id: "dev_a" }, { id: "dev_c" }],
      pending: null,
    });
  });

  it("follows pending still.fail stations until connected, stops polling, and refreshes on focus check", async () => {
    const t = setup();
    const stationsPath = `${catalogPath}/stillfail/stillfail-stations`;
    let stations: Record<string, unknown>[] = [
      { id: "dev_wait", name: null, connected: false, connected_at: null },
    ];
    t.api.on("GET", stationsPath, () => json(200, { stations }));
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginStationsValue>({
      topic: "pluginStations",
      workspace: WS,
      plugin: "stillfail",
    });

    await t.time.pass(100);
    expect(shown().stations).toEqual([
      expect.objectContaining({
        id: "dev_wait",
        connected: false,
        connectedAt: null,
      }),
    ]);

    // Still pending after 2s: core checks again.
    const beforePoll = t.api.seen("GET", stationsPath).length;
    await t.time.pass(2_000, 100);
    expect(t.api.seen("GET", stationsPath).length).toBeGreaterThan(beforePoll);
    expect(shown().stations?.[0]?.connectedAt).toBeNull();

    // Once the station connects, the page updates automatically and polling stops.
    stations = [
      {
        id: "dev_wait",
        name: "AFK · studio",
        connected: true,
        connected_at: Date.UTC(2026, 10, 28, 8),
        workspace: { name: "AFK", emoji: "🚀", station: "studio", station_count: 2 },
      },
    ];
    await t.time.pass(2_000, 100);
    expect(shown().stations?.[0]).toMatchObject({
      id: "dev_wait",
      connected: true,
      connectedAt: "2026-11-28T08:00:00.000Z",
      workspace: "AFK",
      emoji: "🚀",
      station: "studio",
      stationCount: 2,
    });

    const settledReads = t.api.seen("GET", stationsPath).length;
    await t.time.pass(60_000, 1_000);
    expect(t.api.seen("GET", stationsPath)).toHaveLength(settledReads);

    // Returning focus (plugin.authorization.check) refreshes the shown pluginStations topic once.
    stations = [
      {
        id: "dev_wait",
        name: "AFK · studio",
        connected: false,
        connected_at: Date.UTC(2026, 10, 28, 8),
        workspace: { name: "AFK", emoji: "🚀", station: "studio", station_count: 2 },
      },
    ];
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(100);
    expect(t.api.seen("GET", stationsPath)).toHaveLength(settledReads + 1);
    expect(shown().stations?.[0]?.connected).toBe(false);
  });

  it("stops polling a pending still.fail station after the 10-minute connect window", async () => {
    const t = setup();
    const stationsPath = `${catalogPath}/stillfail/stillfail-stations`;
    t.api.on("GET", stationsPath, () =>
      json(200, {
        stations: [
          { id: "dev_wait", name: null, connected: false, connected_at: null },
        ],
      })
    );
    t.core.observeSession(signedIn());
    const shown = t.watch<PluginStationsValue>({
      topic: "pluginStations",
      workspace: WS,
      plugin: "stillfail",
    });

    await t.time.pass(100);
    expect(shown().stations?.[0]?.connectedAt).toBeNull();

    // Advance past the 10-minute polling window (600_000 ms).
    await t.time.pass(602_000, 2_000);
    const readsAtCap = t.api.seen("GET", stationsPath).length;
    expect(readsAtCap).toBeGreaterThan(1);

    // No further polling requests are sent once the 10-minute cap expires.
    await t.time.pass(60_000, 2_000);
    expect(t.api.seen("GET", stationsPath)).toHaveLength(readsAtCap);
  });
});

describe("oauth_code_paste plugins (Google Colab)", () => {
  it("runs two-step oauth_code install, refreshes PKCE on retry, forwards mode, and parses personal_sources metadata", async () => {
    const t = setup();
    const colab = plugin("google-colab", {
      name: "Google Colab",
      brand: "google-colab",
      category: "Compute",
    });
    const installPath = `${catalogPath}/google-colab/install`;
    const sourcesPath = `${catalogPath}/google-colab/personal-sources`;
    let installed = false;
    t.api.on("GET", catalogPath, () => json(200, { data: [{ ...colab, installed }] }));
    t.api.on("POST", installPath, (request) => {
      const body = request.body as {
        attempt_id?: string;
        config_values?: Record<string, string>;
        mode?: string;
      };
      if (body.mode === "add_account") {
        return json(409, { error: "single_account_limit_reached" });
      }
      if (!body.config_values) {
        return json(200, {
          plugin: colab,
          authorization: null,
          configuration: {
            key: "GOOGLE_COLAB_AUTH_CODE",
            label: "Authorization code",
            helpUrl: "https://accounts.google.com/o/oauth2/v2/auth?state=s1",
            format: "oauth_code",
            attemptId: "colab_att_1",
          },
        });
      }
      if (body.attempt_id === "colab_att_1") {
        return json(200, {
          plugin: colab,
          authorization: null,
          configuration: {
            key: "GOOGLE_COLAB_AUTH_CODE",
            label: "Authorization code",
            helpUrl: "https://accounts.google.com/o/oauth2/v2/auth?state=s2",
            format: "oauth_code",
            attemptId: "colab_att_2",
            error: "Authorization expired. Sign in again to get a new code.",
          },
        });
      }
      installed = true;
      return json(200, {
        plugin: { ...colab, installed: true },
        authorization: null,
      });
    });
    t.api.on("GET", sourcesPath, () =>
      json(200, {
        pluginId: "google-colab",
        sources: [
          {
            bindingId: "colab_acc_1",
            connectionId: "google-colab-oauth",
            toolkit: "google-colab",
            kind: "oauth_code_paste",
            state: "ready",
            selectedAccountId: "alice@gmail.com",
            candidates: [],
            metadata: {
              ccuBalance: 2400.5,
              consumptionRateHourly: 1.96,
              activeVmCount: 1,
            },
          },
        ],
      })
    );

    t.core.observeSession(signedIn());
    const shown = t.watch<PluginsValue>({ topic: "plugins", workspace: WS });
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);

    // Step 1: start install -> emits configure notice with operation: "install"
    await t.client.call("plugin.install", { workspace: WS, plugin: "google-colab" });
    await t.time.pass(100);
    expect(notices().notices).toMatchObject([
      {
        kind: "configure",
        configuration: {
          workspace: WS,
          plugin: { id: "google-colab" },
          operation: "install",
          setup: {
            key: "GOOGLE_COLAB_AUTH_CODE",
            format: "oauth_code",
            attemptId: "colab_att_1",
          },
        },
      },
    ]);

    // Step 2 (expired attempt) -> emits fresh PKCE configure notice with error
    await t.client.call("plugin.install", {
      workspace: WS,
      plugin: "google-colab",
      attemptId: "colab_att_1",
      configValues: { GOOGLE_COLAB_AUTH_CODE: "expired-code" },
    });
    await t.time.pass(100);
    expect(notices().notices.at(-1)).toMatchObject({
      kind: "configure",
      configuration: {
        operation: "install",
        setup: {
          attemptId: "colab_att_2",
          helpUrl: "https://accounts.google.com/o/oauth2/v2/auth?state=s2",
          error: "Authorization expired. Sign in again to get a new code.",
        },
      },
    });

    // Step 2 (fresh attempt) -> completes install
    await expect(
      t.client.call("plugin.install", {
        workspace: WS,
        plugin: "google-colab",
        attemptId: "colab_att_2",
        configValues: {
          GOOGLE_COLAB_AUTH_CODE: "https://localhost/?code=valid-code&state=s2",
        },
      })
    ).resolves.toEqual({});
    await t.time.pass(100);
    expect(shown()).toMatchObject({ status: "ready", installed: ["google-colab"] });
    expect(t.api.seen("POST", installPath).at(-1)?.body).toEqual({
      contract: "unified_v1",
      attempt_id: "colab_att_2",
      config_values: {
        GOOGLE_COLAB_AUTH_CODE: "https://localhost/?code=valid-code&state=s2",
      },
    });

    // mode: "add_account" is forwarded in POST .../install
    await t.client.call("plugin.install", {
      workspace: WS,
      plugin: "google-colab",
      mode: "add_account",
    });
    await t.time.pass(100);
    expect(t.api.seen("POST", installPath).at(-1)?.body).toEqual({
      contract: "unified_v1",
      mode: "add_account",
    });

    // personal_sources parses oauth_code_paste, bindingId, and metadata
    const sources = t.watch<PluginSourcesValue>({
      topic: "pluginSources",
      workspace: WS,
      plugin: "google-colab",
    });
    await t.time.pass(100);
    expect(sources().sources).toEqual([
      {
        bindingId: "colab_acc_1",
        connectionId: "google-colab-oauth",
        toolkit: "google-colab",
        kind: "oauth_code_paste",
        state: "ready",
        selectedAccountId: "alice@gmail.com",
        candidates: [],
        metadata: {
          ccuBalance: 2400.5,
          consumptionRateHourly: 1.96,
          activeVmCount: 1,
        },
      },
    ]);
  });

  it("runs two-step oauth_code reauthorize forwarding connection_id, binding_id, attempt_id, and config_values", async () => {
    const t = setup();
    const colab = plugin("google-colab", {
      name: "Google Colab",
      brand: "google-colab",
      category: "Compute",
      installed: true,
    });
    const reauthPath = `${catalogPath}/google-colab/reauthorize`;
    const sourcesPath = `${catalogPath}/google-colab/personal-sources`;
    let sourceState: "needs_reauthorization" | "ready" = "needs_reauthorization";
    t.api.on("GET", catalogPath, () => json(200, { data: [colab] }));
    t.api.on("GET", sourcesPath, () =>
      json(200, {
        pluginId: "google-colab",
        sources: [
          {
            bindingId: "colab_acc_1",
            connectionId: "google-colab-oauth",
            toolkit: "google-colab",
            kind: "oauth_code_paste",
            state: sourceState,
            selectedAccountId: "alice@gmail.com",
            candidates: [],
            metadata: { ccuBalance: null, activeVmCount: 0 },
          },
        ],
      })
    );
    t.api.on("POST", reauthPath, (request) => {
      const body = request.body as {
        config_values?: Record<string, string>;
        attempt_id?: string;
      };
      if (!body.config_values) {
        return json(200, {
          plugin: colab,
          authorization: null,
          configuration: {
            key: "GOOGLE_COLAB_AUTH_CODE",
            label: "Authorization code",
            helpUrl:
              "https://accounts.google.com/o/oauth2/v2/auth?login_hint=alice%40gmail.com",
            format: "oauth_code",
            attemptId: "colab_reauth_1",
          },
        });
      }
      sourceState = "ready";
      return json(200, { plugin: colab, authorization: null });
    });

    t.core.observeSession(signedIn());
    const sources = t.watch<PluginSourcesValue>({
      topic: "pluginSources",
      workspace: WS,
      plugin: "google-colab",
    });
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);
    expect(sources().sources?.[0]?.state).toBe("needs_reauthorization");

    // Step 1: start reauthorize with connection + bindingId
    await t.client.call("plugin.reauthorize", {
      workspace: WS,
      plugin: "google-colab",
      connection: "google-colab-oauth",
      bindingId: "colab_acc_1",
    });
    await t.time.pass(100);
    expect(t.api.seen("POST", reauthPath)[0]?.body).toEqual({
      connection_id: "google-colab-oauth",
      binding_id: "colab_acc_1",
    });
    expect(notices().notices.at(-1)).toMatchObject({
      kind: "configure",
      configuration: {
        workspace: WS,
        plugin: { id: "google-colab" },
        operation: "reauthorize",
        connectionId: "google-colab-oauth",
        bindingId: "colab_acc_1",
        setup: {
          format: "oauth_code",
          attemptId: "colab_reauth_1",
        },
      },
    });

    // Step 2: submit code -> completes reauthorize and refreshes personal_sources
    await expect(
      t.client.call("plugin.reauthorize", {
        workspace: WS,
        plugin: "google-colab",
        connection: "google-colab-oauth",
        bindingId: "colab_acc_1",
        attemptId: "colab_reauth_1",
        configValues: { GOOGLE_COLAB_AUTH_CODE: "reauth-code-123" },
      })
    ).resolves.toEqual({});
    await t.time.pass(100);
    expect(t.api.seen("POST", reauthPath).at(-1)?.body).toEqual({
      connection_id: "google-colab-oauth",
      binding_id: "colab_acc_1",
      attempt_id: "colab_reauth_1",
      config_values: { GOOGLE_COLAB_AUTH_CODE: "reauth-code-123" },
    });
    expect(sources().sources?.[0]?.state).toBe("ready");
  });

  it("emits a reauthorized notice when verified reconnection completes, and not when abandoned", async () => {
    const t = setup();
    const google = plugin("google", { installed: true });
    const reauthPath = `${catalogPath}/google/reauthorize`;
    const sourcesPath = `${catalogPath}/google/personal-sources`;
    let phase: "pending" | "reauthorized" | "abandoned" = "pending";
    t.api.on("GET", catalogPath, { data: [google] });
    t.api.on("GET", sourcesPath, () =>
      json(200, {
        pluginId: "google",
        sources: [
          {
            connectionId: "gmail-composio",
            toolkit: "gmail",
            kind: "composio",
            state: "ready",
            selectedAccountId: "ca_new",
            accountLabels: ["lin@example.com"],
            candidates: [],
          },
        ],
      })
    );
    t.api.on("POST", reauthPath, (request) => {
      const body = request.body as { verify_only?: boolean };
      if (!body.verify_only) {
        return json(200, {
          plugin: google,
          authorization: {
            state: "reauth-1",
            authorizationUrl: "https://connect.composio.dev/gmail",
          },
        });
      }
      if (phase === "reauthorized") {
        return json(200, { plugin: google, authorization: null, reauthorized: true });
      }
      if (phase === "abandoned") {
        return json(200, { plugin: google, authorization: null });
      }
      return json(200, { plugin: google, authorization: { state: "reauth-1" } });
    });

    t.core.observeSession(signedIn());
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    const sources = t.watch<PluginSourcesValue>({
      topic: "pluginSources",
      workspace: WS,
      plugin: "google",
    });
    await t.time.pass(100);

    await expect(
      t.client.call("plugin.reauthorize", {
        workspace: WS,
        plugin: "google",
        connection: "gmail-composio",
      })
    ).resolves.toEqual({
      authorizationUrl: "https://connect.composio.dev/gmail",
      authorizationState: "reauth-1",
    });

    phase = "reauthorized";
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(100);
    expect(notices().notices).toMatchObject([
      {
        kind: "reauthorized",
        plugin: "google",
        workspace: WS,
        connection: "gmail-composio",
      },
    ]);
    expect(sources().sources?.[0]?.accountLabels).toEqual(["lin@example.com"]);
  });

  it("decodes multi-account personal sources, forwards add/repair modes, and removes one account", async () => {
    const t = setup();
    const google = plugin("google", { installed: true });
    const reauthPath = `${catalogPath}/google/reauthorize`;
    const sourcesPath = `${catalogPath}/google/personal-sources`;
    const removePath = `${catalogPath}/google/personal-sources/accounts/ca_personal`;
    let accounts = [
      { id: "ca_work", label: "work@example.com", state: "ready" as const },
      { id: "ca_personal", label: "personal@example.com", state: "ready" as const },
    ];
    const reauthBodies: unknown[] = [];
    const removePaths: string[] = [];
    t.api.on("GET", catalogPath, { data: [google] });
    t.api.on("GET", sourcesPath, () =>
      json(200, {
        pluginId: "google",
        sources: [
          {
            connectionId: "gmail-composio",
            toolkit: "gmail",
            kind: "composio",
            state: "ready",
            selectedAccountId: accounts[0]?.id ?? null,
            accountLabels: accounts.map((a) => a.label),
            accounts,
            candidates: [],
          },
        ],
      })
    );
    t.api.on("POST", reauthPath, (request) => {
      reauthBodies.push(request.body);
      return json(200, {
        plugin: google,
        authorization: {
          state: "reauth-multi",
          authorizationUrl: "https://connect.composio.dev/gmail",
        },
      });
    });
    t.api.on("DELETE", removePath, (request) => {
      removePaths.push(request.path);
      accounts = accounts.filter((a) => a.id !== "ca_personal");
      return json(200, {
        removed: true,
        toolkit: "gmail",
        accountId: "ca_personal",
        remoteDeleted: true,
      });
    });

    t.core.observeSession(signedIn());
    const sources = t.watch<PluginSourcesValue>({
      topic: "pluginSources",
      workspace: WS,
      plugin: "google",
    });
    await t.time.pass(100);
    expect(sources().sources?.[0]?.accounts).toEqual([
      { id: "ca_work", label: "work@example.com", state: "ready" },
      { id: "ca_personal", label: "personal@example.com", state: "ready" },
    ]);

    await t.client.call("plugin.reauthorize", {
      workspace: WS,
      plugin: "google",
      connection: "gmail-composio",
      mode: "add",
    });
    await t.client.call("plugin.reauthorize", {
      workspace: WS,
      plugin: "google",
      connection: "gmail-composio",
      mode: "repair",
      accountId: "ca_personal",
    });
    expect(reauthBodies).toContainEqual({
      connection_id: "gmail-composio",
      mode: "add",
    });
    expect(reauthBodies).toContainEqual({
      connection_id: "gmail-composio",
      mode: "repair",
      account_id: "ca_personal",
    });

    await t.client.call("plugin.sources.remove", {
      workspace: WS,
      plugin: "google",
      toolkit: "gmail",
      account: "ca_personal",
    });
    await t.time.pass(100);
    expect(removePaths).toEqual([`${removePath}?toolkit=gmail`]);
    expect(sources().sources?.[0]?.accounts).toEqual([
      { id: "ca_work", label: "work@example.com", state: "ready" },
    ]);
  });

  it("handles legacy reauthorize notice claim and abandoned attempt", async () => {
    const t = setup();
    const google = plugin("google", { installed: true });
    const reauthPath = `${catalogPath}/google/reauthorize`;
    const sourcesPath = `${catalogPath}/google/personal-sources`;
    let phase: "pending" | "reauthorized" | "abandoned" = "pending";
    t.api.on("GET", catalogPath, { data: [google] });
    t.api.on("GET", sourcesPath, () =>
      json(200, {
        pluginId: "google",
        sources: [
          {
            connectionId: "gmail-composio",
            toolkit: "gmail",
            kind: "composio",
            state: "ready",
            selectedAccountId: "ca_new",
            accountLabels: ["lin@example.com"],
            candidates: [],
          },
        ],
      })
    );
    t.api.on("POST", reauthPath, (request) => {
      const body = request.body as { verify_only?: boolean };
      if (!body.verify_only) {
        return json(200, {
          plugin: google,
          authorization: {
            state: "reauth-1",
            authorizationUrl: "https://connect.composio.dev/gmail",
          },
        });
      }
      if (phase === "reauthorized") {
        return json(200, { plugin: google, authorization: null, reauthorized: true });
      }
      if (phase === "abandoned") {
        return json(200, { plugin: google, authorization: null });
      }
      return json(200, { plugin: google, authorization: { state: "reauth-1" } });
    });
    t.core.observeSession(signedIn());
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);
    await t.client.call("plugin.reauthorize", {
      workspace: WS,
      plugin: "google",
      connection: "gmail-composio",
    });
    phase = "reauthorized";
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(100);

    // Claim the notice, then verify an abandoned attempt (reauthorized omitted) does not emit one.
    await t.client.call("plugin.notice.claim", { id: notices().notices[0]!.id });
    phase = "pending";
    await t.client.call("plugin.reauthorize", {
      workspace: WS,
      plugin: "google",
      connection: "googlecalendar-composio",
    });
    phase = "abandoned";
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(100);
    expect(notices().notices).toEqual([]);
  });

  it("supersedes an in-flight reauthorize request when reconnecting a different source of the same plugin", async () => {
    const t = setup();
    const google = plugin("google", { installed: true });
    const reauthPath = `${catalogPath}/google/reauthorize`;
    let gmailAborted = false;
    t.api.on("GET", catalogPath, { data: [google] });
    t.api.on("POST", reauthPath, (request, signal) => {
      const body = request.body as { connection_id?: string };
      if (body.connection_id === "gmail-composio") {
        return new Promise(() => {
          signal.addEventListener("abort", () => (gmailAborted = true));
        });
      }
      return json(200, {
        plugin: google,
        authorization: {
          state: "cal-1",
          authorizationUrl: "https://connect.composio.dev/googlecalendar",
        },
      });
    });

    t.core.observeSession(signedIn());
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);

    const first = t.client
      .call("plugin.reauthorize", {
        workspace: WS,
        plugin: "google",
        connection: "gmail-composio",
      })
      .catch(() => "cancelled");
    await t.time.pass(50);

    const second = t.client.call("plugin.reauthorize", {
      workspace: WS,
      plugin: "google",
      connection: "googlecalendar-composio",
    });
    await t.time.pass(100);

    await expect(second).resolves.toEqual({
      authorizationUrl: "https://connect.composio.dev/googlecalendar",
      authorizationState: "cal-1",
    });
    await expect(first).resolves.toBe("cancelled");
    expect(gmailAborted).toBe(true);
    expect(notices().notices).toEqual([]);
  });

  it("ignores a state-scoped plugin.cancel from a superseded reauthorize so a newer reconnect still completes", async () => {
    const t = setup();
    const google = plugin("google", { installed: true });
    const reauthPath = `${catalogPath}/google/reauthorize`;
    const cancelPath = `${catalogPath}/google/personal-sources/cancel`;
    t.api.on("GET", catalogPath, { data: [google] });
    t.api.on("GET", `${catalogPath}/google/personal-sources`, { sources: [] });
    t.api.on("POST", cancelPath, { cancelled: true });
    t.api.on("POST", reauthPath, (request) => {
      const body = request.body as {
        connection_id?: string;
        verify_only?: boolean;
        authorization_state?: string;
      };
      if (body.verify_only && body.authorization_state === "cal-1") {
        return json(200, { plugin: google, authorization: null, reauthorized: true });
      }
      if (body.connection_id === "gmail-composio") {
        return json(200, {
          plugin: google,
          authorization: {
            state: "gmail-1",
            authorizationUrl: "https://connect.composio.dev/gmail",
          },
        });
      }
      return json(200, {
        plugin: google,
        authorization: {
          state: "cal-1",
          authorizationUrl: "https://connect.composio.dev/googlecalendar",
        },
      });
    });

    t.core.observeSession(signedIn());
    const notices = t.watch<{ notices: PluginNotice[] }>({ topic: "pluginNotices" });
    await t.time.pass(100);

    const gmail = await t.client.call("plugin.reauthorize", {
      workspace: WS,
      plugin: "google",
      connection: "gmail-composio",
    });
    expect(gmail).toMatchObject({ authorizationState: "gmail-1" });

    const cal = await t.client.call("plugin.reauthorize", {
      workspace: WS,
      plugin: "google",
      connection: "googlecalendar-composio",
    });
    expect(cal).toMatchObject({ authorizationState: "cal-1" });

    // Stale open failure from Gmail arrives after Calendar started: must not cancel Calendar.
    await t.client.call("plugin.cancel", {
      workspace: WS,
      plugin: "google",
      state: "gmail-1",
    });
    await t.time.pass(100);
    expect(t.api.seen("POST", cancelPath)).toEqual([]);

    // Calendar still verifies and emits its reauthorized notice.
    await t.client.call("plugin.authorization.check", {});
    await t.time.pass(100);
    expect(notices().notices).toMatchObject([
      {
        kind: "reauthorized",
        plugin: "google",
        workspace: WS,
        connection: "googlecalendar-composio",
      },
    ]);

    // A matching state-scoped cancel stops an active authorization and notifies the server.
    await t.client.call("plugin.reauthorize", {
      workspace: WS,
      plugin: "google",
      connection: "googlecalendar-composio",
    });
    await t.client.call("plugin.cancel", {
      workspace: WS,
      plugin: "google",
      state: "cal-1",
    });
    await t.time.pass(100);
    expect(t.api.seen("POST", cancelPath).map((r) => r.body)).toEqual([
      { state: "cal-1" },
    ]);
  });
});
