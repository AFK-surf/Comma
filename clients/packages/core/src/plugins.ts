// Plugins: a workspace's catalog (kept on the device, `doc` "plugins:<workspace>", read again each time a page shows
// it and every 10 s while a read fails), installs and their browser authorization, uninstalls, and an installed
// plugin's personal connections and its tool groups. What is under way belongs to the core, not to a window: an authorization started in
// the onboarding window is still checked after that window closes, and each failure is said once, by one window
// (`pluginNotices`, `plugin.notice.claim`).
//
// Bounds: one catalog read in flight per workspace; one install, reconnect or uninstall request in flight per plugin;
// one authorization under way per core, checked after 2, 3, 5, then 8 s (also on focus) until it is done or
// its 2-minute deadline, at most 16 scheduled checks; one personal-sources read in flight per plugin page; one tool-group read or
// change in flight per plugin page; one still.fail stations read in flight per shown plugin page, checked every 2 s
// while any listed station waits for its connect line to be pasted (at most 10 minutes per visit/install, and again
// when a window regains focus or closes the connect-line dialog).
import { lazySchema } from "@comma/chat-contract";
import {
  CoreError,
  LastMade,
  madeOnce,
  Priority,
  share,
  type ClientId,
  type Topic,
  type Value,
  topicKey,
} from "@comma/core-kernel";
import { DateTime, Effect, Fiber, Option } from "effect";
import { z } from "zod";
import type { Account } from "./account.ts";
import { route } from "./api.ts";
import {
  pageSchema,
  pluginAccountConfirmationSchema,
  pluginAuthorizationSchema,
  pluginConfirmedAccountSchema,
  pluginInstallResultSchema,
  pluginPersonalSourcesSchema,
  pluginRegistrationSchema,
  pluginRemovedAccountSchema,
  pluginSchema,
  mcpServersSchema,
  pluginStationsSchema,
  pluginToolGroupsSchema,
} from "./comma/schemas.ts";
import {
  TOPIC_SPECS,
  type OnboardingPluginList,
  type OnboardingPluginRow,
  type Plugin,
  type PluginActivity,
  type McpServersValue,
  type PluginCategory,
  type PluginFailureReason,
  type PluginInstallOrigin,
  type PluginInstallAnswer,
  type PluginCredentialSetup,
  type PluginNotice,
  type PluginRow,
  type PluginSourcesValue,
  type PluginStationsValue,
  type PluginToolGroupsValue,
  type PluginsValue,
} from "./contract.ts";
import { API_LANE, type Ctx, Live } from "./ctx.ts";
import {
  ONBOARDING_WORKSPACE,
  type Workspaces,
  workspaceUsable,
} from "./workspaces.ts";

const REQUEST_TIMEOUT_MS = 30_000;
const AUTHORIZATION_MS = 120_000;
const CHECK_EVERY_MS = 2_000;
// One active authorization per core. At most 16 scheduled checks in 120 s.
// A scan respects the provider's minimum and slow_down, for at most one hour.
function nextCheck(ms: number): number {
  if (ms < 3_000) return 3_000;
  if (ms < 5_000) return 5_000;
  return Math.max(ms, 8_000);
}
/** Failed checks in a row that end a scan: its code lasts minutes, too long to wait on a server that keeps failing. */
const SCAN_FAILED_CHECKS = 3;
const CATALOG_TIMEOUT_MS = 20_000;
const CATALOG_RETRY_MS = 10_000;
/** Connecting tries each transport of a server that may be slow to answer. */
const MCP_CONNECT_TIMEOUT_MS = 300_000;
/** How long the page keeps looking for a sign-in in the browser to finish. */
const MCP_AUTHORIZATION_MS = 600_000;
/** How long the page keeps checking for a pending still.fail station to connect. */
const STATION_CONNECT_MS = 600_000;

/** The integrations most people reach for first; the rest follow in catalog order. */
const PREFERRED_ORDER = ["google", "github", "notion", "slack", "linear", "feishu"];
/** Plugins the Plugins page does not list. */
// Comma on a Mac lists the Mac apps plugin itself; nowhere else lists it.
const UNLISTED: ReadonlySet<string> = new Set(["mac-apps"]);
const catalogDoc = (workspace: string) => `plugins:${workspace}`;
const sourcesDoc = (workspace: string, plugin: string) =>
  `pluginSources:${workspace}:${plugin}`;
const targetKey = (workspace: string, plugin: string) => `${workspace}\n${plugin}`;

type Target = { workspace: string; plugin: string };
type Operation = "install" | "reauthorize";
type Authorization = Target & {
  operation: Operation;
  origin: PluginInstallOrigin;
  /** The UI that started it: what it ends with is said there while it is connected. */
  owner: ClientId;
  connection?: string;
  /** The server's attempt; for a scan, its sealed registration. */
  state: string;
  expiresAt: number;
  /**
   * An install by a scan: the link the member confirms in Lark or Feishu, how often to ask, and the checks failed in a
   * row. Step `member` is the member's own sign-in with the app the scan made, asked right after it.
   */
  scan?: { url: string; everyMs: number; failedChecks: number; step?: "member" };
};
type Request = Target & {
  operation: Operation | "uninstall";
  connection?: string;
  fiber: Fiber.Fiber<unknown, unknown> | null;
};
type SourcesState = Omit<PluginSourcesValue, "sources">;
type InstallAnswer = {
  plugin: Plugin;
  authorization: { state: string; authorizationUrl?: string | undefined } | null;
  configuration?: PluginCredentialSetup | undefined;
  registration?: z.infer<typeof pluginRegistrationSchema> | undefined;
  reauthorized?: boolean | undefined;
};

const installAnswerSchema = lazySchema(() =>
  z.union([pluginInstallResultSchema, pluginSchema])
);
const cancelledSchema = lazySchema(() => z.object({ cancelled: z.literal(true) }));

const params = {
  configValues(raw: unknown): Record<string, string> | undefined {
    const values = (raw as { configValues?: unknown } | null)?.configValues;
    if (values === undefined) return undefined;
    const parsed = z
      .record(z.string().min(1).max(128), z.string().min(1).max(4096))
      .safeParse(values);
    if (!parsed.success || Object.keys(parsed.data).length !== 1)
      throw CoreError.invalid("one plugin credential is required");
    return parsed.data;
  },
  /** The Comma desktop app's own device, for a plugin that runs on it (the Mac apps). */
  deviceId(raw: unknown): string | undefined {
    const value = (raw as { deviceId?: unknown } | null)?.deviceId;
    if (value === undefined) return undefined;
    if (typeof value !== "string" || !value.trim() || value.length > 256)
      throw CoreError.invalid("deviceId must be a device id");
    return value.trim();
  },
  target(raw: unknown): Target {
    const p = raw as Record<string, unknown> | null;
    if (
      typeof p?.workspace !== "string" ||
      typeof p.plugin !== "string" ||
      !p.workspace ||
      !p.plugin
    )
      throw CoreError.invalid("workspace and plugin are required");
    return { workspace: p.workspace, plugin: p.plugin };
  },
  string(raw: unknown, name: string): string {
    const v = (raw as Record<string, unknown> | null)?.[name];
    if (typeof v !== "string" || v === "")
      throw CoreError.invalid(`${name} is required`);
    return v;
  },
  optionalString(raw: unknown, name: string, max = 256): string | undefined {
    const value = (raw as Record<string, unknown> | null)?.[name];
    if (value === undefined) return undefined;
    if (typeof value !== "string" || !value.trim() || value.length > max)
      throw CoreError.invalid(`${name} must be a non-empty string`);
    return value.trim();
  },
};

/** Why an install or reconnect failed, from the server's code or status; a code with no wording of its own is general. */
export function failureReason(error: CoreError): PluginFailureReason {
  switch (error.code) {
    case "plugin_credential_rejected":
    case "wrong_google_account":
      return "credential_rejected";
    case "authorization_callback_in_progress":
    case "stale_plugin_operation":
      return "busy";
    case "missing_oauth_client":
    case "not_configured":
      return "not_configured";
    case "forbidden":
      return "forbidden";
    case "not_found":
      return "not_found";
  }
  if (error.status !== undefined && error.code.endsWith("_unavailable"))
    return "unavailable";
  switch (error.status) {
    case 403:
      return "forbidden";
    case 404:
      return "not_found";
    case 409:
      return "busy";
    case 412:
      return "not_configured";
    case 502:
    case 503:
    case 504:
      return "unavailable";
    default:
      return "generic";
  }
}

// What a plugin is doing, the same object for each kind with nothing more to say.
const IDLE = { activity: "idle" } as const;
const INSTALLING = { activity: "installing" } as const;
const UNINSTALLING = { activity: "uninstalling" } as const;
const AUTHORIZING = { activity: "authorizing" } as const;

// The others, made once for the request or authorization they tell of.
const reauthorizing = madeOnce((request: { connection?: string | undefined }) => ({
  activity: "reauthorizing" as const,
  ...(request.connection ? { reauthorizing: request.connection } : {}),
}));
const scanning = madeOnce((url: string, step: "member" | undefined) => ({
  activity: "scanning" as const,
  scan: { url, ...(step ? { step } : {}) },
}));
const verifying = madeOnce(
  (a: { operation?: string | undefined; connection?: string | undefined }) => ({
    activity: "verifying" as const,
    ...(a.operation === "reauthorize" && a.connection
      ? { reauthorizing: a.connection }
      : {}),
  })
);

/** A plugin's row in the onboarding's apps, made once for the same plugin and activity. */
const onboardingRow = madeOnce(
  (
    p: Plugin,
    {
      activity,
      scan,
    }: { activity: PluginActivity; scan?: { url: string; step?: "member" } }
  ): OnboardingPluginRow => ({
    ...(scan ? { scan } : {}),
    brand: p.brand,
    connection: p.installed
      ? "connected"
      : activity === "installing" ||
          activity === "scanning" ||
          activity === "authorizing" ||
          activity === "verifying"
        ? "connecting"
        : "idle",
    id: p.id,
    name: p.name,
    summary: p.summary,
  })
);

/** A plugin's row: the plugin and what it is doing, made once for the same two. */
const pluginRow = madeOnce(
  (p: Plugin, activity: object): PluginRow => ({ ...p, ...activity }) as PluginRow
);

function categoryId(name: string): string {
  switch (name) {
    case "中国服务":
    case "China Services":
      return "china-services";
    case "Design":
      return "design";
    case "Compute":
      return "compute";
    case "Developer":
      return "developer";
    case "Mac":
      return "mac";
    case "Integrations":
      return "integrations";
    default:
      return "custom-" + encodeURIComponent(name);
  }
}

/** The catalog's installed plugins and the categories of the others, less the `unlisted` ones. */
function listsOf(
  catalog: readonly Plugin[],
  unlisted: ReadonlySet<string>
): { installed: string[]; categories: PluginCategory[] } {
  const listed = catalog.filter((p) => !unlisted.has(p.id));
  const categories = new Map<string, PluginCategory>();
  for (const p of listed) {
    if (p.installed) continue;
    const source = p.category.trim();
    const id = categoryId(source || "Integrations");
    let category = categories.get(id);
    if (!category) {
      category = {
        id,
        name: id === "integrations" ? null : source,
        plugins: [],
      };
      categories.set(id, category);
    }
    category.plugins.push(p.id);
  }
  return {
    installed: listed.filter((p) => p.installed).map((p) => p.id),
    categories: [...categories.values()],
  };
}

// Made once per catalog.
const catalogLists = madeOnce((catalog: readonly Plugin[]) =>
  listsOf(catalog, UNLISTED)
);

export class Plugins {
  readonly #ctx: Ctx;
  readonly #workspaces: Workspaces;
  readonly #live: Live;
  /** Single-flight still.fail station readers/pollers, stopped and replaced per (workspace, plugin). */
  readonly #stationWatchers: Live;
  /** The last catalog read failed with this, while nothing was read before, by workspace. */
  readonly #failures = new Map<string, CoreError>();
  /** The workspace each shown `plugins` topic that names none last followed (by topic key). */
  readonly #following = new Map<string, string>();
  /** Requests in flight, by plugin. */
  readonly #requests = new Map<string, Request>();
  #authorization: Authorization | null = null;
  /** The authorization being checked now (its request in flight). */
  #checking: Authorization | null = null;
  #checker: Fiber.Fiber<unknown, unknown> | null = null;
  #notices: PluginNotice[] = [];
  /** Who each notice is for first (the UI that started what it is about), by notice. */
  readonly #owners = new Map<number, ClientId>();
  #nextNotice = 0;
  readonly #sources = new Map<string, SourcesState>();
  /** Each workspace's MCP servers (not kept on the device). */
  readonly #mcpServers = new Map<string, McpServersValue>();
  /** Changes made, by workspace: a read one of them overtook answers what was there before it. */
  readonly #mcpServerWrites = new Map<string, number>();
  /** Each plugin page's tool groups, by plugin (not kept on the device). */
  readonly #toolGroups = new Map<string, PluginToolGroupsValue>();
  /** Each plugin page's still.fail stations, by plugin (not kept on the device). */
  readonly #stations = new Map<string, PluginStationsValue>();
  /** Disconnects started and ended, by plugin: a read one of them overtook is dropped. */
  readonly #stationWrites = new Map<string, number>();
  readonly #lists = new LastMade<string, ReturnType<typeof catalogLists>>();
  /**
   * Changes started and ended, by plugin: a read that one of them overtook answers what was there before it, and is
   * dropped.
   */
  readonly #toolGroupWrites = new Map<string, number>();
  #accountKey: string | null = null;

  constructor(ctx: Ctx, workspaces: Workspaces) {
    this.#ctx = ctx;
    this.#workspaces = workspaces;
    this.#live = new Live(ctx.runner);
    this.#stationWatchers = new Live(ctx.runner);
    const { kernel } = ctx;
    kernel.source("plugins", {
      start: (topic) => this.#live.run(topic, this.#keepCatalog(topic)),
      stop: (topic) => {
        this.#live.stop(topic);
        this.#following.delete(topicKey(topic));
      },
      compute: (topic): Value => ({ ok: this.#catalogValue(topic) }),
    });
    kernel.source("onboardingApps", {
      start: (topic) => this.#live.run(topic, this.#keepOnboardingApps()),
      stop: (topic) => this.#live.stop(topic),
      compute: (): Value => ({ ok: this.#onboardingApps() }),
    });
    kernel.source("pluginSources", {
      start: (topic) =>
        this.#live.run(
          topic,
          this.#readSources(topic.workspace as string, topic.plugin as string)
        ),
      stop: (topic) => {
        this.#live.stop(topic);
        this.#cancelConfirmation(topic.workspace as string, topic.plugin as string);
      },
      compute: (topic): Value => ({
        ok: this.#sourcesValue(topic.workspace as string, topic.plugin as string),
      }),
    });
    kernel.source("pluginToolGroups", {
      start: (topic) =>
        this.#live.run(
          topic,
          this.#readToolGroups(topic.workspace as string, topic.plugin as string)
        ),
      stop: (topic) => this.#live.stop(topic),
      compute: (topic): Value => ({
        ok: this.#toolGroupsValue(topic.workspace as string, topic.plugin as string),
      }),
    });
    kernel.source("pluginStations", {
      start: (topic) => {
        this.#live.run(topic, Effect.void);
        this.#watchStations(topic.workspace as string, topic.plugin as string);
      },
      stop: (topic) => {
        this.#stationWatchers.stop(topic);
        this.#live.stop(topic);
      },
      compute: (topic): Value => ({
        ok: this.#stationsValue(topic.workspace as string, topic.plugin as string),
      }),
    });
    kernel.source("mcpServers", {
      start: (topic) =>
        this.#live.run(topic, this.#readMcpServers(topic.workspace as string)),
      stop: (topic) => this.#live.stop(topic),
      compute: (topic): Value => ({
        ok: this.#mcpServersValue(topic.workspace as string),
      }),
    });
    kernel.source("pluginNotices", {
      start() {},
      stop() {},
      compute: (): Value => ({ ok: { notices: this.#notices } }),
    });
    workspaces.onChange(() => {
      this.#invalidateCatalogs();
      this.#followActive();
    });
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      // Another account (or none): what was under way for the one before stops, and nothing of it is shown.
      this.#accountKey = key;
      for (const request of this.#requests.values())
        if (request.fiber) ctx.runner.interrupt(request.fiber);
      this.#requests.clear();
      this.#stopAuthorization();
      this.#failures.clear();
      this.#sources.clear();
      this.#following.clear();
      this.#toolGroups.clear();
      this.#toolGroupWrites.clear();
      this.#stations.clear();
      this.#stationWrites.clear();
      this.#stationWatchers.stopAll();
      this.#mcpServers.clear();
      this.#mcpServerWrites.clear();
      this.#notices = [];
      this.#owners.clear();
      for (const topic of kernel.store.liveTopics()) {
        if (
          topic.topic === "plugins" ||
          topic.topic === "onboardingApps" ||
          topic.topic === "pluginSources" ||
          topic.topic === "pluginToolGroups" ||
          topic.topic === "pluginStations" ||
          topic.topic === "mcpServers"
        ) {
          this.#live.stop(topic);
          kernel.store.invalidate(topic);
          this.#restart(topic);
        }
      }
      kernel.store.invalidate({ topic: "pluginNotices" });
    });
    kernel.calls({
      "plugins.refresh": {
        run: (p) => {
          // With no workspace: the list of workspaces is read again (a page that could not tell which to show).
          const workspace = (p as { workspace?: unknown } | null)?.workspace;
          return typeof workspace === "string" && workspace
            ? this.#refreshCatalog(workspace, Priority.asked)
            : this.#workspaces.refresh(Priority.asked).pipe(Effect.as(null));
        },
      },
      "plugin.install": {
        run: (p, call) => {
          const target = params.target(p);
          const origin =
            (p as { origin?: unknown }).origin === "onboarding"
              ? "onboarding"
              : "plugins";
          return this.#start(
            call.client,
            target,
            "install",
            origin,
            undefined,
            params.configValues(p),
            params.deviceId(p),
            params.optionalString(p, "attemptId"),
            params.optionalString(p, "mode")
          );
        },
      },
      "plugin.reauthorize": {
        run: (p, call) => {
          const connection = params.optionalString(p, "connection");
          const bindingId = params.optionalString(p, "bindingId");
          if (!connection && !bindingId)
            throw CoreError.invalid("connection is required");
          const origin =
            (p as { origin?: unknown }).origin === "onboarding"
              ? "onboarding"
              : "plugins";
          return this.#start(
            call.client,
            params.target(p),
            "reauthorize",
            origin,
            connection,
            params.configValues(p),
            undefined,
            params.optionalString(p, "attemptId"),
            params.optionalString(p, "mode"),
            bindingId,
            params.optionalString(p, "accountId")
          );
        },
      },
      "plugin.uninstall": {
        doing: true,
        run: (p, call) => this.#uninstall(call.client, params.target(p)),
      },
      "plugin.cancel": {
        run: (p) =>
          Effect.sync(() =>
            this.#cancel(params.target(p), params.optionalString(p, "state"))
          ).pipe(Effect.as(null)),
      },
      "plugin.authorization.check": {
        run: () => Effect.sync(() => this.#checkNow()).pipe(Effect.as(null)),
      },
      "mcpServer.add": {
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const name = (p as { name?: unknown }).name;
          return this.#changeMcpServers(
            workspace,
            "POST",
            route`/v1/comma/workspaces/${workspace}/mcp-servers`,
            {
              url: params.string(p, "url"),
              ...(typeof name === "string" ? { name } : {}),
            }
          );
        },
      },
      "mcpServer.connect": {
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const server = params.string(p, "server");
          return this.#changeMcpServers(
            workspace,
            "POST",
            route`/v1/comma/workspaces/${workspace}/mcp-servers/${server}/connect`,
            {}
          );
        },
      },
      "mcpServer.remove": {
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const server = params.string(p, "server");
          return this.#changeMcpServers(
            workspace,
            "DELETE",
            route`/v1/comma/workspaces/${workspace}/mcp-servers/${server}`
          ).pipe(Effect.as(null));
        },
      },
      "mcpServer.bind": {
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const server = params.string(p, "server");
          return this.#changeMcpServers(
            workspace,
            "POST",
            route`/v1/comma/workspaces/${workspace}/mcp-servers/${server}/bind`,
            {}
          );
        },
      },
      "mcpServer.editDefinition": {
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const server = params.string(p, "server");
          return this.#changeMcpServers(
            workspace,
            "PATCH",
            route`/v1/comma/workspaces/${workspace}/mcp-servers/${server}/definition`,
            {
              name: params.string(p, "name"),
              url: params.string(p, "url"),
              transport: params.string(p, "transport"),
            }
          ).pipe(Effect.as(null));
        },
      },
      "mcpServer.removeDefinition": {
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const server = params.string(p, "server");
          return this.#changeMcpServers(
            workspace,
            "DELETE",
            route`/v1/comma/workspaces/${workspace}/mcp-servers/${server}/definition`
          ).pipe(Effect.as(null));
        },
      },
      "mcpServers.refresh": {
        run: (p) =>
          this.#readMcpServers(params.string(p, "workspace")).pipe(Effect.as(null)),
      },
      "plugin.notice.claim": {
        // The UI that started what a notice is about says it while it is connected; any other once it is gone.
        run: (p, call) =>
          Effect.sync(() => {
            const id = (p as { id?: unknown } | null)?.id;
            const at = this.#notices.findIndex((n) => n.id === id);
            if (at < 0) return false;
            const owner = this.#owners.get(id as number);
            if (owner !== undefined && owner !== call.client && kernel.connected(owner))
              return false;
            this.#owners.delete(id as number);
            this.#notices = this.#notices.filter((_, i) => i !== at);
            kernel.store.invalidate({ topic: "pluginNotices" });
            return true;
          }),
      },
      "plugin.toolGroup.set": {
        doing: true,
        run: (p) => {
          const enabled = (p as { enabled?: unknown } | null)?.enabled;
          if (typeof enabled !== "boolean")
            throw CoreError.invalid("enabled must be true or false");
          return this.#setToolGroup(
            params.target(p),
            params.string(p, "group"),
            enabled
          );
        },
      },
      "plugin.station.disconnect": {
        doing: true,
        run: (p) =>
          this.#disconnectStation(params.target(p), params.string(p, "station")),
      },
      "plugin.sources.refresh": {
        run: (p) => {
          const { workspace, plugin } = params.target(p);
          return this.#readSources(workspace, plugin).pipe(Effect.as(null));
        },
      },
      "plugin.sources.prepare": {
        doing: true,
        run: (p) =>
          this.#prepare(
            params.target(p),
            params.string(p, "toolkit"),
            params.string(p, "account"),
            params.optionalString(p, "mode")
          ),
      },
      "plugin.sources.confirm": {
        doing: true,
        run: (p) => this.#confirm(params.target(p)),
      },
      "plugin.sources.remove": {
        doing: true,
        run: (p) =>
          this.#removeAccount(
            params.target(p),
            params.string(p, "toolkit"),
            params.string(p, "account")
          ),
      },
      "plugin.sources.cancel": {
        run: (p) =>
          Effect.sync(() => {
            const { workspace, plugin } = params.target(p);
            this.#cancelConfirmation(workspace, plugin);
            return null;
          }),
      },
    });
  }

  #restart(topic: Topic): void {
    if (topic.topic === "plugins") this.#live.run(topic, this.#keepCatalog(topic));
    else if (topic.topic === "onboardingApps")
      this.#live.run(topic, this.#keepOnboardingApps());
    else if (topic.topic === "pluginSources")
      this.#live.run(
        topic,
        this.#readSources(topic.workspace as string, topic.plugin as string)
      );
    else if (topic.topic === "pluginStations") {
      this.#live.run(topic, Effect.void);
      this.#watchStations(topic.workspace as string, topic.plugin as string);
    }
  }

  #invalidateCatalogs(): void {
    this.#ctx.kernel.store.invalidateAll(
      (t) => t.topic === "plugins" || t.topic === "onboardingApps"
    );
  }

  #notice(owner: ClientId, notice: Omit<PluginNotice, "id">): void {
    const id = ++this.#nextNotice;
    this.#owners.set(id, owner);
    this.#notices = [...this.#notices, { ...notice, id }];
    this.#ctx.kernel.store.invalidate({ topic: "pluginNotices" });
  }

  // ── the catalog ──

  /**
   * The workspace a `plugins` topic is about: its own, else the one it prefers, else the active one (as
   * `Workspaces.resolveForAccount` says) when that can have plugins, else the first that can; null while the list is
   * unknown, "" when none can.
   */
  #workspaceOf(topic: Topic, account: Account): string | null {
    if (topic.workspace) return topic.workspace as string;
    const list = this.#workspaces.list(account);
    if (!list) return null;
    const prefer = typeof topic.prefer === "string" ? topic.prefer : "";
    const resolved = this.#workspaces.resolveForAccount(account, prefer);
    if (resolved && workspaceUsable(resolved)) return resolved.id;
    // Never fall back from a lost or provisioning Team Workspace to another workspace.
    if (resolved?.kind === "team") return "";
    const lost = this.#workspaces.lost(account);
    if (lost && (!prefer || prefer === lost.id)) return "";
    return (
      list.find((workspace) => workspaceUsable(workspace) && workspace.kind !== "team")
        ?.id ?? ""
    );
  }

  /**
   * A shown `plugins` topic that names no workspace follows the active one: after a switch to a workspace whose
   * catalog was never read, that catalog is read. At most one read per shown topic and switch.
   */
  #followActive(): void {
    const account = this.#ctx.session.current();
    if (!account) return;
    for (const topic of this.#ctx.kernel.store.liveTopics()) {
      if (topic.topic !== "plugins" || topic.workspace) continue;
      const workspace = this.#workspaceOf(topic, account);
      if (!workspace || this.#catalog(account, workspace)) continue;
      const key = topicKey(topic);
      // Its own start reads the workspace it finds first.
      const followed = this.#following.get(key);
      if (followed === undefined || followed === workspace) continue;
      this.#following.set(key, workspace);
      this.#live.run(topic, this.#keepCatalog({ ...topic, workspace }));
    }
  }

  /** Keeps a `plugins` topic current: the list of workspaces when it needs one, then its catalog; a failed read is tried again every 10 s. */
  #keepCatalog(topic: Topic): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      for (;;) {
        const account = yield* this.#ctx.session.account().pipe(Effect.option);
        if (Option.isNone(account)) return;
        let ok = true;
        let workspace = this.#workspaceOf(topic, account.value);
        if (!topic.workspace && !workspace) {
          ok = yield* this.#workspaces.refresh().pipe(
            Effect.as(true),
            Effect.orElseSucceed(() => false)
          );
          workspace = this.#workspaceOf(topic, account.value);
        }
        if (workspace !== null && !topic.workspace)
          this.#following.set(topicKey(topic), workspace);
        if (workspace) {
          ok = yield* this.#refreshCatalog(workspace, Priority.shown).pipe(
            Effect.as(true),
            Effect.orElseSucceed(() => false)
          );
        }
        if (ok && workspace !== null) return;
        yield* Effect.sleep(CATALOG_RETRY_MS);
      }
    });
  }

  /** Reads a workspace's catalog again: one read at a time, given up after 20 s. */
  #refreshCatalog(workspace: string, priority: number): Effect.Effect<null, CoreError> {
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.scheduler.ask(
          API_LANE,
          `${account.dbName}:${catalogDoc(workspace)}`,
          priority,
          ctx.api
            .request(
              account,
              "GET",
              route`/v1/comma/workspaces/${workspace}/plugins`,
              pageSchema(pluginSchema),
              undefined,
              CATALOG_TIMEOUT_MS
            )
            .pipe(
              Effect.tap((page) =>
                Effect.sync(() => {
                  if (!account.putDoc(catalogDoc(workspace), page.data, ctx.now()))
                    return;
                  this.#failures.delete(workspace);
                  this.#invalidateCatalogs();
                })
              ),
              Effect.tapError((error) =>
                Effect.sync(() => {
                  if (account.closed || account.doc(catalogDoc(workspace))) return;
                  this.#failures.set(workspace, error);
                  this.#invalidateCatalogs();
                })
              ),
              Effect.asVoid
            )
        )
      ),
      Effect.as(null)
    );
  }

  #catalog(account: Account, workspace: string): Plugin[] | null {
    return account.doc<Plugin[]>(catalogDoc(workspace))?.value ?? null;
  }

  /** Puts a plugin as an answer gave it into its workspace's catalog. */
  #keepPlugin(account: Account, workspace: string, plugin: Plugin): void {
    if (
      account.updateDoc<Plugin[]>(
        catalogDoc(workspace),
        (list) => list.map((p) => (p.id === plugin.id ? plugin : p)),
        this.#ctx.now()
      )
    )
      this.#invalidateCatalogs();
  }

  #activity(
    workspace: string,
    plugin: string
  ): {
    activity: PluginActivity;
    reauthorizing?: string;
    scan?: { url: string; step?: "member" };
  } {
    const request = this.#requests.get(targetKey(workspace, plugin));
    if (request?.operation === "uninstall") return UNINSTALLING;
    if (request?.operation === "install") return INSTALLING;
    if (request?.operation === "reauthorize") return reauthorizing(request);
    // Waiting on the browser: nothing is asked of the server but the checks.
    const a = this.#authorization;
    if (a && a.workspace === workspace && a.plugin === plugin) {
      if (a.scan) return scanning(a.scan.url, a.scan.step);
      if (this.#checking !== a) return AUTHORIZING;
      return verifying(a);
    }
    return IDLE;
  }

  #catalogValue(topic: Topic): PluginsValue {
    const account = this.#ctx.session.current();
    if (!account) return { status: "loading" };
    const workspace = this.#workspaceOf(topic, account);
    if (workspace === null) {
      const failure = this.#workspaces.listFailure();
      return failure
        ? { status: "error", workspace: null, error: failure.toJSON() }
        : { status: "loading" };
    }
    if (workspace === "") return { status: "empty" };
    const catalog = this.#catalog(account, workspace);
    if (!catalog) {
      const failure = this.#failures.get(workspace);
      return failure
        ? { status: "error", workspace, error: failure.toJSON() }
        : { status: "loading" };
    }
    const plugins: PluginRow[] = catalog.map((p) =>
      pluginRow(p, this.#activity(workspace, p.id))
    );
    const lists = catalogLists(catalog);
    // A change of one plugin makes the catalog again: the categories it did not move stay as they were.
    const { installed, categories } = this.#lists.of(workspace, lists);
    return { status: "ready", workspace, plugins, installed, categories };
  }

  // ── the onboarding's apps ──

  #keepOnboardingApps(): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      // Its workspace is the onboarding's: watched while this is live, its catalog read once it is ready.
      let done: string | null = null;
      const follow = () => {
        const next = this.#workspaces.onboarding();
        if (next.status === "ready" && next.workspaceId !== done) {
          done = next.workspaceId;
          this.#live.run(
            { topic: "onboardingApps" },
            this.#keepCatalog({
              topic: "plugins",
              workspace: next.workspaceId,
              prefer: "",
            })
          );
        }
        this.#ctx.kernel.store.invalidate({ topic: "onboardingApps" });
      };
      const watch = this.#ctx.kernel.store.watch(ONBOARDING_WORKSPACE, follow);
      follow();
      yield* Effect.addFinalizer(() => Effect.sync(() => watch.drop()));
      return yield* Effect.never;
    }).pipe(Effect.scoped);
  }

  #onboardingApps(): OnboardingPluginList {
    const workspace = this.#workspaces.onboarding();
    if (workspace.status === "unavailable") return { status: "unavailable" };
    if (workspace.status !== "ready")
      return workspace.unreachable
        ? { status: "preparing", unreachable: true }
        : { status: "preparing" };
    const account = this.#ctx.session.current();
    const catalog = account ? this.#catalog(account, workspace.workspaceId) : null;
    if (!catalog)
      return this.#failures.has(workspace.workspaceId)
        ? { status: "unavailable" }
        : { status: "loading" };
    const rank = (p: Plugin) => {
      const at = PREFERRED_ORDER.indexOf(p.id);
      return at === -1 ? PREFERRED_ORDER.length : at;
    };
    const rows = catalog
      .filter((p) => {
        const category = p.category.trim();
        return !p.locked && (category === "" || category === "Integrations");
      })
      .toSorted((a, b) => rank(a) - rank(b))
      .map((p) => onboardingRow(p, this.#activity(workspace.workspaceId, p.id)));
    return { status: "ready", rows };
  }

  // ── installs and reconnects ──

  /** Starts an install or reconnect: answers once the server has (with where to authorize, when it needs that). */
  #start(
    owner: ClientId,
    target: Target,
    operation: Operation,
    origin: PluginInstallOrigin,
    connection?: string,
    configValues?: Record<string, string>,
    deviceId?: string,
    attemptId?: string,
    mode?: string,
    bindingId?: string,
    accountId?: string
  ): Effect.Effect<PluginInstallAnswer, CoreError> {
    const key = targetKey(target.workspace, target.plugin);
    const reauthTarget = connection ?? bindingId;
    const existing = this.#requests.get(key);
    // The same install or reconnect asked again (a second press) is the one under way.
    if (
      (operation === "install" && existing?.operation === "install") ||
      (operation === "reauthorize" &&
        existing?.operation === "reauthorize" &&
        existing.connection === reauthTarget)
    )
      return Effect.succeed(configValues ? { failure: "busy" } : {});
    // Switching to another source of the same plugin supersedes the in-flight reconnect request.
    if (operation === "reauthorize" && existing?.operation === "reauthorize") {
      this.#requests.delete(key);
      if (existing.fiber) this.#ctx.runner.interrupt(existing.fiber);
    }
    // One authorization at a time: a new one replaces what was under way.
    this.#stopAuthorization();
    return this.#ctx.session.account().pipe(
      Effect.flatMap((account) => {
        const request: Request = {
          ...target,
          operation,
          ...(reauthTarget ? { connection: reauthTarget } : {}),
          fiber: null,
        };
        const work = this.#ask(
          account,
          target,
          operation,
          connection,
          null,
          REQUEST_TIMEOUT_MS,
          configValues,
          deviceId,
          undefined,
          attemptId,
          mode,
          bindingId,
          accountId
        ).pipe(
          Effect.ensuring(
            Effect.sync(() => {
              if (this.#requests.get(key) === request) this.#requests.delete(key);
              this.#invalidateCatalogs();
            })
          ),
          Effect.flatMap((answer) =>
            Effect.sync((): PluginInstallAnswer => {
              this.#keepPlugin(account, target.workspace, answer.plugin);
              const registration = answer.registration;
              if (
                registration?.state === "waiting" &&
                registration.token &&
                registration.url
              ) {
                this.#authorize({
                  ...target,
                  operation,
                  origin,
                  owner,
                  // A reconnect by a scan is asked again with its connection.
                  ...(connection ? { connection } : {}),
                  state: registration.token,
                  expiresAt:
                    this.#ctx.now() +
                    Math.min(registration.expiresInS ?? 600, 3_600) * 1_000,
                  scan: {
                    url: registration.url,
                    everyMs: Math.max(registration.intervalS ?? 5, 2) * 1_000,
                    failedChecks: 0,
                    ...(registration.step ? { step: registration.step } : {}),
                  },
                });
                return {};
              }
              if (registration && registration.state !== "waiting") {
                // A sign-in refused before it began (a Team member's account the organization's app cannot
                // confirm) is said as a scan that failed later is: never an install that ends in silence.
                this.#notice(owner, {
                  kind: "scan_failed",
                  origin,
                  plugin: target.plugin,
                  workspace: target.workspace,
                  scan: registration.state,
                  ...(registration.step ? { scanStep: registration.step } : {}),
                  ...(registration.error ? { message: registration.error } : {}),
                });
                if (operation === "reauthorize") this.#sourcesChanged(target);
                return {};
              }
              if (answer.configuration) {
                // (a still.fail line made a station of its own: listed now, not connected yet)
                this.#stationsChanged(target.workspace, target.plugin);
                this.#notice(owner, {
                  kind: "configure",
                  origin,
                  plugin: target.plugin,
                  workspace: target.workspace,
                  configuration: {
                    workspace: target.workspace,
                    plugin: answer.plugin,
                    operation,
                    ...(connection ? { connectionId: connection } : {}),
                    ...(bindingId ? { bindingId } : {}),
                    setup: answer.configuration,
                  },
                });
                return {};
              }
              if (!answer.authorization) {
                if (operation === "reauthorize") {
                  this.#sourcesChanged(target);
                  if (answer.reauthorized) {
                    this.#notice(owner, {
                      kind: "reauthorized",
                      origin,
                      plugin: target.plugin,
                      workspace: target.workspace,
                      ...(reauthTarget ? { connection: reauthTarget } : {}),
                    });
                  }
                }
                return {};
              }
              this.#authorize({
                ...target,
                operation,
                origin,
                owner,
                ...(connection ? { connection } : {}),
                state: answer.authorization.state,
                expiresAt: this.#ctx.now() + AUTHORIZATION_MS,
              });
              return answer.authorization.authorizationUrl
                ? {
                    authorizationUrl: answer.authorization.authorizationUrl,
                    authorizationState: answer.authorization.state,
                  }
                : {};
            })
          ),
          Effect.catch((error: CoreError) =>
            Effect.sync((): PluginInstallAnswer => {
              if (account.closed) return {};
              // The credential form shows its failure in place and retains no core-side secret.
              if (configValues) {
                const detailMessage = (
                  error.detail as { message?: unknown } | undefined
                )?.message;
                const safeDetailCodes = new Set([
                  "wrong_google_account",
                  "missing_colaboratory_scope",
                  "already_connected",
                  "conflict",
                  "platform_unavailable",
                ]);
                const detail =
                  safeDetailCodes.has(error.code) &&
                  typeof detailMessage === "string" &&
                  detailMessage.trim().length > 0
                    ? detailMessage
                    : undefined;
                return {
                  failure: failureReason(error),
                  ...(detail ? { message: detail } : {}),
                };
              }
              if (error.code === "member_account_not_personal")
                this.#notice(owner, {
                  kind: "not_personal",
                  origin,
                  plugin: target.plugin,
                  workspace: target.workspace,
                });
              else if (error.code === "timeout")
                this.#notice(owner, {
                  kind: "install_timed_out",
                  origin,
                  plugin: target.plugin,
                  workspace: target.workspace,
                });
              else
                this.#notice(owner, {
                  kind:
                    operation === "reauthorize"
                      ? "reauthorize_failed"
                      : "install_failed",
                  origin,
                  plugin: target.plugin,
                  workspace: target.workspace,
                  reason: failureReason(error),
                });
              return {};
            })
          )
        );
        // Its own fiber, so `plugin.cancel` (or another install) can stop it whoever waits on the call.
        this.#requests.set(key, request);
        this.#invalidateCatalogs();
        const fiber = this.#ctx.runner.fork(work);
        request.fiber = fiber as Fiber.Fiber<unknown, unknown>;
        return Fiber.join(fiber);
      })
    );
  }

  /** The install or reconnect request; `state` verifies an authorization under way rather than starting one. */
  #ask(
    account: Account,
    target: Target,
    operation: Operation,
    connection: string | undefined,
    state: string | null,
    timeoutMs: number,
    configValues?: Record<string, string>,
    deviceId?: string,
    registration?: string,
    attemptId?: string,
    mode?: string,
    bindingId?: string,
    accountId?: string
  ): Effect.Effect<InstallAnswer, CoreError> {
    const { api } = this.#ctx;
    const path = route`/v1/comma/workspaces/${target.workspace}/plugins/${target.plugin}`;
    const verify = registration
      ? { registration }
      : state
        ? { authorization_state: state, verify_only: true }
        : {};
    if (operation === "reauthorize")
      return api.request(
        account,
        "POST",
        `${path}/reauthorize`,
        pluginInstallResultSchema,
        {
          ...(connection ? { connection_id: connection } : {}),
          ...(bindingId ? { binding_id: bindingId } : {}),
          ...(attemptId ? { attempt_id: attemptId } : {}),
          ...(mode ? { mode } : {}),
          ...(accountId ? { account_id: accountId } : {}),
          ...(configValues ? { config_values: configValues } : {}),
          ...verify,
        },
        timeoutMs
      );
    return api
      .request(
        account,
        "POST",
        `${path}/install`,
        installAnswerSchema,
        {
          contract: "unified_v1",
          ...verify,
          ...(configValues ? { config_values: configValues } : {}),
          ...(attemptId ? { attempt_id: attemptId } : {}),
          ...(mode ? { mode } : {}),
          ...(deviceId ? { device_id: deviceId } : {}),
        },
        timeoutMs
      )
      .pipe(
        Effect.filterOrElse(
          (answer) => "plugin" in answer,
          (answer) => this.#legacyInstall(account, path, answer, state !== null)
        )
      );
  }

  /** A server from before the one install answered the plugin alone: its former Connect step is finished here, so the product still has one Install. */
  #legacyInstall(
    account: Account,
    path: string,
    plugin: Plugin,
    verifyOnly: boolean
  ): Effect.Effect<InstallAnswer, CoreError> {
    const { api } = this.#ctx;
    const rollBack = api.request(account, "DELETE", path, pluginSchema);
    const authorize: Effect.Effect<InstallAnswer, CoreError> = api
      .request(account, "POST", `${path}/authorize`, pluginAuthorizationSchema, {})
      .pipe(
        Effect.flatMap(
          (authorization): Effect.Effect<InstallAnswer, CoreError> =>
            // It cannot verify an exact attempt (each authorize starts another): a verification rolls the install back.
            verifyOnly
              ? rollBack.pipe(
                  Effect.map((back) => ({ plugin: back, authorization: null }))
                )
              : Effect.succeed({
                  plugin: { ...plugin, installed: false },
                  authorization,
                })
        )
      );
    return authorize.pipe(
      Effect.catch((error: CoreError): Effect.Effect<InstallAnswer, CoreError> => {
        if (
          error.status === 400 &&
          (error.code === "this plugin has no connectable data source" ||
            error.code === "all plugin data sources are already connected")
        )
          return Effect.succeed({ plugin, authorization: null });
        return rollBack.pipe(Effect.ignore, Effect.andThen(Effect.fail(error)));
      })
    );
  }

  #authorize(authorization: Authorization): void {
    this.#authorization = authorization;
    this.#invalidateCatalogs();
    this.#checker = this.#ctx.runner.fork(
      Effect.gen({ self: this }, function* () {
        let interval = authorization.scan?.everyMs ?? CHECK_EVERY_MS;
        for (;;) {
          const left = authorization.expiresAt - this.#ctx.now();
          if (left <= 0) break;
          yield* Effect.sleep(Math.min(interval, left));
          if (this.#authorization !== authorization) return;
          if (authorization.expiresAt - this.#ctx.now() <= 0) break;
          yield* this.#check(authorization);
          interval = nextCheck(interval);
          if (authorization.scan) authorization.scan.everyMs = interval;
          if (this.#authorization !== authorization) return;
        }
        // Ended here: not interrupted by its own stop.
        this.#checker = null;
        this.#stopAuthorization();
        this.#notice(authorization.owner, {
          ...(authorization.scan
            ? {
                kind: "scan_failed",
                scan: "expired",
                ...(authorization.scan.step
                  ? { scanStep: authorization.scan.step }
                  : {}),
              }
            : { kind: "authorization_timed_out" }),
          origin: authorization.origin,
          plugin: authorization.plugin,
          workspace: authorization.workspace,
        });
      })
    );
  }

  /** Checks an authorization under way once (one check at a time). */
  #check(authorization: Authorization): Effect.Effect<void> {
    if (this.#checking) return Effect.void;
    this.#checking = authorization;
    this.#invalidateCatalogs();
    const ctx = this.#ctx;
    const timeout = Math.min(REQUEST_TIMEOUT_MS, authorization.expiresAt - ctx.now());
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        this.#ask(
          account,
          authorization,
          authorization.operation,
          authorization.connection,
          authorization.scan ? null : authorization.state,
          Math.max(0, timeout),
          undefined,
          undefined,
          authorization.scan ? authorization.state : undefined
        ).pipe(
          Effect.flatMap((answer) =>
            Effect.sync(() => {
              if (
                this.#authorization !== authorization ||
                ctx.now() >= authorization.expiresAt
              )
                return;
              this.#keepPlugin(account, authorization.workspace, answer.plugin);
              const registration = answer.registration;
              if (authorization.scan && registration) {
                if (
                  registration.state === "waiting" &&
                  registration.token &&
                  registration.url &&
                  registration.url !== authorization.scan.url
                ) {
                  // The scan made the app; the same dialog now shows the code of the member's own sign-in with it.
                  this.#authorize({
                    ...authorization,
                    state: registration.token,
                    expiresAt:
                      ctx.now() +
                      Math.min(registration.expiresInS ?? 600, 3_600) * 1_000,
                    scan: {
                      url: registration.url,
                      everyMs: Math.max(registration.intervalS ?? 5, 2) * 1_000,
                      failedChecks: 0,
                      ...(registration.step ? { step: registration.step } : {}),
                    },
                  });
                  return;
                }
                if (registration.state === "waiting" && registration.token) {
                  // The same scan, asked next with the registration the server sealed again.
                  this.#authorize({
                    ...authorization,
                    state: registration.token,
                    scan: {
                      ...authorization.scan,
                      failedChecks: 0,
                      everyMs: registration.slowDown
                        ? authorization.scan.everyMs + 5_000
                        : nextCheck(authorization.scan.everyMs),
                    },
                  });
                  return;
                }
                if (registration.state !== "waiting") {
                  this.#stopAuthorization();
                  this.#notice(authorization.owner, {
                    kind: "scan_failed",
                    origin: authorization.origin,
                    plugin: authorization.plugin,
                    workspace: authorization.workspace,
                    scan: registration.state,
                    ...(authorization.scan.step
                      ? { scanStep: authorization.scan.step }
                      : {}),
                    ...(registration.error ? { message: registration.error } : {}),
                  });
                  return;
                }
              }
              if (answer.authorization) {
                // Still waiting on the browser; a new attempt the server started (the next account of a plugin with
                // several) has a deadline of its own, and its page is opened by one window.
                if (answer.authorization.state !== authorization.state) {
                  this.#authorize({
                    ...authorization,
                    state: answer.authorization.state,
                    expiresAt: ctx.now() + AUTHORIZATION_MS,
                  });
                  if (answer.authorization.authorizationUrl)
                    this.#notice(authorization.owner, {
                      kind: "authorize",
                      origin: authorization.origin,
                      plugin: authorization.plugin,
                      workspace: authorization.workspace,
                      url: answer.authorization.authorizationUrl,
                    });
                }
                return;
              }
              this.#stopAuthorization();
              if (authorization.operation === "reauthorize") {
                this.#sourcesChanged(authorization);
                if (answer.reauthorized) {
                  this.#notice(authorization.owner, {
                    kind: "reauthorized",
                    origin: authorization.origin,
                    plugin: authorization.plugin,
                    workspace: authorization.workspace,
                    ...(authorization.connection
                      ? { connection: authorization.connection }
                      : {}),
                  });
                }
              }
            })
          ),
          // Retry transient failures within the original deadline.
          Effect.catch((error: CoreError) =>
            Effect.sync(() => {
              if (this.#authorization !== authorization) return;
              if (error.code === "member_account_not_personal") {
                this.#stopAuthorization();
                this.#notice(authorization.owner, {
                  kind: "not_personal",
                  origin: authorization.origin,
                  plugin: authorization.plugin,
                  workspace: authorization.workspace,
                });
                return;
              }
              const terminal =
                [400, 401, 403, 404, 409, 410, 422].includes(error.status ?? 0) ||
                ["failed", "cancelled", "expired"].includes(error.code);
              if (!authorization.scan) {
                if (!terminal) return;
                this.#stopAuthorization();
                this.#notice(authorization.owner, {
                  kind:
                    authorization.operation === "reauthorize"
                      ? "reauthorize_failed"
                      : "install_failed",
                  origin: authorization.origin,
                  plugin: authorization.plugin,
                  workspace: authorization.workspace,
                  reason: failureReason(error),
                });
                return;
              }
              if (!terminal) {
                if (error.status === undefined && error.code !== "timeout") return;
                authorization.scan.failedChecks += 1;
                if (authorization.scan.failedChecks < SCAN_FAILED_CHECKS) return;
              }
              this.#stopAuthorization();
              this.#notice(authorization.owner, {
                kind: "scan_failed",
                origin: authorization.origin,
                plugin: authorization.plugin,
                workspace: authorization.workspace,
                scan: "failed",
                ...(authorization.scan.step
                  ? { scanStep: authorization.scan.step }
                  : {}),
                reason: failureReason(error),
              });
            })
          )
        )
      ),
      Effect.ignore,
      Effect.ensuring(
        Effect.sync(() => {
          if (this.#checking === authorization) this.#checking = null;
          this.#invalidateCatalogs();
        })
      )
    );
  }

  #checkNow(): void {
    const authorization = this.#authorization;
    // A scan is asked at the interval its platform gave: asked sooner, Lark and Feishu throttle it.
    if (
      authorization &&
      !authorization.scan &&
      this.#ctx.now() < authorization.expiresAt
    )
      this.#ctx.runner.fork(this.#check(authorization));
    // A shown still.fail plugin page checks again when the user returns from pasting the connect line.
    for (const topic of this.#ctx.kernel.store.liveTopics()) {
      if (topic.topic !== "pluginStations") continue;
      this.#stationsChanged(topic.workspace as string, topic.plugin as string);
    }
  }

  #stopAuthorization(): void {
    if (this.#checker) this.#ctx.runner.interrupt(this.#checker);
    this.#checker = null;
    if (this.#authorization) {
      this.#authorization = null;
      this.#invalidateCatalogs();
    }
  }

  /**
   * Stops an install or reconnect of `target` under way; a reconnect's authorization is let go on the server too.
   * When `state` is given, only that specific authorization is cancelled so a stale open failure cannot abort a
   * newer request or authorization for the same plugin.
   */
  #cancel(target: Target, state?: string): void {
    if (state !== undefined) {
      const a = this.#authorization;
      if (
        a &&
        a.workspace === target.workspace &&
        a.plugin === target.plugin &&
        a.state === state
      ) {
        if (a.operation === "reauthorize") this.#letGo(target, a.state);
        this.#stopAuthorization();
        this.#invalidateCatalogs();
      }
      return;
    }
    const key = targetKey(target.workspace, target.plugin);
    const request = this.#requests.get(key);
    if (request && request.operation !== "uninstall") {
      this.#requests.delete(key);
      if (request.fiber) this.#ctx.runner.interrupt(request.fiber);
    }
    const a = this.#authorization;
    if (a && a.workspace === target.workspace && a.plugin === target.plugin) {
      if (a.operation === "reauthorize") this.#letGo(target, a.state);
      this.#stopAuthorization();
    }
    this.#invalidateCatalogs();
  }

  /** Lets an operation's authorization go on the server, whoever waits (nothing does). */
  #letGo(target: Target, state: string): void {
    const ctx = this.#ctx;
    ctx.runner.fork(
      ctx.session.account().pipe(
        Effect.flatMap((account) =>
          ctx.api.request(
            account,
            "POST",
            route`/v1/comma/workspaces/${target.workspace}/plugins/${target.plugin}/personal-sources/cancel`,
            cancelledSchema,
            { state }
          )
        ),
        Effect.ignore
      )
    );
  }

  #uninstall(owner: ClientId, target: Target): Effect.Effect<null, CoreError> {
    const key = targetKey(target.workspace, target.plugin);
    if (this.#requests.get(key)?.operation === "uninstall") return Effect.succeed(null);
    this.#cancel(target);
    return this.#ctx.session.account().pipe(
      Effect.flatMap((account) => {
        const request: Request = { ...target, operation: "uninstall", fiber: null };
        this.#requests.set(key, request);
        this.#invalidateCatalogs();
        return this.#ctx.api
          .request(
            account,
            "DELETE",
            route`/v1/comma/workspaces/${target.workspace}/plugins/${target.plugin}`,
            pluginSchema
          )
          .pipe(
            Effect.tap((plugin) =>
              Effect.sync(() => this.#keepPlugin(account, target.workspace, plugin))
            ),
            Effect.tapError((error) =>
              Effect.sync(() =>
                this.#notice(owner, {
                  kind: "uninstall_failed",
                  origin: "plugins",
                  plugin: target.plugin,
                  workspace: target.workspace,
                  failure: {
                    code: error.code,
                    ...(error.status === undefined ? {} : { status: error.status }),
                  },
                })
              )
            ),
            Effect.ensuring(
              Effect.sync(() => {
                if (this.#requests.get(key) === request) this.#requests.delete(key);
                this.#invalidateCatalogs();
              })
            )
          );
      }),
      Effect.as(null)
    );
  }

  // ── personal sources ──

  #sourcesState(workspace: string, plugin: string): SourcesState {
    const key = targetKey(workspace, plugin);
    let state = this.#sources.get(key);
    if (!state) {
      state = { error: null, confirmation: null, pending: null };
      this.#sources.set(key, state);
    }
    return state;
  }

  #sourcesTopic(workspace: string, plugin: string): Topic {
    return { topic: "pluginSources", workspace, plugin };
  }

  #setSources(workspace: string, plugin: string, change: Partial<SourcesState>): void {
    Object.assign(this.#sourcesState(workspace, plugin), change);
    this.#ctx.kernel.store.invalidate(this.#sourcesTopic(workspace, plugin));
  }

  #sourcesValue(workspace: string, plugin: string): PluginSourcesValue {
    const account = this.#ctx.session.current();
    const kept =
      account?.doc<PluginSourcesValue["sources"]>(sourcesDoc(workspace, plugin))
        ?.value ?? null;
    return { sources: kept, ...this.#sourcesState(workspace, plugin) };
  }

  /** A reconnect finished: the plugin's connections are read again where a page shows them. */
  #sourcesChanged(target: Target): void {
    const topic = this.#sourcesTopic(target.workspace, target.plugin);
    if (this.#live.live(topic))
      this.#live.run(topic, this.#readSources(target.workspace, target.plugin));
  }

  /** Reads a plugin's connections; a confirmation waiting on the read, and what was pending, end with it. */
  #readSources(workspace: string, plugin: string): Effect.Effect<void> {
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.scheduler.ask(
          API_LANE,
          `${account.dbName}:${sourcesDoc(workspace, plugin)}`,
          Priority.shown,
          ctx.api
            .request(
              account,
              "GET",
              route`/v1/comma/workspaces/${workspace}/plugins/${plugin}/personal-sources`,
              pluginPersonalSourcesSchema
            )
            .pipe(
              Effect.tap((result) =>
                Effect.sync(() => {
                  if (
                    !account.putDoc(
                      sourcesDoc(workspace, plugin),
                      result.sources,
                      ctx.now()
                    )
                  )
                    return;
                  this.#setSources(workspace, plugin, {
                    error: null,
                    confirmation: null,
                    pending: null,
                  });
                })
              ),
              Effect.tapError(() =>
                Effect.sync(() => {
                  if (!account.closed)
                    this.#setSources(workspace, plugin, {
                      error: "load_failed",
                      confirmation: null,
                      pending: null,
                    });
                })
              ),
              Effect.asVoid
            )
        )
      ),
      Effect.ignore
    );
  }

  #prepare(
    target: Target,
    toolkit: string,
    accountId: string,
    mode?: string
  ): Effect.Effect<null, CoreError> {
    const { workspace, plugin } = target;
    if (this.#sourcesState(workspace, plugin).pending) return Effect.succeed(null);
    this.#setSources(workspace, plugin, {
      pending: { type: "prepare", accountId },
      error: null,
    });
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.api
          .request(
            account,
            "POST",
            route`/v1/comma/workspaces/${workspace}/plugins/${plugin}/personal-sources/prepare`,
            pluginAccountConfirmationSchema,
            { toolkit, connection_id: accountId, ...(mode ? { mode } : {}) }
          )
          .pipe(
            Effect.tap((confirmation) =>
              Effect.sync(() =>
                this.#setSources(workspace, plugin, { confirmation, pending: null })
              )
            ),
            Effect.tapError((error) =>
              Effect.sync(() =>
                this.#setSources(workspace, plugin, {
                  error:
                    error.code === "member_account_not_personal"
                      ? "not_personal"
                      : "confirm_failed",
                  pending: null,
                })
              )
            )
          )
      ),
      Effect.as(null)
    );
  }

  #removeAccount(
    target: Target,
    toolkit: string,
    accountId: string
  ): Effect.Effect<null, CoreError> {
    const { workspace, plugin } = target;
    if (this.#sourcesState(workspace, plugin).pending) return Effect.succeed(null);
    this.#cancelConfirmation(workspace, plugin);
    this.#setSources(workspace, plugin, {
      pending: { type: "remove", accountId },
      error: null,
    });
    const ctx = this.#ctx;
    const query = toolkit ? `?toolkit=${encodeURIComponent(toolkit)}` : "";
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.api
          .request(
            account,
            "DELETE",
            `${route`/v1/comma/workspaces/${workspace}/plugins/${plugin}/personal-sources/accounts/${accountId}`}${query}`,
            pluginRemovedAccountSchema
          )
          .pipe(
            Effect.flatMap(() => this.#readSources(workspace, plugin)),
            Effect.tapError(() =>
              Effect.sync(() =>
                this.#setSources(workspace, plugin, {
                  error: "remove_failed",
                  pending: null,
                })
              )
            )
          )
      ),
      Effect.as(null)
    );
  }

  #confirm(target: Target): Effect.Effect<null, CoreError> {
    const { workspace, plugin } = target;
    const state = this.#sourcesState(workspace, plugin);
    const confirmation = state.confirmation;
    if (!confirmation || state.pending) return Effect.succeed(null);
    this.#setSources(workspace, plugin, { pending: { type: "confirm" }, error: null });
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.api
          .request(
            account,
            "POST",
            route`/v1/comma/workspaces/${workspace}/plugins/${plugin}/personal-sources/confirm`,
            pluginConfirmedAccountSchema,
            { state: confirmation.state }
          )
          .pipe(
            // Its panel and pending state last until the connections read again replace them.
            Effect.flatMap(() => this.#readSources(workspace, plugin)),
            Effect.tapError((error) =>
              Effect.sync(() =>
                this.#setSources(workspace, plugin, {
                  error:
                    error.code === "member_account_not_personal"
                      ? "not_personal"
                      : "confirm_failed",
                  pending: null,
                })
              )
            )
          )
      ),
      Effect.as(null)
    );
  }

  #mcpServersValue(workspace: string): McpServersValue {
    return this.#mcpServers.get(workspace) ?? { servers: null, error: null };
  }

  #setMcpServers(workspace: string, value: McpServersValue): void {
    this.#mcpServers.set(workspace, value);
    this.#ctx.kernel.store.invalidate({ topic: "mcpServers", workspace });
  }

  #acceptMcpServers(
    workspace: string,
    { servers, organization_servers }: z.infer<typeof mcpServersSchema>
  ): void {
    this.#setMcpServers(workspace, {
      servers,
      error: null,
      ...(organization_servers ? { organizationServers: organization_servers } : {}),
    });
  }

  #readMcpServers(workspace: string): Effect.Effect<void> {
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.flatMap((account) => {
        const writes = this.#mcpServerWrites.get(workspace) ?? 0;
        const current = () =>
          !account.closed && (this.#mcpServerWrites.get(workspace) ?? 0) === writes;
        return ctx.api
          .request(
            account,
            "GET",
            route`/v1/comma/workspaces/${workspace}/mcp-servers`,
            mcpServersSchema
          )
          .pipe(
            Effect.tap((answer) =>
              Effect.sync(() => {
                if (current()) this.#acceptMcpServers(workspace, answer);
              })
            ),
            Effect.tapError(() =>
              Effect.sync(() => {
                if (current())
                  this.#setMcpServers(workspace, {
                    ...this.#mcpServersValue(workspace),
                    error: "load_failed",
                  });
              })
            ),
            Effect.asVoid
          );
      }),
      Effect.ignore
    );
  }

  /** Reads the list until a sign-in in the browser has finished (the server connects the server by itself then). */
  #awaitMcpAuthorization(workspace: string) {
    const waiting = () =>
      this.#mcpServersValue(workspace).servers?.some(
        (row) => row.status === "needs_authorization"
      ) === true;
    return Effect.sleep(CHECK_EVERY_MS).pipe(
      Effect.andThen(this.#readMcpServers(workspace)),
      Effect.repeat({ while: waiting }),
      Effect.timeout(MCP_AUTHORIZATION_MS),
      Effect.ignore
    );
  }

  /** A change the server answers with the new list; a read afterwards shows what a failed one did all the same. */
  #changeMcpServers(
    workspace: string,
    method: "POST" | "PATCH" | "DELETE",
    path: string,
    body?: unknown
  ): Effect.Effect<{ authorizationUrl?: string }, CoreError> {
    const ctx = this.#ctx;
    const topic = { topic: "mcpServers", workspace };
    const fence = () =>
      this.#mcpServerWrites.set(
        workspace,
        (this.#mcpServerWrites.get(workspace) ?? 0) + 1
      );
    fence();
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.api
          .request(
            account,
            method,
            path,
            mcpServersSchema,
            body,
            MCP_CONNECT_TIMEOUT_MS
          )
          .pipe(
            Effect.tap((answer) =>
              Effect.sync(() => {
                fence();
                if (account.closed) return;
                const organizationServers =
                  this.#mcpServersValue(workspace).organizationServers;
                const refreshOrganization =
                  answer.organization_servers === undefined &&
                  organizationServers !== undefined;
                this.#acceptMcpServers(workspace, {
                  ...answer,
                  organization_servers:
                    answer.organization_servers ?? organizationServers,
                });
                if (!this.#live.live(topic)) return;
                // The older binding writes only return the Group list.
                if (refreshOrganization) {
                  const read = this.#readMcpServers(workspace);
                  this.#live.run(
                    topic,
                    answer.authorizationUrl
                      ? read.pipe(
                          Effect.andThen(this.#awaitMcpAuthorization(workspace))
                        )
                      : read
                  );
                } else if (answer.authorizationUrl) {
                  this.#live.run(topic, this.#awaitMcpAuthorization(workspace));
                }
              })
            ),
            Effect.tapError(() =>
              Effect.sync(() => {
                fence();
                if (!account.closed && this.#live.live(topic))
                  this.#live.run(topic, this.#readMcpServers(workspace));
              })
            )
          )
      ),
      Effect.map(({ authorizationUrl }) =>
        authorizationUrl ? { authorizationUrl } : {}
      )
    );
  }

  #toolGroupsValue(workspace: string, plugin: string): PluginToolGroupsValue {
    return (
      this.#toolGroups.get(targetKey(workspace, plugin)) ?? {
        groups: null,
        error: null,
        pending: null,
      }
    );
  }

  #setToolGroups(
    workspace: string,
    plugin: string,
    change: Partial<PluginToolGroupsValue>
  ): void {
    const was = this.#toolGroupsValue(workspace, plugin);
    // A save's answer lists all groups again: those that did not change stay as they were.
    this.#toolGroups.set(
      targetKey(workspace, plugin),
      share(was, { ...was, ...change })
    );
    this.#ctx.kernel.store.invalidate({ topic: "pluginToolGroups", workspace, plugin });
  }

  /** Reads a plugin's tool groups and which are on. */
  #readToolGroups(workspace: string, plugin: string): Effect.Effect<void> {
    const ctx = this.#ctx;
    const key = targetKey(workspace, plugin);
    return ctx.session.account().pipe(
      Effect.flatMap((account) => {
        // An answer to a read a change overtook says what was there before that change.
        const writes = this.#toolGroupWrites.get(key) ?? 0;
        const current = () =>
          !account.closed && (this.#toolGroupWrites.get(key) ?? 0) === writes;
        return ctx.api
          .request(
            account,
            "GET",
            route`/v1/comma/workspaces/${workspace}/plugins/${plugin}/tool-groups`,
            pluginToolGroupsSchema
          )
          .pipe(
            Effect.tap(({ groups }) =>
              Effect.sync(() => {
                if (current())
                  this.#setToolGroups(workspace, plugin, { groups, error: null });
              })
            ),
            Effect.tapError(() =>
              Effect.sync(() => {
                if (current())
                  this.#setToolGroups(workspace, plugin, { error: "load_failed" });
              })
            ),
            Effect.asVoid
          );
      }),
      Effect.ignore
    );
  }

  /** Turns one tool group on or off; another change of the same plugin under way makes this one nothing. */
  #setToolGroup(
    target: Target,
    group: string,
    enabled: boolean
  ): Effect.Effect<null, CoreError> {
    const { workspace, plugin } = target;
    if (this.#toolGroupsValue(workspace, plugin).pending) return Effect.succeed(null);
    const key = targetKey(workspace, plugin);
    const fence = () =>
      this.#toolGroupWrites.set(key, (this.#toolGroupWrites.get(key) ?? 0) + 1);
    fence();
    this.#setToolGroups(workspace, plugin, { pending: group, error: null });
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.api
          .request(
            account,
            "PUT",
            route`/v1/comma/workspaces/${workspace}/plugins/${plugin}/tool-groups/${group}`,
            pluginToolGroupsSchema,
            { enabled }
          )
          .pipe(
            Effect.tap(({ groups }) =>
              Effect.sync(() => {
                fence();
                if (!account.closed)
                  this.#setToolGroups(workspace, plugin, { groups, pending: null });
              })
            ),
            Effect.tapError(() =>
              Effect.sync(() => {
                fence();
                if (account.closed) return;
                this.#setToolGroups(workspace, plugin, {
                  error: "save_failed",
                  pending: null,
                });
                // The change may have been made all the same: what a page shows is read again.
                const topic = { topic: "pluginToolGroups", workspace, plugin };
                if (this.#live.live(topic))
                  this.#live.run(topic, this.#readToolGroups(workspace, plugin));
              })
            )
          )
      ),
      Effect.as(null)
    );
  }

  #stationsValue(workspace: string, plugin: string): PluginStationsValue {
    return (
      this.#stations.get(targetKey(workspace, plugin)) ?? {
        stations: null,
        error: null,
        pending: null,
      }
    );
  }

  #setStations(
    workspace: string,
    plugin: string,
    change: Partial<PluginStationsValue>
  ): void {
    const was = this.#stationsValue(workspace, plugin);
    this.#stations.set(
      targetKey(workspace, plugin),
      share(was, { ...was, ...change }, TOPIC_SPECS.pluginStations ?? null)
    );
    this.#ctx.kernel.store.invalidate({ topic: "pluginStations", workspace, plugin });
  }

  /** What a page shows of a plugin's stations is read again, where one shows them. */
  #stationsChanged(workspace: string, plugin: string): void {
    const topic = { topic: "pluginStations", workspace, plugin };
    if (this.#live.live(topic)) this.#watchStations(workspace, plugin);
  }

  /** Replaces any active watcher for `(workspace, plugin)` with one fresh read + pending poll. */
  #watchStations(workspace: string, plugin: string): void {
    const topic = { topic: "pluginStations", workspace, plugin };
    this.#stationWatchers.run(topic, this.#followStations(workspace, plugin));
  }

  /**
   * Reads `pluginStations` once, and while any listed station is still waiting for its connect
   * line to be pasted (`connectedAt === null`), polls every 2 s for up to 10 minutes so the
   * page updates automatically once the station connects.
   */
  #followStations(workspace: string, plugin: string): Effect.Effect<void> {
    const waiting = () =>
      this.#stationsValue(workspace, plugin).stations?.some(
        (station) => station.connectedAt === null
      ) === true;
    return this.#readStations(workspace, plugin).pipe(
      Effect.andThen(
        Effect.suspend(() =>
          waiting()
            ? Effect.sleep(CHECK_EVERY_MS).pipe(
                Effect.andThen(this.#readStations(workspace, plugin)),
                Effect.repeat({ while: waiting }),
                Effect.timeout(STATION_CONNECT_MS),
                Effect.ignore
              )
            : Effect.void
        )
      )
    );
  }

  #stationsOf(answer: z.infer<typeof pluginStationsSchema>) {
    return answer.stations.map((s) => {
      const name = s.name ?? null;
      // A station from before it said its workspace connected as `<workspace> · <station>`.
      const parts = s.workspace ? null : (name?.split(" · ") ?? null);
      const said = parts && parts.length > 1 ? parts : null;
      return {
        id: s.id,
        name,
        connected: s.connected,
        connectedAt:
          typeof s.connected_at === "number"
            ? DateTime.formatIso(DateTime.makeUnsafe(s.connected_at))
            : (s.connected_at ?? null),
        workspace: s.workspace?.name ?? said?.[0] ?? name,
        emoji: s.workspace?.emoji ?? null,
        station: s.workspace
          ? (s.workspace.station ?? null)
          : (said?.slice(1).join(" · ") ?? null),
        stationCount: s.workspace?.station_count ?? null,
        ...(s.workspace?.stations !== undefined
          ? { stations: s.workspace.stations }
          : {}),
        ...(s.task_models !== undefined ? { taskModels: s.task_models } : {}),
      };
    });
  }

  /** Reads the still.fail stations a plugin connected. */
  #readStations(workspace: string, plugin: string): Effect.Effect<void> {
    const ctx = this.#ctx;
    const key = targetKey(workspace, plugin);
    return ctx.session.account().pipe(
      Effect.flatMap((account) => {
        // An answer to a read a disconnect overtook says what was there before it.
        const writes = this.#stationWrites.get(key) ?? 0;
        const current = () =>
          !account.closed && (this.#stationWrites.get(key) ?? 0) === writes;
        return ctx.api
          .request(
            account,
            "GET",
            route`/v1/comma/workspaces/${workspace}/plugins/${plugin}/stillfail-stations`,
            pluginStationsSchema
          )
          .pipe(
            Effect.tap((answer) =>
              Effect.sync(() => {
                if (current())
                  this.#setStations(workspace, plugin, {
                    stations: this.#stationsOf(answer),
                    error: null,
                  });
              })
            ),
            Effect.tapError(() =>
              Effect.sync(() => {
                if (current())
                  this.#setStations(workspace, plugin, { error: "load_failed" });
              })
            ),
            Effect.asVoid
          );
      }),
      Effect.ignore
    );
  }

  /** Disconnects one station; another disconnect of the same plugin under way makes this one nothing. */
  #disconnectStation(target: Target, station: string): Effect.Effect<null, CoreError> {
    const { workspace, plugin } = target;
    if (this.#stationsValue(workspace, plugin).pending) return Effect.succeed(null);
    const key = targetKey(workspace, plugin);
    const fence = () =>
      this.#stationWrites.set(key, (this.#stationWrites.get(key) ?? 0) + 1);
    fence();
    this.#setStations(workspace, plugin, { pending: station, error: null });
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.api
          .request(
            account,
            "DELETE",
            route`/v1/comma/workspaces/${workspace}/plugins/${plugin}/stillfail-stations/${station}`,
            pluginStationsSchema
          )
          .pipe(
            Effect.tap((answer) =>
              Effect.sync(() => {
                fence();
                if (!account.closed) {
                  const next = this.#stationsOf(answer);
                  this.#setStations(workspace, plugin, {
                    stations: next,
                    pending: null,
                  });
                  if (!next.some((s) => s.connectedAt === null))
                    this.#stationWatchers.stop({
                      topic: "pluginStations",
                      workspace,
                      plugin,
                    });
                }
              })
            ),
            Effect.tapError(() =>
              Effect.sync(() => {
                fence();
                if (account.closed) return;
                this.#setStations(workspace, plugin, {
                  error: "disconnect_failed",
                  pending: null,
                });
                // It may have gone all the same: what a page shows is read again.
                this.#stationsChanged(workspace, plugin);
              })
            )
          )
      ),
      Effect.as(null)
    );
  }

  #cancelConfirmation(workspace: string, plugin: string): void {
    const state = this.#sources.get(targetKey(workspace, plugin));
    const active = state?.confirmation;
    if (!state || !active) return;
    this.#setSources(workspace, plugin, { confirmation: null });
    this.#letGo({ workspace, plugin }, active.state);
  }
}

export { topicKey };
