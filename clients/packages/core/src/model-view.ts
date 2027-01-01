// What Settings › Model & API shows, worked out from the catalog and the profiles: the Add profile tiles for this
// catalog, each profile's plan meters and the models it can serve, and for each model the profiles an Agent's requests
// may run on. Pure: models.ts publishes it with each change.
import type {
  CatalogModel,
  CloudTaskModel,
  ModelCatalog,
  ModelProfile,
  ModelProtocol,
  ProviderPreset,
  QuotaMeter,
  SandboxTaskRun,
  ShownModel,
  ShownProfile,
  TaskModelSelection,
} from "./contract.ts";
import { SANDBOX_TASK_RUNTIMES } from "./contract.ts";

/** The runs a new sandbox offers in the task picker, in its selection order. */
export function sandboxTaskRuns(
  profiles: readonly ShownProfile[] | null,
  models: readonly ShownModel[],
  lent: readonly string[] | undefined
): SandboxTaskRun[] {
  const subscriptions =
    profiles?.filter((profile) => profile.subscription && profile.usable) ?? [];
  return SANDBOX_TASK_RUNTIMES.flatMap((runtime): SandboxTaskRun[] => {
    const accounts = subscriptions.filter((profile) => profile.source === runtime);
    if (accounts.length === 0) {
      return lent && !lent.includes(runtime) ? [] : [{ runtime }];
    }
    return accounts.flatMap((account) => {
      const run = {
        runtime,
        accountId: account.id,
        accountName: account.name ?? account.email ?? runtime,
      };
      return [
        run,
        ...models
          .filter(
            (model) => model.listed !== false && model.serving.includes(account.id)
          )
          .map((model) => ({
            ...run,
            model: model.id,
            modelName: model.name,
            ...(model.family ? { modelFamily: model.family } : {}),
            ...(model.efforts.length > 0 ? { efforts: model.efforts } : {}),
          })),
      ];
    });
  });
}

/** The choices for a cloud Task, with the Workspace's default first. */
export function cloudTaskModels(
  models: readonly CatalogModel[],
  selection: TaskModelSelection | undefined,
  team: boolean
): CloudTaskModel[] {
  const preferred = selection?.kind === "catalog" ? selection.model : undefined;
  const visible = team
    ? models
    : models.filter((model) => model.listed !== false || model.id === preferred);
  const choices: CloudTaskModel[] = visible.map(
    ({ id, name, vendor, family, efforts }) => ({
      id,
      name,
      vendor,
      ...(family ? { family } : {}),
      ...(efforts.length > 0 ? { efforts } : {}),
    })
  );
  const builtin: CloudTaskModel = team ? { id: null, explicit: true } : { id: null };
  const builtinFirst =
    selection?.kind === "builtin" ||
    (team && selection?.kind === "catalog" && !choices.some((m) => m.id === preferred));
  return [
    ...(builtinFirst ? [builtin] : []),
    ...choices.filter((model) => model.id === preferred),
    ...choices.filter((model) => model.id !== preferred),
    ...(team && selection?.kind === "catalog" && !builtinFirst ? [builtin] : []),
  ];
}

const groups: ProviderPreset["group"][] = [
  "labs",
  "china",
  "gateways",
  "cloud",
  "inference",
  "local",
];

/**
 * Plans that sign in on the web with a device code. OpenCode Go signs in with an OpenCode account, and the server
 * keeps its token as the Profile's key (renewing it before it runs out).
 */
export const DEVICE_SIGN_IN = new Set([
  "codex",
  "grok",
  "kimi-code",
  "github-copilot",
  "opencode-go",
]);

const preset = (
  group: ProviderPreset["group"],
  id: string,
  brand: string,
  extra: Partial<ProviderPreset> = {}
): ProviderPreset => ({ id, group, brand, keySource: id, ...extra });

const knownPresets: readonly ProviderPreset[] = [
  preset("labs", "openai", "openai", { subscriptionSource: "codex" }),
  preset("labs", "anthropic", "anthropic", { subscriptionSource: "claude" }),
  preset("labs", "google", "google"),
  preset("labs", "xai", "xai", { subscriptionSource: "grok" }),
  preset("labs", "mistral", "mistral"),
  preset("china", "deepseek", "deepseek"),
  preset("china", "qwen", "qwen"),
  preset("china", "moonshotai", "kimi", { subscriptionSource: "kimi-code" }),
  preset("china", "zai", "zai"),
  preset("china", "minimax", "minimax"),
  preset("china", "xiaomi", "xiaomi"),
  preset("china", "ant-ling", "ant-ling"),
  preset("china", "qwen-cn", "qwen"),
  preset("china", "moonshotai-cn", "kimi"),
  preset("china", "zai-coding-cn", "zai"),
  preset("china", "minimax-cn", "minimax"),
  preset("gateways", "openrouter", "openrouter"),
  {
    id: "github-copilot",
    group: "gateways",
    brand: "github-copilot",
    subscriptionSource: "github-copilot",
  },
  preset("gateways", "vercel-ai-gateway", "vercel"),
  preset("gateways", "opencode", "opencode"),
  preset("gateways", "opencode-go", "opencode", {
    subscriptionSource: "opencode-go",
    keyUsesPlan: true,
  }),
  preset("gateways", "cloudflare-ai-gateway", "cloudflare"),
  preset("cloud", "azure-openai", "azure", { baseUrl: true }),
  preset("inference", "groq", "groq"),
  preset("inference", "together", "together"),
  preset("inference", "fireworks", "fireworks"),
  preset("inference", "cerebras", "cerebras"),
  preset("inference", "huggingface", "huggingface"),
  preset("inference", "nvidia", "nvidia"),
  preset("inference", "baseten", "baseten"),
  preset("inference", "cloudflare-workers-ai", "cloudflare"),
  // The backend reaches these over the internet. A server on the person's own
  // computer is a station's: configured as a Local model in Settings › Model & API
  // in the desktop app.
  preset("local", "ollama", "ollama", {
    keySource: "custom",
    name: "Ollama",
    baseUrl: true,
    keyOptional: true,
    discover: {
      protocol: "chat_completions",
      placeholder: "https://ollama.example.com/v1",
    },
  }),
  preset("local", "custom", "custom", {
    baseUrl: true,
    keyOptional: true,
    discover: { placeholder: "https://api.example.com/v1" },
  }),
];

/**
 * The tiles to offer for this catalog: known presets trimmed to the sources the catalog has, then any source the
 * catalog adds that this list does not know yet, so a new backend source is reachable without a client release.
 */
export function catalogPresets(catalog: ModelCatalog | null): ProviderPreset[] {
  const sources = catalog?.sources ?? {};
  const has = (source: string | undefined) => !!source && source in sources;
  const signIn = (source: string | undefined) =>
    source && DEVICE_SIGN_IN.has(source) ? { deviceSignIn: true } : {};
  const known = knownPresets.flatMap((entry): ProviderPreset[] => {
    const keySource = has(entry.keySource) ? entry.keySource : undefined;
    const subscriptionSource = has(entry.subscriptionSource)
      ? entry.subscriptionSource
      : undefined;
    if (!keySource && !subscriptionSource) return [];
    const { keySource: _key, subscriptionSource: _subscription, ...rest } = entry;
    return [
      {
        ...rest,
        ...(keySource && sources[keySource]?.endpoint_required
          ? { baseUrl: true }
          : {}),
        ...(keySource ? { keySource } : {}),
        ...(subscriptionSource ? { subscriptionSource } : {}),
        ...signIn(subscriptionSource),
      },
    ];
  });
  const covered = new Set(
    knownPresets.flatMap((entry) => [entry.keySource, entry.subscriptionSource])
  );
  const added = Object.entries(sources)
    .filter(([id]) => !covered.has(id))
    .map(
      ([id, source]): ProviderPreset => ({
        id,
        group: "gateways",
        brand: id,
        ...(source.kind === "subscription"
          ? { subscriptionSource: id, ...signIn(id) }
          : {
              keySource: id,
              ...(source.endpoint_required || source.base_url === null
                ? { baseUrl: true }
                : {}),
            }),
      })
    );
  const order = (entry: ProviderPreset) => groups.indexOf(entry.group);
  return [...known, ...added].toSorted((a, b) => order(a) - order(b));
}

/** Plans the cloud no longer serves, by the tile of the provider that offered them. */
const retiredPlans: Record<string, string> = { gemini: "google" };

/** The tile a profile was added from. */
const presetForSource = (presets: readonly ProviderPreset[], source: string) =>
  presets.find((entry) => entry.id === source) ??
  presets.find(
    (entry) => entry.keySource === source || entry.subscriptionSource === source
  ) ??
  presets.find((entry) => entry.id === retiredPlans[source]);

const isSubscription = (account: ModelProfile) =>
  account.credential_kind === "subscription_oauth";

/** The two plan windows a profile row shows, from the provider's period name. */
function windowKind(period: string): QuotaMeter["window"] | undefined {
  const value = period.trim().toLowerCase();
  if (["5h", "five_hour", "short", "primary", "session"].includes(value)) return "5h";
  if (["week", "weekly", "7d", "seven_day", "secondary"].includes(value)) return "week";
  return undefined;
}

const meterOrder: Record<QuotaMeter["window"], number> = { "5h": 0, week: 1, model: 2 };

/** A one-model week's model as people know it: `fable` is Fable. */
const modelName = (model: string) => model.charAt(0).toUpperCase() + model.slice(1);

/**
 * The account's two windows, then the weeks a model has to itself under them (Claude's Fable). Other one-model
 * windows (Gemini's, a window per model) are not metered on the row.
 */
function quotaMeters(account: ModelProfile): QuotaMeter[] {
  const meters: QuotaMeter[] = [];
  for (const window of account.quota?.windows ?? []) {
    const period = windowKind(window.period);
    const model = window.model?.trim();
    if (!period || window.remaining_percent == null) continue;
    if (model && (period !== "week" || account.source !== "claude")) continue;
    const kind = model ? "model" : period;
    if (
      meters.some(
        (meter) =>
          meter.window === kind &&
          meter.model === (model ? modelName(model) : undefined)
      )
    )
      continue;
    meters.push({
      window: kind,
      percent: Math.max(0, Math.min(100, Math.round(window.remaining_percent))),
      ...(window.reset_at ? { resetAt: window.reset_at } : {}),
      ...(model ? { model: modelName(model) } : {}),
    });
  }
  return meters.toSorted((a, b) => meterOrder[a.window] - meterOrder[b.window]);
}

/** Subscription plans whose requests use the Responses protocol. */
const responsesPlans = new Set(["codex", "grok"]);

const wireProtocols: Record<string, ModelProtocol> = {
  anthropic_messages: "anthropic",
  openai_completions: "chat_completions",
  openai_responses: "responses",
};

/**
 * The request id this profile sends for the model, if it can serve the model, whether or not it is turned off for the
 * profile. A Custom endpoint, such as TokenDance, serves the catalog models it listed when it was connected, under
 * their catalog ids.
 */
export function servableRoute(
  model: CatalogModel,
  account: ModelProfile,
  sources: ModelCatalog["sources"] | undefined
): { model: string; protocol: ModelProtocol } | undefined {
  if (account.source !== "custom") {
    const listedOnly = !model.routes[account.source];
    const route = model.routes[account.source] ?? model.listed_routes?.[account.source];
    if (!route) return undefined;
    // A plan's requests keep one wire protocol; one that does not speak
    // Responses cannot run a Responses-only model, as on GitHub Copilot.
    if (
      isSubscription(account) &&
      route.protocol === "responses" &&
      !responsesPlans.has(account.source)
    )
      return undefined;
    // A key on the reader's own endpoint speaks the one protocol chosen for it.
    const own = wireProtocols[account.connection?.protocol ?? ""];
    if (sources?.[account.source]?.endpoint_required && own && own !== route.protocol)
      return undefined;
    // Additive-only: baseline `routes` stay servable; a `listed_routes` entry
    // requires a subscription account whose discovered `models` includes it.
    if (!listedOnly) return route;
    if (!isSubscription(account)) return undefined;
    const listed = account.models ?? [];
    if (listed.length === 0) return undefined;
    if (model.in_catalog === false)
      return listed.includes(route.model) ? route : undefined;
    const key = modelKey(route.model);
    return listed.some((id) => id === route.model || modelKey(id) === key)
      ? route
      : undefined;
  }
  const protocol = wireProtocols[account.connection?.protocol ?? ""];
  return protocol && account.models?.includes(model.id)
    ? { model: model.id, protocol }
    : undefined;
}

/**
 * What a model is, however a source spells it: the server's shared logic (systems/profiles `model_key`). A router's
 * `vendor/` prefix, a Vertex `@date`, a Bedrock region and `-v1:0` and a release date do not make another model.
 */
export function modelKey(spelled: string): string {
  const id = spelled.trim().toLowerCase();
  const at = id.indexOf("[");
  const context = at >= 0 ? id.slice(at) : "";
  let m = (at >= 0 ? id.slice(0, at) : id).split("/").pop() ?? "";
  m = m.split("@")[0] ?? "";
  for (;;) {
    const dot = m.indexOf(".");
    if (dot < 0) break;
    const head = m.slice(0, dot);
    const rest = m.slice(dot + 1);
    if (!/^[a-z]+$/.test(head) || rest === "") break;
    m = rest;
  }
  const v = m.lastIndexOf("-v");
  if (v >= 0 && /^\d+:\d+$/.test(m.slice(v + 2))) m = m.slice(0, v);
  const parts = m.split("-");
  const n = parts.length;
  if (n > 1 && /^\d{8}$/.test(parts[n - 1] ?? "")) m = parts.slice(0, n - 1).join("-");
  else if (
    n > 3 &&
    /^\d{4}$/.test(parts[n - 3] ?? "") &&
    /^\d{2}$/.test(parts[n - 2] ?? "") &&
    /^\d{2}$/.test(parts[n - 1] ?? "")
  )
    m = parts.slice(0, n - 3).join("-");
  return m + context;
}

/** Whether an Agent's requests can run on this profile: it is on and, for a subscription, signed in. */
const usable = (account: ModelProfile) =>
  !account.disabled &&
  (!isSubscription(account) || ["active", "connected"].includes(account.status));

/** Whether a plan's sign-in ended: it serves nothing, on or off, until the person signs in again. */
export const signInLapsed = (account: ModelProfile) =>
  isSubscription(account) &&
  !["active", "connected", "checking"].includes(account.status);

const isTokenDance = (account: ModelProfile) =>
  account.source === "custom" &&
  !!account.connection?.endpoint?.startsWith("https://tokendance.space/");

/** The fixed protocol of each subscription pool and the vendor for older catalogs. */
const planProtocols: Readonly<Record<string, ModelProtocol>> = {
  codex: "responses",
  claude: "anthropic",
  grok: "responses",
  "kimi-code": "anthropic",
  "github-copilot": "chat_completions",
};

const planVendors: Readonly<Record<string, string>> = {
  codex: "openai",
  claude: "anthropic",
  grok: "xai",
  "kimi-code": "kimi",
  "github-copilot": "github-copilot",
};

function addCatalogModelKey(keys: Set<string>, id: string): void {
  const key = modelKey(id);
  keys.add(key);
  keys.add(key.replace(/(?<=\d)\.(?=\d)/g, "-"));
}

/** The catalog's models and the additional model ids that Profiles list. */
function choosable(
  catalog: ModelCatalog | null,
  profiles: readonly ModelProfile[]
): CatalogModel[] {
  const models = catalog?.models ?? [];
  const known = new Set(models.map((model) => model.id));
  const knownKeys = new Set<string>();
  for (const model of models) addCatalogModelKey(knownKeys, model.id);
  const keysBySource = new Map<string, Set<string>>();
  const own = new Map<
    string,
    CatalogModel & { listed_routes: NonNullable<CatalogModel["listed_routes"]> }
  >();

  for (const active of [true, false]) {
    for (const account of profiles) {
      if (!isSubscription(account) || !account.models?.length) continue;
      const protocol = Object.hasOwn(planProtocols, account.source)
        ? planProtocols[account.source]
        : undefined;
      if (!protocol) continue;
      let keys = keysBySource.get(account.source);
      if (!keys) {
        keys = new Set(knownKeys);
        for (const model of models) {
          for (const route of [
            model.routes[account.source],
            model.listed_routes?.[account.source],
          ]) {
            if (route) addCatalogModelKey(keys, route.model);
          }
        }
        keysBySource.set(account.source, keys);
      }

      const ready = usable(account);
      for (const id of account.models) {
        if ((ready && !account.disabled_models?.includes(id)) !== active) continue;
        if (keys.has(modelKey(id))) continue;
        const route = { model: id, protocol };
        const existing = own.get(id);
        const info = account.model_info?.[id];
        if (existing) {
          existing.listed_routes[account.source] = route;
          if (active) {
            if (existing.name === id && info?.name) existing.name = info.name;
            if (existing.efforts.length === 0 && info?.efforts?.length) {
              existing.efforts = info.efforts;
            }
            existing.listed ||= info?.listed !== false;
          }
          continue;
        }
        own.set(id, {
          id,
          name: info?.name ?? id,
          vendor:
            catalog?.sources[account.source]?.vendor ??
            planVendors[account.source] ??
            "custom",
          efforts: info?.efforts ?? [],
          listed: info?.listed !== false,
          in_catalog: false,
          routes: {},
          listed_routes: { [account.source]: route },
        });
      }
    }
  }

  const custom = new Set(
    profiles
      .filter((account) => account.source === "custom")
      .flatMap((account) => account.models ?? [])
      .filter((id) => !known.has(id) && !own.has(id))
  );
  return [
    ...models,
    ...own.values(),
    ...Array.from(custom, (id) => ({
      id,
      name: id,
      vendor: "custom",
      efforts: [],
      routes: {},
      custom: true as const,
    })),
  ];
}

export function modelsView(
  catalog: ModelCatalog | null,
  profiles: readonly ModelProfile[] | null
): {
  presets: ProviderPreset[];
  profiles: ShownProfile[] | null;
  models: ShownModel[];
} {
  const presets = catalogPresets(catalog);
  const all = profiles ?? [];
  const models = choosable(catalog, all);
  const sources = catalog?.sources;
  const shown = profiles?.map(
    (account): ShownProfile => ({
      ...account,
      subscription: isSubscription(account),
      usable: usable(account),
      preset: presetForSource(presets, account.source)?.id ?? null,
      tokenDance: isTokenDance(account),
      meters: quotaMeters(account),
      servable: models.flatMap((model) => {
        const route = servableRoute(model, account, sources);
        return route ? [{ model: model.id, request: route.model }] : [];
      }),
    })
  );
  const serving = all.filter(usable);
  return {
    presets,
    profiles: shown ?? null,
    models: models.map((model) => ({
      ...model,
      serving: serving
        .filter(
          (account) =>
            !account.disabled_models?.includes(model.id) &&
            !!servableRoute(model, account, sources)
        )
        .map((account) => account.id),
    })),
  };
}
