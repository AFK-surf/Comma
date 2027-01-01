import type {
  AgentSelection,
  ModelCatalog,
  ModelProfile,
  ModelsValue,
  QuotaResetOffer,
  SettingsAgent,
  TaskModelSelection,
} from "@comma/core/contract";
import { modelsView } from "@comma/core/testing";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import type {
  LocalStationAccounts,
  LocalStationRuntimeAccounts,
  LocalStationSetAccountSourceInput,
} from "@comma/native-bridge";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { createScriptedCore, resolvedWorkspace } from "@comma/test-utils/scripted-core";
import { stubProperty } from "@comma/test-utils/stub-property";
import { act, render, screen, waitFor, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { Toaster } from "@comma/ui/components/toast";
import { beforeEach, expect, it, vi } from "vitest";
import { CommaWebClientSettingsProvider } from "../components/commaClientSettings";
import {
  openProviderReconnect,
  requestedProviderReconnect,
  type ProviderReconnect,
} from "../components/models/providerReconnect";
import { useModelsCategory } from "../components/models/useModelsCategory";
import {
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRouter,
} from "@tanstack/react-router";
import { CommaSettingsOverlayProvider } from "../components/settingsOverlay";
import { SettingsPageTrailProvider } from "../components/settingsPageTrail";
import { useWindowHistory } from "../components/WindowBar";
import { SettingsCategory } from "./settingsHarness";

// Settings › Model & API over a scripted core: the page shows what the core
// sends for a catalog, profiles and Agents (`modelsView`, the core's own) and
// asks the core for each change. What the core then sends to the server, the
// versions, retries and rereads, is the core's own and tested in
// packages/core/test/models.test.ts.

const workspace = "wsp_models";

const catalog: ModelCatalog = {
  sources: {
    openai: { name: "OpenAI", kind: "api_key" },
    anthropic: { name: "Anthropic", kind: "api_key" },
    openrouter: { name: "OpenRouter", kind: "api_key" },
    codex: { name: "ChatGPT", kind: "subscription" },
    claude: { name: "Claude", kind: "subscription" },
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
      id: "gpt-5.5",
      name: "GPT-5.5",
      family: "GPT",
      vendor: "openai",
      efforts: ["low", "high"],
      routes: {
        openai: { model: "gpt-5.5", protocol: "responses" },
        codex: { model: "gpt-5.5", protocol: "responses" },
        openrouter: { model: "openai/gpt-5.5", protocol: "chat_completions" },
      },
    },
    {
      id: "claude-opus-5",
      name: "Opus 5",
      family: "Opus",
      vendor: "anthropic",
      efforts: ["low", "high"],
      routes: {
        anthropic: { model: "claude-opus-5", protocol: "anthropic" },
        claude: { model: "claude-opus-5", protocol: "anthropic" },
        openrouter: { model: "anthropic/claude-opus-5", protocol: "anthropic" },
      },
    },
    {
      id: "claude-sonnet-4-5",
      name: "Sonnet 4.5",
      family: "Sonnet",
      vendor: "anthropic",
      efforts: ["low", "high"],
      routes: {
        openrouter: { model: "anthropic/claude-sonnet-4.5", protocol: "anthropic" },
      },
    },
  ],
};

const codex: ModelProfile = {
  id: "profile-codex",
  credential_kind: "subscription_oauth",
  source: "codex",
  provider: "codex",
  name: "member@example.com",
  email: "member@example.com",
  disabled: false,
  status: "active",
  version: "v1",
  quota: {
    plan_type: "pro",
    windows: [
      { period: "5h", remaining_percent: 62, reset_at: "2027-01-01T03:00:00Z" },
      { period: "week", remaining_percent: 8, reset_at: "2027-01-05T00:00:00Z" },
    ],
  },
};
const openrouterKey: ModelProfile = {
  id: "profile-key",
  credential_kind: "provider_api_key",
  source: "openrouter",
  name: "Team router",
  key_hint: "sk-…or42",
  disabled: false,
  status: "active",
  version: "v1",
};
const router: SettingsAgent = { agent_id: "router", name: "Router", role: "router" };

type State = {
  catalog?: ModelCatalog;
  profiles: ModelProfile[];
  router?: SettingsAgent;
  /** The Router's model; Comma's own when unset. */
  routerModel?: AgentSelection;
  /** The Worker's model (a Task's when it names none); Comma's own when unset. */
  taskModel?: TaskModelSelection;
};
type Answer = (params: Record<string, unknown>) => unknown;

/** A profile as the page is given it. */
const shownProfile = (profile: ModelProfile, shown = catalog) =>
  modelsView(shown, [profile]).profiles![0]!;

/**
 * The page over a core that keeps `state`: it sends the page what the core
 * would for it, and answers each call by `answers` (else with nothing). A new
 * model for the Router shows at once, as the core shows it.
 */
async function openModels(
  state: State,
  answers: Record<string, Answer> = {},
  /** Mounts the page in open Settings, whose back and forward `history` drives. */
  withHistory = false
) {
  const calls: [string, Record<string, unknown>][] = [];
  state.router ??= {
    ...router,
    ...(state.routerModel ? { selection: state.routerModel } : {}),
  };
  let working = workspace;
  const scripted = createScriptedCore({
    values: (topic): ModelsValue | object | undefined => {
      if (topic.topic === "workspace") return resolvedWorkspace(working);
      if (topic.topic !== "models") return undefined;
      const shown = state.catalog ?? catalog;
      return {
        workspace: working,
        catalog: shown,
        ...modelsView(shown, state.profiles),
        cloudTaskModels: [],
        sandboxTaskRuns: [],
        moreProfiles: false,
        agents: {
          workspace_id: workspace,
          agents: { router: state.router! },
          task_model: { selection: state.taskModel ?? { kind: "builtin" } },
          task_place: { place: { kind: "salix" } },
        },
        error: false,
      };
    },
    calls: (name, raw) => {
      const params = raw as Record<string, unknown>;
      calls.push([name, params]);
      const answered = answers[name]?.(params);
      if (name === "models.setAgentModel") {
        state.router!.selection = params.selection as AgentSelection;
        scripted.changed("models");
      }
      if (name === "models.setTaskModel") {
        state.taskModel = params.selection as TaskModelSelection;
        scripted.changed("models");
      }
      return answered;
    },
  });
  // On the fake clock, user-event's pause between events is a timer too.
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
  let history: ReturnType<typeof useWindowHistory> | undefined;
  function HistoryProbe() {
    history = useWindowHistory();
    return null;
  }
  const page = withHistory ? (
    <RouterProvider
      router={createRouter({
        history: createMemoryHistory({ initialEntries: ["/"] }),
        routeTree: createRootRoute({
          component: () => (
            <CommaSettingsOverlayProvider>
              <SettingsPageTrailProvider initialCategory="models">
                <ModelsPage />
              </SettingsPageTrailProvider>
              <HistoryProbe />
            </CommaSettingsOverlayProvider>
          ),
        }),
      })}
    />
  ) : (
    <ModelsPage />
  );
  render(
    scripted.wrap(
      <CommaWebClientSettingsProvider>{page}</CommaWebClientSettingsProvider>
    )
  );
  // The core sends what it keeps as microtasks: no time passes.
  await flush();
  screen.getByRole("button", { name: "Router" });
  return {
    /** The window's back and forward, with `withHistory`. */
    history: () => history!,
    user,
    /** The params of each call to `name`, in order. */
    called: (name: string) => calls.filter(([n]) => n === name).map(([, p]) => p),
    /** The core sends what it keeps now. */
    changed: () => scripted.changed("models"),
    cancelled: scripted.cancelledTo,
    /** The app works in another workspace now. */
    workIn: async (id: string) => {
      working = id;
      act(() => scripted.changed("workspace"));
      await flush();
    },
  };
}

function ModelsPage() {
  return <SettingsCategory category={useModelsCategory(true).category} />;
}

/** A row of the page, by its setting: an Agent's or a profile's. */
const row = (id: string) =>
  document.querySelector<HTMLElement>(
    `[data-setting-id="models.agent.${id}"], [data-setting-id="models.profile.${id}"], [data-setting-id="models.${id}"]`
  )!;
/** An Agent's model picker, on its row. */
const picker = (agent: string, name: string) =>
  within(row(agent)).getByRole("button", { name });
const ROUTER = "Router";
/** The Router's model picker. */
const routerPicker = () => picker("router", ROUTER);
/** Opens a profile's own page from its row. */
const openProfile = (user: ReturnType<typeof userEvent.setup>, name: string) =>
  user.click(screen.getByRole("button", { name: `Open ${name}` }));
/** Back from a profile's page to Model & API. */
const backToModels = (user: ReturnType<typeof userEvent.setup>) =>
  user.click(
    within(screen.getByLabelText("Settings content")).getByRole("button", {
      name: "Model & API",
    })
  );
/** A row of a profile's page, by its setting. */
const pageRow = (id: string) =>
  within(
    document.querySelector<HTMLElement>(`[data-setting-id="models.profile.${id}"]`)!
  );
/** The switch on a profile's page that turns it on or off. */
const enabledSwitch = () => pageRow("manage.enabled").getByRole("switch");
/** Settings' content column: the page, or the second-level page open in it. */
const settingsContent = () => within(screen.getByLabelText("Settings content"));
/** An open picker or panel, by its name. */
const panel = (name: string | RegExp) => within(screen.getByRole("dialog", { name }));
const lastSelection = (
  called: (name: string) => Record<string, unknown>[],
  name = "models.setAgentModel"
) => called(name).at(-1)?.selection;

beforeEach(() => {
  installNativeBridgeMock({ platform: "web" });
  // Client settings are this device's: each test starts on a new one.
  localStorage.clear();
});

/**
 * One frame on the fake clock: a closed nested panel returns focus to what
 * opened it.
 */
const frameMs = 16;

it("asks the core to read the page as it opens", async () => {
  // The menu-bar item can hold the topic, which then reads nothing as the page opens.
  const t = await openModels({ profiles: [structuredClone(codex)] });
  expect(t.called("models.refresh")).toEqual([{}]);
});

const ENABLE_HINT = "The Router may run Tasks on it, using its allowance.";

/** A profile turned off. */
const switchedOff = (profile: ModelProfile) => ({
  ...structuredClone(profile),
  disabled: true,
});

it("turns profiles on directly without a confirmation dialog", async () => {
  const t = await openModels({
    profiles: [switchedOff(codex), switchedOff(openrouterKey)],
  });
  // The switch is on the profile's own page, not its row.
  await openProfile(t.user, "member@example.com");
  await t.user.click(enabledSwitch());
  expect(screen.queryByRole("dialog", { name: /^Turn on/ })).toBeNull();
  await backToModels(t.user);
  await openProfile(t.user, "Team router");
  await t.user.click(enabledSwitch());
  expect(screen.queryByRole("dialog", { name: /^Turn on/ })).toBeNull();
  expect(t.called("models.updateProfile")).toEqual([
    { workspace, profile: "profile-codex", disabled: false },
    { workspace, profile: "profile-key", disabled: false },
  ]);
});

it("selects GPT-6.1 Sol from the released catalog with a Codex subscription", async () => {
  const released = JSON.parse(
    readFileSync(
      resolve(process.cwd(), "../systems/apps/salix_agent/priv/model_catalog.json"),
      "utf8"
    )
  ) as ModelCatalog;
  const state: State = { catalog: released, profiles: [codex] };
  const t = await openModels(state);

  await t.user.click(picker("router", "Router"));
  // The catalog lists many models: each is found under its family.
  await t.user.click(
    within(panel("Router").getByRole("group", { name: "GPT Sol" })).getByRole(
      "button",
      {
        name: "GPT-6.1 Sol",
      }
    )
  );
  await t.user.click(
    within(panel("Router").getByRole("region", { name: "Thinking effort" })).getByRole(
      "button",
      { name: "max" }
    )
  );
  expect(lastSelection(t.called, "models.setAgentModel")).toEqual({
    kind: "catalog",
    model: "gpt-6.1-sol",
    reasoning_effort: "max",
    allow_paid: false,
    profile_id: null,
  });
  await t.user.click(panel("Router").getByRole("button", { name: "Account" }));
  await t.user.click(panel("Account").getByText(codex.name!));
  expect(lastSelection(t.called, "models.setAgentModel")).toEqual({
    kind: "catalog",
    model: "gpt-6.1-sol",
    reasoning_effort: "max",
    allow_paid: false,
    profile_id: codex.id,
  });

  await advance(frameMs);
  expect(panel("Router").getByRole("button", { name: "Account" })).toHaveFocus();
  await closePicker(t.user, "Router");
  expect(picker("router", "Router")).toHaveTextContent("GPT-6.1 Sol");
});

const NO_MATCH = "No model matches";

/** The picker is closed and the provider picker is open in its place. */
const expectProviderPicker = () => {
  expect(screen.queryByRole("dialog", { name: ROUTER })).toBeNull();
  expect(
    within(screen.getByRole("region", { name: "Other" })).getByRole("button", {
      name: "Ollama",
    })
  ).toBeInTheDocument();
};

it("offers Add profile, not a no-match note, when no profile serves a model", async () => {
  const t = await openModels({ profiles: [] });
  await t.user.click(routerPicker());
  const open = panel(ROUTER);
  expect(open.getByRole("button", { name: "Comma built-in" })).toBeInTheDocument();
  expect(open.queryByText(NO_MATCH)).toBeNull();
  await t.user.click(open.getByRole("button", { name: "Add profile" }));
  expectProviderPicker();
});

it("opens the provider picker from the model list while profiles serve models", async () => {
  const t = await openModels({ profiles: [structuredClone(codex)] });
  await t.user.click(routerPicker());
  await t.user.click(panel(ROUTER).getByRole("button", { name: "Add profile" }));
  expectProviderPicker();
  expect(t.called("models.setAgentModel")).toEqual([]);
});

it("says no model matches a search", async () => {
  const released = JSON.parse(
    readFileSync(
      resolve(process.cwd(), "../systems/apps/salix_agent/priv/model_catalog.json"),
      "utf8"
    )
  ) as ModelCatalog;
  // An OpenRouter key serves far more models than the picker lists before it offers a search,
  // however many the ChatGPT plan routes.
  const t = await openModels({
    catalog: released,
    profiles: [structuredClone(codex), structuredClone(openrouterKey)],
  });
  await t.user.click(routerPicker());
  await t.user.type(
    panel(ROUTER).getByRole("textbox", { name: "Search models" }),
    "zzz-no-such-model"
  );
  expect(panel(ROUTER).getByText(NO_MATCH)).toBeInTheDocument();
});

it("shows no no-match note while a few models are listed without a search", async () => {
  const t = await openModels({ profiles: [structuredClone(codex)] });
  await t.user.click(routerPicker());
  const open = panel(ROUTER);
  expect(open.queryByRole("textbox", { name: "Search models" })).toBeNull();
  expect(open.getByRole("button", { name: "GPT-5.5" })).toBeInTheDocument();
  expect(open.queryByText(NO_MATCH)).toBeNull();
});

/** A Codex plan with resets left, and `answer` for each reset the page asks for. */
async function resettable(answer: Answer = () => null) {
  const member: ModelProfile = {
    ...structuredClone(codex),
    quota: { ...structuredClone(codex.quota), reset_credits: { available_count: 2 } },
  };
  const t = await openModels(
    {
      profiles: [
        member,
        // A sign-in that expired cannot reset until it is renewed.
        {
          ...structuredClone(member),
          id: "profile-expired",
          name: "expired@example.com",
          email: "expired@example.com",
          status: "expired",
        },
      ],
    },
    { "models.resetQuota": answer }
  );
  // Reset is on the profile's page.
  await openReset(t.user, "member@example.com");
  return { ...t, member, reset: panel(/^Reset quota for /) };
}

async function openReset(user: ReturnType<typeof userEvent.setup>, name: string) {
  await openProfile(user, name);
  await user.click(
    pageRow("quota.reset").getByRole("button", { name: /^Reset quota/ })
  );
}

it("offers a Codex quota reset on a signed-in plan, and renewal on an expired one", async () => {
  const t = await resettable();
  await t.user.click(t.reset.getByRole("button", { name: "Cancel" }));
  await backToModels(t.user);
  // An expired plan's row says so; its page cannot reset and offers renewal first.
  expect(row("profile-expired")).toHaveTextContent("Sign-in expired");
  await openProfile(t.user, "expired@example.com");
  expect(
    pageRow("quota.reset").getByRole("button", { name: "Reset quota (2 resets left)" })
  ).toBeDisabled();
  expect(
    within(screen.getByRole("status")).getByRole("button", { name: "Sign in again" })
  ).toBeInTheDocument();
});

const lapsed: ModelProfile = { ...codex, status: "expired" };
const askReconnect = (target: Omit<ProviderReconnect, "workspace">) =>
  act(async () => openProviderReconnect({ workspace, ...target }));
const neverAnswered = () => new Promise(() => {});

it("signs in the plan asked for elsewhere, once, as the core reads it now", async () => {
  installNativeBridgeMock({ platform: "electron" });
  // Open and working a moment ago: what the page shows decides nothing.
  const t = await openModels(
    { profiles: [structuredClone(codex)] },
    {
      "models.findProfile": () => shownProfile(lapsed),
      "models.signIn.loopback": neverAnswered,
    }
  );
  await askReconnect({ profile: codex.id, source: "codex" });
  await flush();
  expect(t.called("models.findProfile")).toEqual([
    { workspace, profile: codex.id, source: "codex" },
  ]);
  expect(t.called("models.signIn.loopback")).toEqual([
    { workspace, provider: "codex", account: codex.id, version: "v1" },
  ]);
  expect(
    settingsContent().getByText("Sign in to member@example.com again")
  ).toBeVisible();
  expect(requestedProviderReconnect()).toBeUndefined();
  act(() => t.changed());
  await flush();
  expect(t.called("models.signIn.loopback")).toHaveLength(1);
});

it("waits for a press the browser would open a window for", async () => {
  stubProperty(navigator, "userActivation", { value: { isActive: false } });
  const t = await openModels(
    { profiles: [structuredClone(lapsed)] },
    { "models.findProfile": () => shownProfile(lapsed) }
  );
  await askReconnect({ source: "codex" });
  await flush();
  expect(t.called("models.signIn.begin")).toEqual([]);
  expect(
    settingsContent().getByRole("button", { name: "Sign in again" })
  ).toBeEnabled();
});

it("shows the plan's page when it is signed in again already", async () => {
  const t = await openModels(
    { profiles: [structuredClone(codex)] },
    { "models.findProfile": () => shownProfile(codex) }
  );
  await askReconnect({ profile: codex.id, source: "codex" });
  await flush();
  expect(t.called("models.signIn.begin")).toEqual([]);
  expect(pageRow("manage.enabled").getByRole("switch")).toBeChecked();
});

it("drops a sign-in asked for in one workspace once the app works in another", async () => {
  installNativeBridgeMock({ platform: "electron" });
  const t = await openModels(
    { profiles: [structuredClone(lapsed)] },
    { "models.findProfile": neverAnswered }
  );
  await askReconnect({ profile: codex.id });
  await t.workIn("wsp_other");
  expect(t.cancelled("models.findProfile")).toHaveLength(1);
  expect(requestedProviderReconnect()).toBeUndefined();

  // Asked for where the app no longer works: nothing is read for it.
  await askReconnect({ profile: codex.id });
  await flush();
  expect(t.called("models.findProfile")).toHaveLength(1);
  expect(requestedProviderReconnect()).toBeUndefined();
  expect(t.called("models.signIn.loopback")).toEqual([]);
});

it("says when the plan asked for could not be read, and can be asked again", async () => {
  installNativeBridgeMock({ platform: "electron" });
  let online = false;
  const t = await openModels(
    { profiles: [structuredClone(openrouterKey)] },
    {
      "models.findProfile": () => {
        if (!online) throw new Error("unavailable");
        return shownProfile(lapsed);
      },
      "models.signIn.loopback": neverAnswered,
    }
  );
  await askReconnect({ profile: codex.id });
  await flush();
  expect(screen.getByText("Something went wrong. Try again.")).toBeVisible();
  online = true;
  await askReconnect({ profile: codex.id });
  await flush();
  expect(t.called("models.signIn.loopback")).toHaveLength(1);
});

it("shows an expired plan's switch off and locked, on or off, with renewal beside it", async () => {
  const expired = (id: string, email: string, disabled: boolean): ModelProfile => ({
    ...structuredClone(codex),
    id,
    name: email,
    email,
    disabled,
    status: "expired",
  });
  await openModels({
    profiles: [
      expired("profile-on", "on@example.com", false),
      expired("profile-off", "off@example.com", true),
    ],
  });
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
  for (const email of ["on@example.com", "off@example.com"]) {
    await openProfile(user, email);
    const toggle = enabledSwitch();
    expect(toggle).not.toBeChecked();
    expect(toggle).toBeDisabled();
    // Renewal is offered once: the banner's action while the plan is on, Manage's row while it is off.
    expect(
      settingsContent().getAllByRole("button", { name: "Sign in again" })
    ).toHaveLength(1);
    expect(
      document.querySelector('[data-setting-id="models.profile.manage.fix"]') === null
    ).toBe(email === "on@example.com");
    await backToModels(user);
  }
});

it("points an existing cloud Gemini plan to a Station, and keeps it viewable and removable", async () => {
  await openModels({
    catalog: {
      ...catalog,
      sources: {
        ...catalog.sources,
        google: { name: "Google Gemini", kind: "api_key" },
      },
    },
    profiles: [
      {
        ...structuredClone(codex),
        id: "profile-gemini",
        source: "gemini",
        provider: "gemini",
        name: "gemini@example.com",
        email: "gemini@example.com",
        quota: null,
      },
    ],
  });
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
  // The catalog no longer lists the plan: it shows under Google.
  expect(row("profile-gemini")).toHaveTextContent("Google Gemini · Gemini");
  expect(row("profile-gemini")).toHaveTextContent("Moved to Station");
  await openProfile(user, "gemini@example.com");
  expect(screen.getByRole("status")).toHaveTextContent(
    "Add this account on a Station to use it there."
  );
  // Cloud cannot renew it; removal stays.
  expect(settingsContent().queryByRole("button", { name: "Sign in again" })).toBeNull();
  expect(
    pageRow("manage.remove").getByRole("button", { name: "Remove" })
  ).toBeEnabled();
});

it("retries an unconfirmed quota reset until it is confirmed", async () => {
  const outcomes: (() => unknown)[] = [
    // No answer: the reset may have run.
    () => {
      throw new Error("unavailable");
    },
    () => {
      t.member.quota!.reset_credits = { available_count: 1 };
      t.changed();
      return { outcome: "reset", quota_refreshed: true };
    },
  ];
  const t = await resettable(() => outcomes.shift()!());
  await t.user.click(t.reset.getByRole("button", { name: "Reset quota" }));
  expect(
    await t.reset.findByText(/The reset could not be confirmed\./)
  ).toBeInTheDocument();
  await t.user.click(t.reset.getByRole("button", { name: "Reset quota" }));
  expect(await t.reset.findByText(/Quota reset confirmed\./)).toBeInTheDocument();
  expect(t.called("models.resetQuota")).toEqual([
    { workspace, profile: "profile-codex" },
    { workspace, profile: "profile-codex" },
  ]);
  // Settled: only Close is left, and the menu counts what the core says is left.
  await t.user.click(t.reset.getByRole("button", { name: "Close" }));
  expect(
    pageRow("quota.reset").getByRole("button", { name: "Reset quota (1 reset left)" })
  ).toBeInTheDocument();
});

/** A Claude plan holding `resets`. */
const claudePlan = (resets: QuotaResetOffer[]): ModelProfile => ({
  ...structuredClone(codex),
  id: "profile-claude",
  source: "claude",
  provider: "claude",
  name: "claude@example.com",
  email: "claude@example.com",
  quota: {
    plan_type: "ultra",
    windows: [
      { period: "short", remaining_percent: 5 },
      { period: "week", remaining_percent: 61 },
      { period: "week", remaining_percent: 46, model: "fable" },
    ],
    resets,
  },
});
/** A reset's expiry as the dialog writes it, in the reader's locale and time zone. */
const expiry = (time: string) =>
  new Intl.DateTimeFormat(undefined, {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  }).format(new Date(time));

it("meters a Claude plan's Fable week, opens its reset on the kind that expires first, and resets the kind picked", async () => {
  const t = await openModels(
    {
      profiles: [
        claudePlan([
          // No known expiry: usable, but after any that expires.
          { kind: "session", left: 1, usable: true },
          {
            kind: "model",
            model: "Fable",
            left: 2,
            expiries: ["2027-01-20T00:00:00Z", "2027-01-09T00:00:00Z"],
            usable: true,
          },
          // Expires first, but not usable until the limit is reached.
          {
            kind: "full",
            left: 2,
            expiries: ["2027-01-05T00:00:00Z", "2027-01-05T00:00:00Z"],
            usable: false,
          },
        ]),
      ],
    },
    { "models.resetQuota": () => ({ outcome: "reset", quota_refreshed: true }) }
  );
  expect(within(row("profile-claude")).getByText("Fable")).toBeInTheDocument();
  await openReset(t.user, "claude@example.com");
  const dialog = panel(/^Reset quota for /);
  expect(dialog.getByRole("radio", { name: /Fable weekly use/ })).toBeChecked();
  // Every expiry, soonest first; resets that end together are counted.
  expect(
    dialog.getByText(
      `Gives back to the weekly limit what Fable used this week. 2 left · expires ${expiry("2027-01-09T00:00:00Z")}; ${expiry("2027-01-20T00:00:00Z")}`
    )
  ).toBeInTheDocument();
  expect(
    dialog.getByText(
      `Clears the 5-hour and weekly limits. 2 left · expires ${expiry("2027-01-05T00:00:00Z")} ×2 · usable once the limit is reached`
    )
  ).toBeInTheDocument();
  expect(dialog.getByText("Clears the 5-hour limit. 1 left")).toBeInTheDocument();
  await t.user.click(dialog.getByRole("radio", { name: /5-hour limit/ }));
  await t.user.click(dialog.getByRole("button", { name: "Reset quota" }));
  expect(await dialog.findByText(/Quota reset confirmed\./)).toBeInTheDocument();
  expect(t.called("models.resetQuota")).toEqual([
    { workspace, profile: "profile-claude", kind: "session" },
  ]);
});

it("lists a Claude plan's only kind of reset in its dialog", async () => {
  const t = await openModels(
    {
      profiles: [
        claudePlan([{ kind: "model", model: "Fable", left: 1, usable: true }]),
      ],
    },
    { "models.resetQuota": () => ({ outcome: "reset", quota_refreshed: true }) }
  );
  await openReset(t.user, "claude@example.com");
  const dialog = panel(/^Reset quota for /);
  expect(dialog.getByRole("radio", { name: /Fable weekly use/ })).toBeChecked();
  await t.user.click(dialog.getByRole("button", { name: "Reset quota" }));
  expect(await dialog.findByText(/Quota reset confirmed\./)).toBeInTheDocument();
  expect(t.called("models.resetQuota")).toEqual([
    { workspace, profile: "profile-claude", kind: "model" },
  ]);
});

it("says a quota reset was refused for a profile changed elsewhere, and tries again", async () => {
  const outcomes: (() => unknown)[] = [
    () => {
      throw Object.assign(new Error("conflict"), { code: "conflict", status: 409 });
    },
    () => ({ outcome: "reset", quota_refreshed: true }),
  ];
  const t = await resettable(() => outcomes.shift()!());
  await t.user.click(t.reset.getByRole("button", { name: "Reset quota" }));
  expect(
    await t.reset.findByText(/This profile changed elsewhere\./)
  ).toBeInTheDocument();
  await t.user.click(t.reset.getByRole("button", { name: "Reset quota" }));
  expect(await t.reset.findByText(/Quota reset confirmed\./)).toBeInTheDocument();
});

it("re-authorizes a subscription at its current version and shows the device code", async () => {
  const t = await openModels(
    { profiles: [{ ...structuredClone(codex), version: "v3" }] },
    {
      "models.signIn.begin": () => ({
        id: "attempt-1",
        url: "https://example.com/device",
        expires_at: "2099-01-01T00:00:00Z",
        mode: "device",
        user_code: "ABCD-1234",
        interval: 5,
      }),
      // The core waits on the device code until the user finishes.
      "models.signIn.wait": () => new Promise(() => {}),
    }
  );
  await openProfile(t.user, "member@example.com");
  // Renewing has nothing to fill in: its sign-in starts at once.
  await t.user.click(
    pageRow("manage.fix").getByRole("button", { name: "Sign in again" })
  );
  expect(
    await screen.findByRole("heading", { name: "Sign in to member@example.com again" })
  ).toBeInTheDocument();
  expect(await screen.findByRole("status", { name: "Device code" })).toHaveTextContent(
    "ABCD-1234"
  );
  expect(t.called("models.signIn.begin")).toEqual([
    { workspace, provider: "codex", account: "profile-codex", version: "v3" },
  ]);
});

it("lists a profile as a compact row that opens its page, with what is left of its quota", async () => {
  const t = await openModels({ profiles: [structuredClone(codex)] });
  const listed = within(row("profile-codex"));
  // One way in: the row opens the page; no switch or menu on it.
  expect(listed.getByRole("button", { name: "Open member@example.com" })).toBeVisible();
  expect(listed.queryByRole("switch")).toBeNull();
  expect(listed.queryByRole("button", { name: /^Actions for/ })).toBeNull();
  expect(listed.getByRole("button", { name: "Weekly · 8% left" })).toBeInTheDocument();
  expect(row("profile-codex")).toHaveTextContent("OpenAI · Pro");

  await openProfile(t.user, "member@example.com");
  // Every window the provider reported, with when it resets.
  expect(row("quota.0")).toHaveTextContent("5-hour");
  expect(row("quota.0")).toHaveTextContent("62%");
  expect(row("quota.1")).toHaveTextContent("Weekly");
  expect(row("quota.1")).toHaveTextContent("8%");
  expect(pageRow("quota.1").getByText(/^Resets /)).toBeInTheDocument();
  // Checking it again, from the page's head, reads the quota again.
  await t.user.click(settingsContent().getByRole("button", { name: "Check now" }));
  expect(t.called("models.refreshQuota")).toEqual([
    { workspace, profile: "profile-codex" },
  ]);
});

it("serves a TokenDance profile's listed catalog models under its own name", async () => {
  const t = await openModels({
    profiles: [
      {
        // What one-click TokenDance saves: a Custom key on its gateway.
        id: "profile-tokendance",
        credential_kind: "provider_api_key",
        source: "custom",
        name: "TokenDance",
        key_hint: "td-…9f2c",
        models: ["claude-sonnet-4-5", "video-model"],
        connection: {
          endpoint: "https://tokendance.space/gateway/v1/chat/completions",
          protocol: "openai_completions",
        },
        disabled: false,
        status: "active",
        version: "v1",
      },
    ],
  });
  // The list says what it is; its page adds the key's last characters.
  expect(row("profile-tokendance")).toHaveTextContent("TokenDance · API key");
  expect(row("profile-tokendance")).not.toHaveTextContent("td-…9f2c");
  await openProfile(t.user, "TokenDance");
  expect(
    settingsContent().getByText("TokenDance · API key · td-…9f2c")
  ).toBeInTheDocument();
  await t.user.click(settingsContent().getByRole("button", { name: "Choose" }));
  const models = settingsContent();
  expect(await models.findByText("Sonnet 4.5")).toBeInTheDocument();
  expect(models.queryByText("Opus 5")).toBeNull();
});

/** What the core saves for Ollama: a key-less Custom profile serving the models it listed. */
const ollama: ModelProfile = {
  id: "profile-ollama",
  credential_kind: "provider_api_key",
  source: "custom",
  name: "Ollama",
  models: ["llama3.2:3b"],
  connection: {
    endpoint: "https://ollama.example.com/v1",
    protocol: "openai_completions",
  },
  disabled: false,
  status: "active",
  version: "v1",
};

it("steps back and forward through Add profile's pages, keeping what was typed", async () => {
  const t = await openModels({ profiles: [] }, {}, true);
  const back = async () => {
    act(() => t.history().goBack());
    await flush();
  };
  const forward = async () => {
    act(() => t.history().goForward());
    await flush();
  };
  expect(t.history().canGoBack).toBe(false);

  await t.user.click(screen.getByRole("button", { name: "Add profile" }));
  await t.user.click(
    within(screen.getByRole("region", { name: "Other" })).getByRole("button", {
      name: "Ollama",
    })
  );
  await t.user.click(settingsContent().getByRole("textbox", { name: "Base URL" }));
  await t.user.paste("https://ollama.example.com/v1");

  // Back from the form to the provider picker, then to the Models page.
  await back();
  expect(screen.getByRole("region", { name: "Other" })).toBeInTheDocument();
  await back();
  expect(screen.queryByRole("region", { name: "Other" })).toBeNull();
  expect(screen.getByRole("button", { name: "Add profile" })).toBeInTheDocument();
  expect(t.history().canGoBack).toBe(false);
  expect(t.history().canGoForward).toBe(true);

  // Forward into the picker and the form again, as it was left.
  await forward();
  expect(screen.getByRole("region", { name: "Other" })).toBeInTheDocument();
  await forward();
  expect(settingsContent().getByRole("textbox", { name: "Base URL" })).toHaveValue(
    "https://ollama.example.com/v1"
  );
  expect(t.history().canGoForward).toBe(false);

  // The page's own Back is a step back too: forward returns to the form.
  await t.user.click(screen.getByRole("button", { name: "Choose a provider" }));
  expect(screen.getByRole("region", { name: "Other" })).toBeInTheDocument();
  expect(t.history().canGoForward).toBe(true);
});

it("lists the model labs and Custom first in the provider picker, and gateways and Ollama last", async () => {
  const t = await openModels({ profiles: [] });
  await t.user.click(screen.getByRole("button", { name: "Add profile" }));
  const groups = settingsContent()
    .getAllByRole("heading", { level: 2 })
    .map((heading) => heading.textContent);
  expect(groups[0]).toBe("Popular");
  expect(groups.at(-1)).toBe("Other");
  const popular = within(screen.getByRole("region", { name: "Popular" }));
  expect(popular.getByRole("button", { name: "Custom" })).toBeInTheDocument();
  // A plan people know by another name says it under the provider's.
  expect(popular.getByRole("button", { name: "OpenAI" })).toHaveAccessibleDescription(
    "ChatGPT"
  );
  const other = within(screen.getByRole("region", { name: "Other" }));
  expect(other.getByRole("button", { name: "Ollama" })).toBeInTheDocument();
});

it("connects Ollama as an endpoint whose models are listed, and says the first profile is added", async () => {
  const state: State = { profiles: [] };
  const t = await openModels(state, {
    "models.createProfile": () => {
      state.profiles.push(ollama);
      t.changed();
      return ollama;
    },
  });
  render(<Toaster />);
  await t.user.click(screen.getByRole("button", { name: "Add profile" }));
  await t.user.click(
    within(screen.getByRole("region", { name: "Other" })).getByRole("button", {
      name: "Ollama",
    })
  );
  // Ollama speaks Chat Completions and needs no key.
  const form = settingsContent();
  expect(form.queryByRole("button", { name: "Protocol" })).toBeNull();
  await t.user.click(form.getByRole("textbox", { name: "Base URL" }));
  await t.user.paste("https://ollama.example.com/v1");
  await t.user.click(form.getByRole("button", { name: "Connect" }));
  expect(
    await screen.findByText(
      "Profile added. The Router can choose its models for Tasks."
    )
  ).toBeInTheDocument();
  // The core lists the endpoint's models before it saves the profile.
  expect(t.called("models.createProfile")).toEqual([
    {
      workspace,
      source: "custom",
      name: "Ollama",
      base_url: "https://ollama.example.com/v1",
      protocol: "chat_completions",
      discover: true,
    },
  ]);
  await waitFor(() => expect(row("profile-ollama")).toBeInTheDocument());
});

it("shows the Router allowance hint before adding a profile without a post-add dialog", async () => {
  const state: State = { profiles: [] };
  const t = await openModels(state, {
    "models.createProfile": () => {
      state.profiles.push(structuredClone(ollama));
      t.changed();
      return ollama;
    },
  });
  await t.user.click(screen.getByRole("button", { name: "Add profile" }));
  expect(
    settingsContent().getByText(ENABLE_HINT, { exact: false })
  ).toBeInTheDocument();
  await t.user.click(
    within(screen.getByRole("region", { name: "Other" })).getByRole("button", {
      name: "Ollama",
    })
  );
  const form = settingsContent();
  expect(form.getByText(ENABLE_HINT, { exact: false })).toBeInTheDocument();
  await t.user.click(form.getByRole("textbox", { name: "Base URL" }));
  await t.user.paste("https://ollama.example.com/v1");
  await t.user.click(form.getByRole("button", { name: "Connect" }));
  await waitFor(() => expect(row("profile-ollama")).toBeInTheDocument());
  expect(screen.queryByRole("dialog", { name: /^Turn on/ })).toBeNull();
  expect(t.called("models.updateProfile")).toEqual([]);
});

it("lets Tasks run a model only a Custom endpoint lists", async () => {
  const t = await openModels({ profiles: [ollama] });
  // Its model is not in the catalog, yet it can be the default.
  await t.user.click(routerPicker());
  await t.user.click(
    within(panel(ROUTER).getByRole("group", { name: "Custom" })).getByRole("button", {
      name: "llama3.2:3b",
    })
  );
  // Only its endpoint's key serves it, so choosing it allows pay-per-use.
  expect(lastSelection(t.called)).toEqual({
    kind: "catalog",
    model: "llama3.2:3b",
    reasoning_effort: null,
    allow_paid: true,
    profile_id: null,
  });
});

/**
 * Model & API with one Codex profile that serves GPT-5.5 and GPT-5.4, and Tasks
 * on GPT-5.4: the models a profile offers, as its page lists them. The
 * core shows a profile's choice at once; `refuse` makes it refuse.
 */
async function profileModels(turnedOff: string[] = []) {
  const gpt54 = {
    id: "gpt-5.4",
    name: "GPT-5.4",
    family: "GPT",
    vendor: "openai",
    efforts: ["low", "high"],
    routes: { codex: { model: "gpt-5.4", protocol: "responses" as const } },
  };
  const member: ModelProfile = {
    ...structuredClone(codex),
    disabled_models: turnedOff,
  };
  const answer = { refuse: false };
  const t = await openModels(
    {
      // Catalog order is oldest first; a family lists its newest model first.
      catalog: { ...catalog, models: [gpt54, ...catalog.models] },
      profiles: [member],
      routerModel: {
        kind: "catalog",
        model: "gpt-5.4",
        reasoning_effort: "high",
        allow_paid: false,
        profile_id: null,
      },
    },
    {
      "models.offer": (params) => {
        if (answer.refuse)
          throw Object.assign(new Error("conflict"), { code: "conflict", status: 409 });
        const off = new Set(member.disabled_models);
        for (const id of params.models as string[]) {
          if (params.on) off.delete(id);
          else off.add(id);
        }
        member.disabled_models = [...off];
        t.changed();
      },
    }
  );
  return {
    ...t,
    answer,
    content: settingsContent,
    model: (name: string) => settingsContent().getByRole("checkbox", { name }),
    offered: () => t.called("models.offer").at(-1),
    // Its page says what it serves in a line; the list opens from it.
    viewModels: async () => {
      await openProfile(t.user, "member@example.com");
      await t.user.click(settingsContent().getByRole("button", { name: "Choose" }));
    },
    backToList: () =>
      t.user.click(settingsContent().getByRole("button", { name: "Model & API" })),
    /** How many of the Router's picker choices are named `name`. */
    pickerHas: async (name: string) => {
      await t.user.click(routerPicker());
      const count = panel(ROUTER).queryAllByRole("button", { name }).length;
      await t.user.keyboard("{Escape}");
      return count;
    },
  };
}

it("turns a model off for a profile, and the picker no longer offers it", async () => {
  const t = await profileModels();
  await t.viewModels();
  expect(
    document.querySelector('[data-setting-id="models.profile.models.summary"]')
  ).toHaveTextContent("All 2 models on");
  // The model's ids show on hover.
  expect(t.model("GPT-5.5").closest("li")).toHaveAttribute("title", "gpt-5.5");
  expect(t.model("GPT-5.5")).toBeChecked();
  expect(t.model("GPT-5.4")).toBeChecked();
  // Opus runs on no profile here, so it is not listed.
  expect(t.content().queryByRole("checkbox", { name: "Opus 5" })).toBeNull();

  // Off on the only profile that serves it: gone from the picker.
  await t.user.click(t.model("GPT-5.5"));
  expect(t.offered()).toEqual({
    workspace,
    profile: "profile-codex",
    models: ["gpt-5.5"],
    on: false,
  });
  expect(t.model("GPT-5.5")).not.toBeChecked();
  await t.backToList();
  expect(await t.pickerHas("GPT-5.5")).toBe(0);
  expect(await t.pickerHas("GPT-5.4")).toBe(1);
});

it("turns a model on again for a profile, and the picker offers it again", async () => {
  const t = await profileModels(["gpt-5.5"]);
  expect(await t.pickerHas("GPT-5.5")).toBe(0);
  await t.viewModels();
  expect(t.model("GPT-5.5")).not.toBeChecked();
  await t.user.click(t.model("GPT-5.5"));
  expect(t.offered()).toMatchObject({ models: ["gpt-5.5"], on: true });
  await t.backToList();
  expect(await t.pickerHas("GPT-5.5")).toBe(1);
});

it("turns a whole family off and on at once, and says when a change is refused", async () => {
  const t = await profileModels();
  await t.viewModels();
  // One checkbox for all of them: on while all are on, part-way while some are.
  await t.user.click(t.model("All models"));
  expect(t.offered()).toMatchObject({ models: ["gpt-5.5", "gpt-5.4"], on: false });
  expect(t.model("GPT-5.5")).not.toBeChecked();
  expect(t.model("GPT-5.4")).not.toBeChecked();
  expect(
    document.querySelector('[data-setting-id="models.profile.models.summary"]')
  ).toHaveTextContent("No models on");
  await t.user.click(t.model("All models"));
  expect(t.offered()).toMatchObject({ models: ["gpt-5.5", "gpt-5.4"], on: true });
  // Part-way, one click clears the rest: it never turns on a model the person turned off.
  await t.user.click(t.model("GPT-5.4"));
  expect(t.model("All models")).toBePartiallyChecked();
  await t.user.click(t.model("All models"));
  expect(t.offered()).toMatchObject({ models: ["gpt-5.5", "gpt-5.4"], on: false });
  expect(t.model("GPT-5.5")).not.toBeChecked();
  await t.user.click(t.model("All models"));
  expect(t.offered()).toMatchObject({ models: ["gpt-5.5", "gpt-5.4"], on: true });

  // A refused change says so, and the page keeps what the core holds.
  t.answer.refuse = true;
  await t.user.click(t.model("GPT-5.4"));
  expect(
    await screen.findByText(/This profile changed elsewhere\./)
  ).toBeInTheDocument();
  expect(t.model("GPT-5.4")).toBeChecked();
});

/** Escape closes the picker, which holds focus, also after an account is chosen. */
async function closePicker(user: ReturnType<typeof userEvent.setup>, name: string) {
  expect(screen.getByRole("dialog", { name })).toContainElement(
    document.activeElement as HTMLElement
  );
  await user.keyboard("{Escape}");
}

const familyState = (): State => ({
  profiles: [structuredClone(codex), structuredClone(openrouterKey)],
  routerModel: {
    kind: "catalog",
    model: "gpt-5.5",
    reasoning_effort: "high",
    allow_paid: false,
    profile_id: null,
  },
});

it("chooses the Router's model by family, waits for its effort, and gates pay-per-use", async () => {
  const t = await openModels(familyState());
  // The row shows the core's choice for the workspace.
  expect(routerPicker()).toHaveTextContent("GPT-5.5");
  expect(routerPicker()).toHaveTextContent("high");
  expect(routerPicker()).toHaveTextContent("Automatic");

  // One panel: models under their families; a new model waits for its effort.
  await t.user.click(routerPicker());
  expect(panel(ROUTER).getByRole("group", { name: "Sonnet" })).toBeInTheDocument();
  await t.user.click(panel(ROUTER).getByRole("button", { name: "Opus 5" }));
  expect(panel(ROUTER).getByRole("button", { name: "high" })).toHaveAttribute(
    "aria-pressed",
    "false"
  );
  expect(t.called("models.setAgentModel")).toEqual([]);
  await t.user.click(panel(ROUTER).getByRole("button", { name: "high" }));
  // Only an API key serves Opus 5 here, so choosing it allows pay-per-use:
  // subscriptions-only could not run it.
  expect(t.called("models.setAgentModel")).toEqual([
    {
      workspace,
      agent: "router",
      selection: {
        kind: "catalog",
        model: "claude-opus-5",
        reasoning_effort: "high",
        allow_paid: true,
        profile_id: null,
      },
    },
  ]);
  await flush();
  expect(
    within(row("router")).queryByText(
      /Only your own API keys serve this model \(Team router\)/
    )
  ).toBeNull();

  // The account: automatic with pay-per-use on, which the member may turn
  // off (and is then warned), then kept to one key.
  await t.user.click(panel(ROUTER).getByRole("button", { name: "Account" }));
  const paid = panel("Account").getByRole("switch", {
    name: "Allow pay-per-use (API keys)",
  });
  expect(paid).toBeChecked();
  await t.user.click(paid);
  expect(lastSelection(t.called)).toMatchObject({
    allow_paid: false,
    profile_id: null,
  });
  await flush();
  expect(
    within(row("router")).getByText(
      /Only your own API keys serve this model \(Team router\)/
    )
  ).toBeInTheDocument();
  // Keeping to the key is choosing to pay for it: the core stores the
  // choice with pay-per-use, whatever the switch said.
  await t.user.click(panel("Account").getByRole("button", { name: /Team router/ }));
  expect(lastSelection(t.called)).toEqual({
    kind: "catalog",
    model: "claude-opus-5",
    reasoning_effort: "high",
    allow_paid: false,
    profile_id: "profile-key",
  });
  await advance(frameMs);
  expect(panel(ROUTER).getByRole("button", { name: "Account" })).toHaveFocus();
  await closePicker(t.user, ROUTER);
  expect(routerPicker()).toHaveTextContent("Team router");
  expect(routerPicker()).toHaveAccessibleDescription(/Opus 5/);

  // Back to Comma's own model.
  await t.user.click(routerPicker());
  await t.user.click(panel(ROUTER).getByRole("button", { name: /Comma built-in/ }));
  expect(lastSelection(t.called)).toEqual({ kind: "builtin" });
});

it("chooses the Worker's model beside the Router's, and shows a refused choice on its row", async () => {
  let refuse = true;
  const t = await openModels(
    { ...familyState(), taskModel: { kind: "builtin" } },
    {
      "models.setTaskModel": () => {
        if (refuse)
          throw Object.assign(new Error("invalid_model_configuration"), {
            code: "invalid_model_configuration",
            status: 400,
          });
      },
    }
  );
  const workerPicker = () => picker("task-model", "Worker");
  // The pair the page names: the Router talks and assigns, the Worker runs the Tasks.
  expect(row("task-model")).toHaveTextContent("Runs your tasks");
  expect(workerPicker()).toHaveTextContent("Comma built-in");

  // A refused choice stays the core's and says so on the Worker's row, not the Router's.
  await t.user.click(workerPicker());
  await t.user.click(panel("Worker").getByRole("button", { name: "Sonnet 4.5" }));
  await t.user.click(panel("Worker").getByRole("button", { name: "high" }));
  await closePicker(t.user, "Worker");
  expect(
    await within(row("task-model")).findByText("Something went wrong. Try again.")
  ).toBeInTheDocument();
  expect(
    within(row("router")).queryByText("Something went wrong. Try again.")
  ).toBeNull();
  expect(workerPicker()).toHaveTextContent("Comma built-in");

  refuse = false;
  await t.user.click(workerPicker());
  await t.user.click(panel("Worker").getByRole("button", { name: "Sonnet 4.5" }));
  await t.user.click(panel("Worker").getByRole("button", { name: "low" }));
  await closePicker(t.user, "Worker");
  expect(lastSelection(t.called, "models.setTaskModel")).toMatchObject({
    kind: "catalog",
    model: "claude-sonnet-4-5",
    reasoning_effort: "low",
  });
  expect(workerPicker()).toHaveTextContent("Sonnet 4.5");
  expect(
    within(row("task-model")).queryByText("Something went wrong. Try again.")
  ).toBeNull();
  // The Router keeps its own model.
  expect(t.called("models.setAgentModel")).toEqual([]);
  expect(routerPicker()).toHaveTextContent("GPT-5.5");
});

it("drops the pay-per-use it turned on when the member picks another model", async () => {
  const t = await openModels(familyState());
  await t.user.click(routerPicker());
  // Only an API key serves Opus 5: the picker turns pay-per-use on for it.
  await t.user.click(panel(ROUTER).getByRole("button", { name: "Opus 5" }));
  const hint =
    "Pay-per-use is now on, because only API keys serve this model. You can turn it off in Account.";
  expect(panel(ROUTER).getByRole("status")).toHaveTextContent(hint);
  // A subscription serves GPT-5.5, which the member never let pay per use.
  await t.user.click(panel(ROUTER).getByRole("button", { name: "GPT-5.5" }));
  expect(panel(ROUTER).queryByText(hint)).toBeNull();
  await t.user.click(panel(ROUTER).getByRole("button", { name: "high" }));
  expect(t.called("models.setAgentModel")).toEqual([
    {
      workspace,
      agent: "router",
      selection: {
        kind: "catalog",
        model: "gpt-5.5",
        reasoning_effort: "high",
        allow_paid: false,
        profile_id: null,
      },
    },
  ]);
});

it("saves a new model at its default effort when the picker closes before an effort is chosen", async () => {
  const t = await openModels(familyState());
  await t.user.click(picker("router", "Router"));
  await t.user.click(panel("Router").getByRole("button", { name: "Opus 5" }));
  expect(t.called("models.setAgentModel")).toEqual([]);
  await closePicker(t.user, "Router");
  expect(t.called("models.setAgentModel")).toEqual([
    {
      workspace,
      agent: "router",
      selection: {
        kind: "catalog",
        model: "claude-opus-5",
        reasoning_effort: null,
        allow_paid: true,
        profile_id: null,
      },
    },
  ]);
  await flush();
  expect(picker("router", "Router")).toHaveAccessibleDescription(/Opus 5/);
  // Only an API key serves Opus 5 here, and pay-per-use lets it: no warning.
  expect(row("router")).not.toHaveTextContent(
    "Only your own API keys serve this model"
  );
});

it("keeps the Router's model on what the core holds when a choice is refused, and shows a later one", async () => {
  let refuse = true;
  const t = await openModels(familyState(), {
    "models.setAgentModel": () => {
      if (refuse)
        throw Object.assign(new Error("invalid_model_configuration"), {
          code: "invalid_model_configuration",
          status: 400,
        });
    },
  });
  // The core refuses and keeps the workspace's model: no change goes out.
  await t.user.click(routerPicker());
  await t.user.click(panel(ROUTER).getByRole("button", { name: "Sonnet 4.5" }));
  await t.user.click(panel(ROUTER).getByRole("button", { name: "high" }));
  await closePicker(t.user, ROUTER);
  expect(
    await within(row("router")).findByText("Something went wrong. Try again.")
  ).toBeInTheDocument();
  expect(routerPicker()).toHaveTextContent("GPT-5.5");

  refuse = false;
  await t.user.click(routerPicker());
  await t.user.click(panel(ROUTER).getByRole("button", { name: "Sonnet 4.5" }));
  await t.user.click(panel(ROUTER).getByRole("button", { name: "low" }));
  await closePicker(t.user, ROUTER);
  expect(routerPicker()).toHaveTextContent("Sonnet 4.5");
  expect(
    within(row("router")).queryByText("Something went wrong. Try again.")
  ).toBeNull();
});

it("says why the core refuses a model no account can run as chosen", async () => {
  let code = "model_not_served";
  const t = await openModels(familyState(), {
    "models.setAgentModel": () => {
      throw Object.assign(new Error(code), { code, status: 400 });
    },
  });
  await t.user.click(routerPicker());
  await t.user.click(panel(ROUTER).getByRole("button", { name: "Sonnet 4.5" }));
  await t.user.click(panel(ROUTER).getByRole("button", { name: "high" }));
  await closePicker(t.user, ROUTER);
  expect(
    await within(row("router")).findByText(
      "No enabled profile serves this model, so it cannot run."
    )
  ).toBeInTheDocument();

  code = "pay_per_use_required";
  await t.user.click(routerPicker());
  await t.user.click(panel(ROUTER).getByRole("button", { name: "Sonnet 4.5" }));
  await t.user.click(panel(ROUTER).getByRole("button", { name: "low" }));
  await closePicker(t.user, ROUTER);
  expect(
    await within(row("router")).findByText(
      "Only API keys serve this model. To use it, turn on Allow pay-per-use (API keys)."
    )
  ).toBeInTheDocument();
});

it("shows a choice kept to a removed profile as it is", async () => {
  await openModels({
    profiles: [structuredClone(codex), structuredClone(openrouterKey)],
    routerModel: {
      kind: "catalog",
      model: "gpt-5.5",
      reasoning_effort: null,
      allow_paid: false,
      profile_id: "profile-gone",
    },
  });
  // A pin to a removed profile says so instead of reading as automatic.
  expect(routerPicker()).toHaveTextContent("Removed profile");
  expect(row("router")).toHaveTextContent(
    "The profile this Agent keeps to is off, removed"
  );
});

it("renames the Router from its row's rename button", async () => {
  const state = familyState();
  const t = await openModels(state, {
    "models.renameAgent": (params) => {
      state.router!.name = params.name as string;
      t.changed();
    },
  });
  // Rename is the row's own action, in its ··· menu.
  await t.user.click(
    within(row("router")).getByRole("button", { name: "Actions for Router" })
  );
  await t.user.click(screen.getByRole("menuitem", { name: "Rename" }));
  const rename = panel("Rename Agent");
  const nameField = rename.getByRole("textbox", { name: "Name" });
  expect(nameField).toHaveValue("Router");
  await t.user.clear(nameField);
  await t.user.type(nameField, "Atlas{Enter}");
  expect(
    await within(row("router")).findByRole("button", { name: "Atlas" })
  ).toBeInTheDocument();
  expect(t.called("models.renameAgent")).toEqual([
    { workspace, agent: "router", name: "Atlas" },
  ]);
});

it("clears a prior profile action error after re-authorizing a subscription", async () => {
  installNativeBridgeMock({ platform: "electron" });
  const claude: ModelProfile = {
    id: "profile-claude",
    credential_kind: "subscription_oauth",
    source: "claude",
    provider: "claude",
    name: "claude@example.com",
    email: "claude@example.com",
    disabled: false,
    status: "expired",
    version: "v1",
  };
  const state: State = { profiles: [claude] };
  const t = await openModels(state, {
    "models.refreshQuota": () => {
      throw Object.assign(new Error("failed"), { code: "failed", status: 400 });
    },
    "models.signIn.loopback": () => {
      state.profiles = [{ ...claude, status: "active", version: "v2" }];
      t.changed();
      return state.profiles[0];
    },
  });
  await openProfile(t.user, "claude@example.com");
  await t.user.click(settingsContent().getByRole("button", { name: "Check now" }));
  expect(
    await screen.findByText("Something went wrong. Try again.")
  ).toBeInTheDocument();

  await t.user.click(
    within(screen.getByRole("status")).getByRole("button", { name: "Sign in again" })
  );
  await waitFor(() =>
    expect(screen.queryByText("Something went wrong. Try again.")).toBeNull()
  );
  expect(t.called("models.signIn.loopback")).toEqual([
    {
      workspace,
      provider: "claude",
      account: "profile-claude",
      version: "v1",
    },
  ]);
});

const emptyLocalRuntime = (
  overrides: Partial<LocalStationRuntimeAccounts> = {}
): LocalStationRuntimeAccounts => ({
  source: "none",
  chosen: false,
  workspaceAvailable: false,
  workspaceAccounts: [],
  local: null,
  endpoint: null,
  ...overrides,
});

function installLocalStation(
  initial: Partial<
    Record<"codex" | "claude", Partial<LocalStationRuntimeAccounts>>
  > = {},
  options: {
    onSet?: (
      input: LocalStationSetAccountSourceInput,
      state: LocalStationAccounts
    ) => LocalStationAccounts | void;
  } = {}
) {
  let state: LocalStationAccounts = {
    workspaces: [
      {
        workspaceId: workspace,
        name: "Personal",
        runtimes: {
          codex: emptyLocalRuntime(initial.codex),
          claude: emptyLocalRuntime(initial.claude),
        },
      },
    ],
  };
  const calls: LocalStationSetAccountSourceInput[] = [];
  installNativeBridgeMock({
    platform: "electron",
    localStation: {
      accounts: async () => structuredClone(state),
      setAccountSource: async (input) => {
        calls.push(input);
        const custom = options.onSet?.(input, state);
        if (custom) {
          state = custom;
          return structuredClone(state);
        }
        const ws = state.workspaces[0]!;
        const rt = input.runtime as "codex" | "claude";
        if (input.source === "endpoint") {
          ws.runtimes[rt] = {
            ...ws.runtimes[rt],
            source: "endpoint",
            chosen: true,
            endpoint: {
              address: input.endpoint ?? ws.runtimes[rt].endpoint?.address ?? "",
              keyed: input.key ? true : (ws.runtimes[rt].endpoint?.keyed ?? false),
              state: "ok",
              detail: "",
              models: ["qwen3:32b", "gemma3"],
            },
          };
        } else {
          ws.runtimes[rt] = {
            ...ws.runtimes[rt],
            source: input.source,
            chosen: true,
          };
        }
        return structuredClone(state);
      },
    },
  });
  return { calls, state: () => state };
}

it("offers Local model in Popular on desktop, connects it, and shows it in Profiles", async () => {
  const station = installLocalStation();
  const t = await openModels({ profiles: [] });
  render(<Toaster />);

  await t.user.click(screen.getByRole("button", { name: "Add profile" }));
  const popular = within(screen.getByRole("region", { name: "Popular" }));
  await t.user.click(popular.getByRole("button", { name: "Local model" }));

  const form = settingsContent();
  // Invalid address is caught before calling the station.
  await t.user.click(form.getByRole("textbox", { name: "Address" }));
  await t.user.paste("ollama.local");
  await t.user.click(form.getByRole("button", { name: "Connect" }));
  expect(
    await form.findByText("Enter an address that starts with http:// or https://.")
  ).toBeInTheDocument();
  expect(station.calls).toEqual([]);

  const addressField = form.getByRole("textbox", { name: "Address" });
  await t.user.clear(addressField);
  await t.user.click(addressField);
  await t.user.paste("http://ollama.local");
  await t.user.click(form.getByLabelText("API key (optional)"));
  await t.user.paste("sk-local-test");
  await t.user.click(form.getByRole("button", { name: "Connect" }));

  expect(
    await screen.findByText(
      "Profile added. The Router can choose its models for Tasks."
    )
  ).toBeInTheDocument();
  expect(station.calls).toEqual([
    {
      workspaceId: workspace,
      runtime: "codex",
      source: "endpoint",
      endpoint: "http://ollama.local",
      key: "sk-local-test",
    },
  ]);

  // The enabled local model appears in Profiles with its address and model count.
  await waitFor(() => expect(row("local-model.codex")).toBeInTheDocument());
  expect(row("local-model.codex")).toHaveTextContent(
    "This computer · http://ollama.local · 2 models"
  );
  // Adding another profile still shows the header Add profile button even with zero cloud profiles.
  expect(screen.getByRole("button", { name: "Add profile" })).toBeInTheDocument();
});

it("opens the local model detail page to inspect models, recheck, edit, and remove", async () => {
  const station = installLocalStation({
    codex: {
      source: "endpoint",
      chosen: true,
      endpoint: {
        address: "http://ollama.local",
        keyed: true,
        state: "ok",
        detail: "",
        models: ["qwen3:32b", "gemma3"],
      },
    },
  });
  const t = await openModels({ profiles: [] });
  await waitFor(() => expect(row("local-model.codex")).toBeInTheDocument());

  await openProfile(t.user, "Local model · Codex");
  const detail = settingsContent();
  expect(detail.getByText("qwen3:32b")).toBeInTheDocument();
  expect(detail.getByText("gemma3")).toBeInTheDocument();
  expect(detail.getByText("http://ollama.local · API key saved")).toBeInTheDocument();

  // Check now re-probes the saved address without overwriting the saved key.
  await t.user.click(detail.getByRole("button", { name: "Check now" }));
  await waitFor(() =>
    expect(station.calls).toEqual([
      {
        workspaceId: workspace,
        runtime: "codex",
        source: "endpoint",
        endpoint: "http://ollama.local",
      },
    ])
  );

  // Edit pre-fills the saved address and shows the kept-key placeholder.
  await t.user.click(detail.getByRole("button", { name: "Edit" }));
  expect(detail.getByRole("textbox", { name: "Address" })).toHaveValue(
    "http://ollama.local"
  );
  expect(detail.getByLabelText("API key (optional)")).toHaveAttribute(
    "placeholder",
    "Saved: leave empty to keep it"
  );
  const addressField = detail.getByRole("textbox", { name: "Address" });
  await t.user.clear(addressField);
  await t.user.click(addressField);
  await t.user.paste("http://lmstudio.local");
  await t.user.click(detail.getByRole("button", { name: "Save" }));
  await waitFor(() =>
    expect(
      detail.getByText("http://lmstudio.local · API key saved")
    ).toBeInTheDocument()
  );

  // Remove confirms, sets source back to none, and returns to Model & API.
  await t.user.click(detail.getByRole("button", { name: "Remove" }));
  const confirm = panel("Remove Local model · Codex?");
  await t.user.click(confirm.getByRole("button", { name: "Remove" }));
  await waitFor(() => expect(row("local-model.codex")).toBeNull());
  expect(station.calls.at(-1)).toEqual({
    workspaceId: workspace,
    runtime: "codex",
    source: "none",
  });
});

it("lands on the detail page with a diagnostic banner when a local model check fails", async () => {
  installLocalStation(
    {},
    {
      onSet: (input, state) => {
        const ws = state.workspaces[0]!;
        const rt = input.runtime as "codex" | "claude";
        ws.runtimes[rt] = {
          ...ws.runtimes[rt],
          source: "endpoint",
          chosen: true,
          endpoint: {
            address: input.endpoint ?? "",
            keyed: false,
            state: "failed",
            detail: "connection refused",
            models: [],
          },
        };
        return state;
      },
    }
  );
  const t = await openModels({ profiles: [] });

  await t.user.click(screen.getByRole("button", { name: "Add profile" }));
  await t.user.click(
    within(screen.getByRole("region", { name: "Popular" })).getByRole("button", {
      name: "Local model",
    })
  );
  const form = settingsContent();
  await t.user.click(form.getByRole("textbox", { name: "Address" }));
  await t.user.paste("http://ollama.local");
  await t.user.click(form.getByRole("button", { name: "Connect" }));

  const banner = await screen.findByRole("status");
  expect(banner).toHaveTextContent("Cannot reach server");
  expect(banner).toHaveTextContent(
    "Cannot use http://ollama.local: connection refused"
  );
  expect(
    within(banner).getByRole("button", { name: "Edit address" })
  ).toBeInTheDocument();
});

it("does not offer Local model in the web provider picker", async () => {
  const t = await openModels({ profiles: [] });
  await t.user.click(screen.getByRole("button", { name: "Add profile" }));
  const popular = within(screen.getByRole("region", { name: "Popular" }));
  expect(popular.queryByRole("button", { name: "Local model" })).toBeNull();
});

it("defaults the Local model form to Claude Code when Codex is already active and supports switching runtimes", async () => {
  const station = installLocalStation({
    codex: {
      source: "endpoint",
      chosen: true,
      endpoint: {
        address: "http://ollama.local",
        keyed: false,
        state: "ok",
        detail: "",
        models: ["qwen3:32b"],
      },
    },
    claude: {
      source: "none",
      chosen: false,
      endpoint: {
        address: "http://proxy.local",
        keyed: true,
        state: "ok",
        detail: "",
        models: ["claude-local"],
      },
    },
  });
  const t = await openModels({ profiles: [] });
  await waitFor(() => expect(row("local-model.codex")).toBeInTheDocument());

  await t.user.click(screen.getByRole("button", { name: "Add profile" }));
  await t.user.click(
    within(screen.getByRole("region", { name: "Popular" })).getByRole("button", {
      name: "Local model",
    })
  );
  const form = settingsContent();
  // Codex is already enabled, so the form defaults to Claude Code and pre-fills its saved address.
  expect(form.getByRole("textbox", { name: "Address" })).toHaveValue(
    "http://proxy.local"
  );
  expect(form.getByLabelText("API key (optional)")).toHaveAttribute(
    "placeholder",
    "Saved: leave empty to keep it"
  );
  await t.user.click(form.getByRole("button", { name: "Connect" }));
  await waitFor(() => expect(row("local-model.claude")).toBeInTheDocument());
  expect(station.calls).toEqual([
    {
      workspaceId: workspace,
      runtime: "claude",
      source: "endpoint",
      endpoint: "http://proxy.local",
    },
  ]);
});

it("avoids a computer sign-in by default and warns before replacing it with a local model", async () => {
  installLocalStation({
    codex: {
      source: "local",
      chosen: true,
    },
    claude: {
      source: "none",
      chosen: false,
    },
  });
  const t = await openModels({ profiles: [] });

  await t.user.click(screen.getByRole("button", { name: "Add profile" }));
  await t.user.click(
    within(screen.getByRole("region", { name: "Popular" })).getByRole("button", {
      name: "Local model",
    })
  );
  const form = settingsContent();
  // Codex uses this computer's sign-in, so the form defaults to Claude Code with no warning.
  expect(form.queryByText("Replaces this computer's Codex sign-in")).toBeNull();
  const agentPicker = form.getByRole("button", { name: /Coding agent/ });
  expect(agentPicker).toHaveTextContent("Claude Code");

  // Switching to Codex surfaces the replacement warning immediately.
  await t.user.click(agentPicker);
  await t.user.click(await screen.findByRole("option", { name: /Codex/ }));
  const banner = await screen.findByRole("status");
  expect(banner).toHaveTextContent("Replaces this computer's Codex sign-in");
  expect(banner).toHaveTextContent(
    "This workspace currently uses your signed-in Codex account on this computer."
  );
});

it("handles unverified and detail-free failed local model endpoints cleanly", async () => {
  installLocalStation({
    codex: {
      source: "endpoint",
      chosen: true,
      endpoint: {
        address: "http://ollama.local",
        keyed: false,
        state: "unknown",
        detail: "",
        models: [],
      },
    },
    claude: {
      source: "endpoint",
      chosen: true,
      endpoint: {
        address: "http://proxy.local",
        keyed: false,
        state: "failed",
        detail: "",
        models: [],
      },
    },
  });
  const t = await openModels({ profiles: [] });
  await waitFor(() => expect(row("local-model.codex")).toBeInTheDocument());

  await openProfile(t.user, "Local model · Codex");
  const codexBanner = await screen.findByRole("status");
  expect(codexBanner).toHaveTextContent("Not checked yet");
  expect(codexBanner).toHaveTextContent(
    "http://ollama.local hasn't been checked yet. Use Check now to load its models."
  );

  await t.user.click(settingsContent().getByRole("button", { name: "Model & API" }));
  await openProfile(t.user, "Local model · Claude Code");
  const claudeBanner = await screen.findByRole("status");
  expect(claudeBanner).toHaveTextContent("Cannot reach server");
  expect(claudeBanner).toHaveTextContent(
    "Cannot reach http://proxy.local. Check that the server is running and try again."
  );
});
