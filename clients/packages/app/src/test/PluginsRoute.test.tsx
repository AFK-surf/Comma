import userEvent from "@testing-library/user-event";
import { CommaI18nProvider } from "@comma/i18n/react";
import {
  fireEvent,
  render as renderUI,
  screen,
  within,
} from "@comma/test-utils/render";
import { advance, flush } from "@comma/test-utils/fake-clock";
import {
  createNativeStateBridgeMock,
  installNativeBridgeMock,
} from "@comma/test-utils/native-bridge";
import {
  macAppIds,
  type BlenderSnapshot,
  type MacAppState,
  type MacAppsSnapshot,
} from "@comma/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import type {
  McpServersValue,
  Plugin as CommaPlugin,
  PluginActivity,
  PluginCategory,
  PluginInstallAnswer,
  PluginNotice,
  PluginSourcesValue,
  PluginStationsValue,
  PluginToolGroupsValue,
  PluginsValue,
  SessionValue,
  Skill,
  SkillDetail,
  SkillsValue,
} from "@comma/core-client";
import { Toaster } from "@comma/ui/components/toast";
import { beforeEach, describe, expect, it, vi } from "vitest";
import type { ReactNode } from "react";
import { useOnboardingPlugins } from "../components/onboarding/useOnboardingPlugins";
import { PluginNotices } from "../components/plugins/pluginInstall";
import { PluginsRoute } from "../components/plugins/PluginsRoute";

const harness = vi.hoisted(() => ({
  navigate: vi.fn(),
  openNativePlatformExternalUrl: vi.fn(),
  useRealUserActionOpen: false,
}));

vi.mock("@tanstack/react-router", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@tanstack/react-router")>()),
  useNavigate: () => harness.navigate,
}));

vi.mock("../nativePlatformActions", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../nativePlatformActions")>();
  return {
    ...actual,
    openNativePlatformExternalUrl: harness.openNativePlatformExternalUrl,
    openNativePlatformExternalUrlFromUserAction: (
      resolveUrl: () => Promise<string | undefined>,
      options?: { optional?: boolean }
    ) => {
      if (harness.useRealUserActionOpen) {
        return actual.openNativePlatformExternalUrlFromUserAction(resolveUrl, options);
      }
      return resolveUrl().then(async (url) => {
        if (url) await harness.openNativePlatformExternalUrl(url);
        return undefined;
      });
    },
  };
});

const WS = "wsp_1";

/** Plugins the core keeps off the Plugins page's lists (core test: "keeps Feishu off the Plugins page's lists"). */
const UNLISTED = new Set(["feishu", "lark", "mac-apps"]);

/**
 * What the core says the Plugins page shows: each plugin with what is under way
 * for it, the installed ones, and the rest by category.
 */
function catalogValue(
  plugins: readonly CommaPlugin[],
  activity: Record<string, PluginActivity>
): PluginsValue {
  const listed = plugins.filter((plugin) => !UNLISTED.has(plugin.id));
  const categories = new Map<string, PluginCategory>();
  for (const plugin of listed) {
    if (plugin.installed) continue;
    const name = plugin.category.trim() || "Integrations";
    let category = categories.get(name);
    if (!category) {
      category = {
        id: name.toLowerCase(),
        name: name === "Integrations" ? null : name,
        plugins: [],
      };
      categories.set(name, category);
    }
    category.plugins.push(plugin.id);
  }
  return {
    status: "ready",
    workspace: WS,
    plugins: plugins.map((plugin) => ({
      ...plugin,
      activity: activity[plugin.id] ?? "idle",
      ...(activity[plugin.id] === "scanning"
        ? { scan: { url: "https://open.larksuite.com/page/cli?user_code=TEST" } }
        : {}),
    })),
    installed: listed.filter((plugin) => plugin.installed).map((plugin) => plugin.id),
    categories: [...categories.values()],
  };
}

/** What the scripted core says now; a test changes it with `say`. */
type Script = {
  /** The catalog as read, or the `plugins` value before there is one. */
  catalog: readonly CommaPlugin[] | Exclude<PluginsValue, { status: "ready" }>;
  activity: Record<string, PluginActivity>;
  notices: PluginNotice[];
  skills: SkillsValue;
  session: SessionValue;
  /** Every plugin page's tool groups. */
  toolGroups: PluginToolGroupsValue;
  /** Every plugin page's still.fail stations (none said: none read yet). */
  stations?: PluginStationsValue;
  /** Every plugin page's personal sources (none said: none read yet). */
  personalSources?: PluginSourcesValue;
  mcpServers: McpServersValue;
  /** The workspace the app works in (none said: no workspace selected). */
  workspace?: { id: string; groupId: string; name: string; kind?: string };
};

let script: Script;
let core: ReturnType<typeof createScriptedCore>;
/** How the core answers each call, by name (a call with none answers null). */
let answers: Record<string, (params: Record<string, unknown>) => unknown>;
/** The topics the UI subscribed to. */
let subscribed: Record<string, unknown>[];
let nextNotice = 0;

const signedIn = (userId: string): SessionValue => ({
  phase: "signed_in",
  userId,
  audience: "https://api.comma.test",
  sessionId: `session-${userId}`,
});

/** Changes what the core says, and sends it to each subscriber (they get it on the next `flush`). */
function say(change: Partial<Script>) {
  Object.assign(script, change);
  for (const topic of [
    "plugins",
    "pluginNotices",
    "skills",
    "session",
    "pluginToolGroups",
    "pluginStations",
    "pluginSources",
    "mcpServers",
  ])
    core.changed(topic);
}

/** The core says something went wrong (or what to open next), for one window to say. */
function notify(notice: Omit<PluginNotice, "id" | "workspace">) {
  say({ notices: [...script.notices, { ...notice, workspace: WS, id: ++nextNotice }] });
}

function installed(plugin: CommaPlugin): CommaPlugin {
  return { ...plugin, installed: true };
}

/** The catalog with `plugin` as the core last read it. */
function withPlugin(plugin: CommaPlugin) {
  const catalog = script.catalog as readonly CommaPlugin[];
  return catalog.map((p) => (p.id === plugin.id ? plugin : p));
}

function scriptedCore() {
  return createScriptedCore({
    values: (topic) => {
      switch (topic.topic) {
        case "plugins":
          return Array.isArray(script.catalog)
            ? catalogValue(script.catalog, script.activity)
            : script.catalog;
        case "pluginNotices":
          return { notices: script.notices };
        case "skills":
          return topic.workspace === WS ? script.skills : undefined;
        case "session":
          return script.session;
        case "pluginToolGroups":
          return script.toolGroups;
        case "pluginStations":
          return (
            script.stations ?? {
              stations: null,
              error: null,
              pending: null,
            }
          );
        case "pluginSources":
          return (
            script.personalSources ?? {
              sources: null,
              error: null,
              confirmation: null,
              pending: null,
            }
          );
        case "mcpServers":
          return script.mcpServers;
        case "workspace":
          return script.workspace
            ? { status: "ready", workspace: script.workspace, selected: true }
            : undefined;
        default:
          return undefined;
      }
    },
    calls: (name, params) => answers[name]?.(params as Record<string, unknown>) ?? null,
    onSubscribe: (topic) => subscribed.push(topic),
  });
}

/** A window on the test's core: its UI, and the core's notices said in it. */
function inWindow(ui: ReactNode) {
  return core.wrap(
    <>
      <PluginNotices />
      {ui}
    </>
  );
}

function render(ui: ReactNode) {
  return renderUI(inWindow(ui));
}

/** A user whose waits run on the fake clock. */
function setupUser() {
  return userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
}

/** Presses a button and lets what it starts finish. */
async function press(element: Element) {
  fireEvent.click(element);
  await flush();
}

/** The window gets the focus back from the browser. */
async function focusWindow() {
  window.dispatchEvent(new Event("focus"));
  await flush();
}

/** The onboarding's apps card, down to its Connect for Linear. */
function OnboardingConnectLinear() {
  const { connect } = useOnboardingPlugins({
    workspace: { status: "ready", workspaceId: "wsp_1" },
  });
  return (
    <button onClick={() => connect("linear")} type="button">
      Connect Linear
    </button>
  );
}

const notionPlugin: CommaPlugin = {
  brand: "notion",
  category: "Integrations",
  description: "Search and update your workspace",
  id: "notion",
  installed: true,
  locked: false,
  mcps: [{ id: "notion-mcp", name: "Notion" }],
  name: "Notion",
  skills: [{ id: "search-workspace", name: "Search workspace" }],
  summary: "Search and update your workspace",
};

const linearPlugin: CommaPlugin = {
  brand: "linear",
  category: "Integrations",
  description: "Plan and track product work",
  id: "linear",
  installed: false,
  locked: false,
  mcps: [{ id: "linear-mcp", name: "Linear" }],
  name: "Linear",
  skills: [],
  summary: "Plan and track product work",
};

const availablePlugins = [
  linearPlugin,
  {
    ...linearPlugin,
    brand: "github",
    id: "github",
    mcps: [],
    name: "GitHub",
    summary: "Work with repositories",
  },
  {
    ...linearPlugin,
    brand: "slack",
    id: "slack",
    mcps: [],
    name: "Slack",
    summary: "Collaborate with your team",
  },
  {
    ...linearPlugin,
    brand: "google",
    id: "google",
    mcps: [],
    name: "Google",
    summary: "Search across Google Workspace",
  },
  {
    ...linearPlugin,
    brand: "notion",
    id: "knowledge-base",
    mcps: [],
    name: "Knowledge Base",
    summary: "Keep shared guidance easy to find",
  },
  {
    ...linearPlugin,
    brand: "linear",
    id: "project-planning",
    mcps: [],
    name: "Project Planning",
    summary: "Plan milestones and track delivery",
  },
  {
    ...linearPlugin,
    brand: "slack",
    id: "release-coordination",
    mcps: [],
    name: "Release Coordination",
    summary: "Keep launch communication in sync",
  },
] satisfies readonly CommaPlugin[];

const skills: Skill[] = [
  {
    description: "Summarize a long thread",
    location: "skills/summarize/SKILL.md",
    name: "summarize",
    skill_id: "summarize",
    source: "custom",
  },
  {
    description: "Draft a weekly report",
    location: "skills/report/SKILL.md",
    name: "weekly-report",
    skill_id: "weekly-report",
    source: "system",
  },
];

const weeklyReport: SkillDetail = {
  content:
    "---\nname: weekly-report\ndescription: Draft a weekly report\n---\n\n# Reporting steps\n\nCollect finished tasks.",
  description: "Draft a weekly report",
  files: ["SKILL.md", "references/format.md"],
  location: "skills/report/SKILL.md",
  name: "weekly-report",
  skill_id: "weekly-report",
  source: "system",
};

/** An install the core has not answered yet: `answer` ends it as the core would. */
function pendingInstall() {
  const { promise, resolve, reject } = Promise.withResolvers<PluginInstallAnswer>();
  return { promise, answer: resolve, fail: reject };
}

describe("PluginsRoute", () => {
  beforeEach(() => {
    nextNotice = 0;
    subscribed = [];
    script = {
      catalog: [notionPlugin, linearPlugin],
      activity: {},
      notices: [],
      skills: { status: "ready", skills },
      session: signedIn("user-1"),
      toolGroups: { groups: [], error: null, pending: null },
      mcpServers: { servers: [], error: null },
    };
    answers = {
      // A notice goes to the one window that claims it.
      "plugin.notice.claim": ({ id }) => {
        say({ notices: script.notices.filter((notice) => notice.id !== id) });
        return true;
      },
      "plugin.install": () => {
        say({ catalog: withPlugin(installed(linearPlugin)) });
        return {};
      },
      "plugin.uninstall": () => {
        say({ catalog: withPlugin({ ...notionPlugin, installed: false }) });
        return null;
      },
      "skills.detail": () => weeklyReport,
      "skills.file": () => ({
        content: "# Report format\n\nOne section per project.",
        path: "references/format.md",
      }),
    };
    core = scriptedCore();
    harness.navigate.mockReset();
    harness.openNativePlatformExternalUrl.mockReset();
    harness.openNativePlatformExternalUrl.mockResolvedValue(undefined);
  });

  it("shows a scan's code while the member confirms in Lark, and cancels it on Cancel", async () => {
    // The core asks the server until the member confirmed (core test: "shows a
    // scan's code, asks at its interval ...").
    const larkPlugin = { ...linearPlugin, id: "lark", name: "Lark", brand: "lark" };
    script.catalog = [notionPlugin, larkPlugin];
    script.activity = { lark: "scanning" };
    const writeText = vi.fn(async () => ({ ok: true as const }));
    installNativeBridgeMock({ clipboard: { writeText }, platform: "electron" });
    render(<PluginsRoute />);
    await flush();

    const dialog = screen.getByRole("dialog", { name: "Connect Lark" });
    expect(
      within(dialog).getByRole("figure", { name: "Code to scan with Lark" })
    ).toBeVisible();
    expect(within(dialog).getByRole("status")).toHaveTextContent(
      "Waiting for you to confirm in Lark"
    );

    await press(within(dialog).getByRole("button", { name: "Open in Lark" }));
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledWith(
      "https://open.larksuite.com/page/cli?user_code=TEST"
    );

    // The link also goes to the clipboard, for a browser or device signed in to Lark.
    await press(within(dialog).getByRole("button", { name: "Copy Link" }));
    expect(writeText).toHaveBeenCalledWith({
      text: "https://open.larksuite.com/page/cli?user_code=TEST",
    });

    await press(within(dialog).getByRole("button", { name: "Cancel" }));
    expect(core.sentTo("plugin.cancel")).toEqual([{ plugin: "lark", workspace: WS }]);

    say({ activity: {} });
    await flush();
    expect(screen.queryByRole("dialog", { name: "Connect Lark" })).toBeNull();
  });

  it("keeps a selected team workspace still being set up while its catalog falls back to another", async () => {
    script.workspace = {
      id: "wsp_team",
      groupId: "grp_team",
      name: "Acme",
      kind: "team",
    };
    script.catalog = [notionPlugin];
    render(<PluginsRoute />);
    await flush();

    // The catalog is of WS, the first workspace that can have plugins: the app stays in the team workspace.
    expect(screen.getByRole("heading", { name: "Installed" })).toBeVisible();
    expect(core.sentTo("workspace.select")).toEqual([]);
  });

  it("reports loading until the plugin catalog is ready", async () => {
    script.catalog = { status: "loading" };
    render(<PluginsRoute />);
    await flush();

    const loading = screen.getByRole("status");
    expect(loading).toHaveAccessibleName("Loading…");
    expect(loading).toHaveAttribute("aria-busy", "true");

    say({ catalog: [notionPlugin, linearPlugin] });
    await flush();
    expect(screen.getByRole("heading", { name: "Installed" })).toBeVisible();
    expect(loading).not.toBeInTheDocument();
  });

  it("releases a stalled first request and ignores its late success after retry", async () => {
    // The core gives a request with no answer up after 30 s and keeps nothing of
    // its late answer (core test: "lets an install that never answered go after
    // 30 s, and keeps nothing of its late answer").
    const first = pendingInstall();
    answers["plugin.install"] = () => {
      say({ activity: { linear: "installing" } });
      return first.promise;
    };
    render(
      <>
        <PluginsRoute />
        <Toaster />
      </>
    );
    await flush();
    await press(screen.getByRole("button", { name: "Add Linear" }));
    expect(core.sentTo("plugin.install")).toEqual([
      { plugin: "linear", workspace: WS },
    ]);
    expect(screen.getByRole("button", { name: "Add Linear" })).toBeDisabled();

    say({ activity: {} });
    notify({ kind: "install_timed_out", origin: "plugins", plugin: "linear" });
    first.answer({});
    await flush();
    expect(screen.getByRole("button", { name: "Add Linear" })).not.toBeDisabled();
    expect(
      screen.getByText("The connection request timed out. Try adding the plugin again.")
    ).toBeVisible();
    expect(screen.getByRole("button", { name: "Add Linear" })).toBeVisible();
    expect(harness.navigate).not.toHaveBeenCalled();

    answers["plugin.install"] = () => {
      say({ catalog: withPlugin(installed(linearPlugin)), activity: {} });
      return {};
    };
    await press(screen.getByRole("button", { name: "Add Linear" }));
    // The confirmed retry stays in Plugins and shows the plugin as added.
    expect(screen.queryByRole("button", { name: "Add Linear" })).toBeNull();
    expect(core.sentTo("plugin.install")).toHaveLength(2);
    expect(harness.navigate).not.toHaveBeenCalled();
  });

  it("continues authorization while Plugins is unmounted and completes after returning", async () => {
    answers["plugin.install"] = () => {
      say({ activity: { linear: "authorizing" } });
      return { authorizationUrl: "https://linear.app/oauth" };
    };
    const view = (show: boolean) => inWindow(show ? <PluginsRoute /> : <div>Home</div>);
    const page = renderUI(view(true));
    await flush();
    await press(screen.getByRole("button", { name: "Add Linear" }));
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledWith(
      "https://linear.app/oauth"
    );
    page.rerender(view(false));
    await flush();
    // The core goes on checking with no page showing the catalog, and finds the
    // browser done (core test: "keeps checking an authorization while no page
    // shows the catalog").
    say({ catalog: withPlugin(installed(linearPlugin)), activity: {} });
    await flush();
    page.rerender(view(true));
    await flush();
    expect(
      screen.getByRole("button", { name: "View Linear plugin details" })
    ).toBeVisible();
    expect(core.sentTo("plugin.install")).toHaveLength(1);
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
    expect(screen.queryByRole("button", { name: "Add Linear" })).toBeNull();
    expect(harness.navigate).not.toHaveBeenCalled();
  });

  it("cancels the old account's request when its session ends", async () => {
    // The core stops the old account's request (core test: "stops an install
    // under way when another account signs in, and says nothing of it").
    const first = pendingInstall();
    answers["plugin.install"] = () => {
      say({ activity: { linear: "installing" } });
      return first.promise;
    };
    render(<PluginsRoute />);
    await flush();
    await press(screen.getByRole("button", { name: "Add Linear" }));
    expect(core.sentTo("plugin.install")).toHaveLength(1);
    say({ session: signedIn("someone-else"), activity: {} });
    first.fail(Object.assign(new Error("cancelled"), { code: "cancelled" }));
    await flush();
    expect(harness.navigate).not.toHaveBeenCalled();
    expect(harness.openNativePlatformExternalUrl).not.toHaveBeenCalled();
  });

  it("keeps a plugin uninstalled until its install authorization completes", async () => {
    const user = setupUser();
    const firstInstall = pendingInstall();
    answers["plugin.install"] = () => {
      say({ activity: { linear: "installing" } });
      return firstInstall.promise;
    };
    answers["plugin.authorization.check"] = () => {
      say({ catalog: withPlugin(installed(linearPlugin)), activity: {} });
      return null;
    };
    render(<PluginsRoute />);
    await flush();

    expect(screen.getByRole("heading", { name: "Plugins" })).toBeVisible();
    expect(screen.getByRole("heading", { name: "Installed" })).toBeVisible();
    expect(
      document.querySelector(
        '[data-plugin-brand="linear"] [data-provider-logo="linear"]'
      )
    ).not.toBeNull();
    expect(
      document.querySelector(
        '[data-plugin-brand="notion"] [data-provider-logo="notion"]'
      )
    ).not.toBeNull();

    await user.click(screen.getByRole("button", { name: "Add Linear" }));
    await flush();

    expect(screen.getByRole("button", { name: "Add Linear" })).toBeDisabled();
    expect(
      screen.getByRole("button", { name: "Add Linear" }).querySelector(".animate-spin")
    ).not.toBeNull();
    say({ activity: { linear: "authorizing" } });
    firstInstall.answer({
      authorizationUrl: "https://linear.app/oauth/authorize?state=state-1",
    });
    await flush();

    expect(core.sentTo("plugin.install")).toEqual([
      { plugin: "linear", workspace: WS },
    ]);
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledWith(
      "https://linear.app/oauth/authorize?state=state-1"
    );
    expect(screen.getByRole("button", { name: "Add Linear" })).not.toBeDisabled();

    // The core checks the authorization at once (core test: "checks an
    // authorization at once when a window gets the focus back").
    await focusWindow();

    expect(screen.queryByRole("button", { name: "Add Linear" })).toBeNull();
    expect(core.sentTo("plugin.authorization.check")).toEqual([{}]);
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
    expect(harness.navigate).not.toHaveBeenCalled();
    expect(
      screen.getByRole("button", { name: "View Linear plugin details" })
    ).toBeVisible();
  });

  it("installs an app the onboarding window left authorizing once the user finishes in the browser", async () => {
    const user = setupUser();
    answers["plugin.install"] = () => {
      say({ activity: { linear: "authorizing" } });
      return {
        authorizationUrl: "https://linear.app/oauth/authorize?state=onboarding-state",
      };
    };
    answers["plugin.authorization.check"] = () => {
      say({ catalog: withPlugin(installed(linearPlugin)), activity: {} });
      return null;
    };
    const onboardingWindow = renderUI(inWindow(<OnboardingConnectLinear />));
    render(<PluginsRoute />);
    await flush();
    expect(screen.getByRole("button", { name: "Add Linear" })).toBeEnabled();

    // The onboarding window opens Linear's consent, then closes with it still
    // open in the browser; the user finishes it there and comes back.
    await user.click(screen.getByRole("button", { name: "Connect Linear" }));
    await flush();
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
    expect(core.sentTo("plugin.install")).toEqual([
      { origin: "onboarding", plugin: "linear", workspace: WS },
    ]);
    onboardingWindow.unmount();
    await focusWindow();

    expect(screen.queryByRole("button", { name: "Add Linear" })).toBeNull();
    expect(core.sentTo("plugin.authorization.check")).toEqual([{}]);
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
  });

  it("says why a scan the server kept failing ended", async () => {
    const user = setupUser();
    answers["plugin.install"] = () => {
      notify({
        kind: "scan_failed",
        origin: "plugins",
        plugin: "linear",
        scan: "failed",
        reason: "unavailable",
      });
      return {};
    };
    render(
      <>
        <PluginsRoute />
        <Toaster />
      </>
    );
    await flush();

    await user.click(screen.getByRole("button", { name: "Add Linear" }));
    await flush();
    expect(screen.getByText("The bot could not be made.")).toBeVisible();
    expect(
      screen.getByText("The service isn’t available right now. Try again in a moment.")
    ).toBeVisible();
  });

  it("says why a member's own sign-in was refused before it began, and who fixes it", async () => {
    // The core says a refusal in the server's first answer as a failed scan
    // (core test: "says why a Team member's sign-in was refused before it began").
    const user = setupUser();
    const refusals = [
      [
        "member_not_in_directory",
        "Your organization's directory has no account with your Comma email. Ask your admin to add this email to your account there, or sign in to Comma with your work email.",
      ],
      [
        "directory_unavailable",
        "Comma couldn't look you up in your organization's directory. Ask your admin to add the contact:user.id:readonly permission to the organization's app and publish a new version.",
      ],
      [
        "linear organization app is not configured",
        "Your organization hasn't set up an app for this sign-in. Ask your admin to set one up in Comma for Teams under Settings → Integrations → OAuth apps.",
      ],
      [
        "member_email_missing",
        "Your Comma account has no email to match. Sign in to Comma with your work email.",
      ],
    ] as const;
    answers["plugin.install"] = () => {
      notify({
        kind: "scan_failed",
        origin: "plugins",
        plugin: "linear",
        scan: "failed",
        scanStep: "member",
        message: refusals[core.sentTo("plugin.install").length - 1]![0],
      });
      return {};
    };
    render(
      <>
        <PluginsRoute />
        <Toaster />
      </>
    );
    await flush();

    for (const [code, words] of refusals) {
      await user.click(screen.getByRole("button", { name: "Add Linear" }));
      await flush();
      expect(screen.getByText(words)).toBeVisible();
      expect(screen.queryByText(code)).toBeNull();
    }
  });

  it("says why an install failed in the reader's words, never the server's code", async () => {
    // The core words the server's code (core test: "words a refused install by
    // the server's code, and an unanswered one as timed out after 30 s").
    const user = setupUser();
    const reasons = ["unavailable", "generic"] as const;
    answers["plugin.install"] = () => {
      notify({
        kind: "install_failed",
        origin: "plugins",
        plugin: "linear",
        reason: reasons[core.sentTo("plugin.install").length - 1]!,
      });
      return {};
    };
    render(
      <>
        <PluginsRoute />
        <Toaster />
      </>
    );
    await flush();

    await user.click(screen.getByRole("button", { name: "Add Linear" }));
    await flush();
    expect(screen.getByText("Couldn’t add the plugin.")).toBeVisible();
    expect(
      screen.getByText("The service isn’t available right now. Try again in a moment.")
    ).toBeVisible();

    // A code with no wording of its own reads as a general failure.
    await user.click(screen.getByRole("button", { name: "Add Linear" }));
    await flush();
    expect(screen.getByText("Something went wrong. Try again.")).toBeVisible();
    expect(screen.queryByText(/upstream_unavailable|internal_error/)).toBeNull();
  });

  it("words a failure started from the onboarding for its apps, without sending the user to Plugins", async () => {
    const user = setupUser();
    answers["plugin.install"] = () => {
      notify({
        kind: "install_failed",
        origin: "onboarding",
        plugin: "linear",
        reason: "unavailable",
      });
      return {};
    };
    render(
      <>
        <OnboardingConnectLinear />
        <Toaster />
      </>
    );

    await user.click(screen.getByRole("button", { name: "Connect Linear" }));
    await flush();
    expect(core.sentTo("plugin.install")).toEqual([
      { origin: "onboarding", plugin: "linear", workspace: WS },
    ]);
    expect(screen.getByText("Couldn’t connect the app.")).toBeVisible();
    expect(
      screen.getByText("The service isn’t available right now. Try again in a moment.")
    ).toBeVisible();
    expect(screen.queryByText(/plugin/i)).toBeNull();
  });

  it("words an onboarding authorization that times out in another window for its apps", async () => {
    const user = setupUser();
    answers["plugin.install"] = () => {
      say({ activity: { linear: "authorizing" } });
      return {};
    };
    const onboardingWindow = renderUI(inWindow(<OnboardingConnectLinear />));
    render(<Toaster />);

    // The onboarding window closed with Linear's consent open, which the user
    // never finishes.
    await user.click(screen.getByRole("button", { name: "Connect Linear" }));
    await flush();
    expect(core.sentTo("plugin.install")).toHaveLength(1);
    onboardingWindow.unmount();
    await flush();
    // Two minutes on, the core gives it up, for the window still open to say
    // (core test: "gives an authorization up after two minutes, and one window
    // says so").
    say({ activity: {} });
    notify({
      kind: "authorization_timed_out",
      origin: "onboarding",
      plugin: "linear",
    });
    await flush();

    expect(
      screen.getByText("Authorization timed out. Try connecting the app again.")
    ).toBeVisible();
    expect(screen.queryByText(/Plugins/)).toBeNull();
  });

  it("retries pending authorization without focus or reopening the browser", async () => {
    answers["plugin.install"] = () => {
      say({ activity: { linear: "authorizing" } });
      return { authorizationUrl: "https://linear.app/oauth" };
    };
    render(<PluginsRoute />);
    await flush();
    await press(screen.getByRole("button", { name: "Add Linear" }));
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
    // The core checks every 2 s by itself (core test: "opens its authorization,
    // checks it every 2 s, and shows it installed once the browser is done").
    say({ activity: { linear: "verifying" } });
    await flush();
    say({ activity: { linear: "authorizing" } });
    await flush();
    say({ catalog: withPlugin(installed(linearPlugin)), activity: {} });
    await flush();
    expect(screen.queryByRole("button", { name: "Add Linear" })).toBeNull();
    expect(core.sentTo("plugin.install")).toHaveLength(1);
    expect(core.sentTo("plugin.authorization.check")).toEqual([]);
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
  });

  it("releases a hanging verification at the deadline and ignores its late success", async () => {
    // The core lets the check go at the authorization's deadline and keeps
    // nothing of its late answer (core test: "lets a check still under way at
    // the deadline go, and keeps nothing of its late answer").
    answers["plugin.install"] = () => {
      say({ activity: { linear: "authorizing" } });
      return {};
    };
    render(<PluginsRoute />);
    await flush();
    await press(screen.getByRole("button", { name: "Add Linear" }));
    say({ activity: { linear: "verifying" } });
    await flush();
    expect(screen.getByRole("button", { name: "Add Linear" })).toBeDisabled();
    say({ activity: {} });
    notify({ kind: "authorization_timed_out", origin: "plugins", plugin: "linear" });
    await flush();
    expect(screen.getByRole("button", { name: "Add Linear" })).not.toBeDisabled();
    const newAttempt = pendingInstall();
    answers["plugin.install"] = () => {
      say({ activity: { linear: "installing" } });
      return newAttempt.promise;
    };
    await press(screen.getByRole("button", { name: "Add Linear" }));
    expect(core.sentTo("plugin.install")).toHaveLength(2);
    expect(screen.getByRole("button", { name: "Add Linear" })).toBeDisabled();
    say({ activity: {} });
    newAttempt.answer({});
    await flush();
    expect(screen.getByRole("button", { name: "Add Linear" })).not.toBeDisabled();
  });

  it("retains the attempt after a transient verification failure", async () => {
    answers["plugin.install"] = () => {
      say({ activity: { linear: "authorizing" } });
      return { authorizationUrl: "https://linear.app/oauth" };
    };
    render(<PluginsRoute />);
    await flush();
    await press(screen.getByRole("button", { name: "Add Linear" }));
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
    // The check the focus starts fails; the core keeps the attempt and checks it
    // again 2 s on (core test: "checks the same attempt again after a check that
    // failed").
    await focusWindow();
    expect(core.sentTo("plugin.authorization.check")).toEqual([{}]);
    expect(screen.getByRole("button", { name: "Add Linear" })).toBeVisible();
    say({ catalog: withPlugin(installed(linearPlugin)), activity: {} });
    await flush();
    expect(screen.queryByRole("button", { name: "Add Linear" })).toBeNull();
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
  });

  it("treats closing an unfinished authorization page as cancellation", async () => {
    // The core ends the authorization when a check finds the attempt not
    // finished, and checks nothing more (core test: "lets an authorization go
    // when a check finds it unfinished, and checks nothing more").
    const user = setupUser();
    answers["plugin.install"] = () => {
      say({ activity: { linear: "authorizing" } });
      return { authorizationUrl: "https://linear.app/oauth/authorize?state=state-1" };
    };
    answers["plugin.authorization.check"] = () => {
      say({ activity: {} });
      return null;
    };
    render(<PluginsRoute />);
    await flush();

    await user.click(screen.getByRole("button", { name: "Add Linear" }));
    await flush();
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
    expect(screen.getByRole("button", { name: "Add Linear" })).not.toBeDisabled();

    await focusWindow();

    expect(core.sentTo("plugin.authorization.check")).toEqual([{}]);
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
    expect(screen.getByRole("button", { name: "Add Linear" })).toBeVisible();

    await focusWindow();
    expect(core.sentTo("plugin.install")).toHaveLength(1);
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(1);
    expect(screen.getByRole("button", { name: "Add Linear" })).toBeVisible();
  });

  it("opens the next authorization after a completed partial install", async () => {
    // A check that finds the next account's attempt has the core say where to
    // authorize it (core test: "has one window open the next attempt a check
    // finds, and checks that one").
    const user = setupUser();
    const google: CommaPlugin = {
      ...linearPlugin,
      brand: "google",
      id: "google",
      name: "Google",
    };
    script.catalog = [google];
    answers["plugin.install"] = () => {
      say({ activity: { google: "authorizing" } });
      return {
        authorizationUrl: "https://accounts.google.com/gmail?state=gmail-state",
      };
    };
    answers["plugin.authorization.check"] = () => {
      notify({
        kind: "authorize",
        origin: "plugins",
        plugin: "google",
        url: "https://accounts.google.com/calendar?state=calendar-state",
      });
      answers["plugin.authorization.check"] = () => {
        say({ catalog: [installed(google)], activity: {} });
        return null;
      };
      return null;
    };
    render(<PluginsRoute />);
    await flush();

    await user.click(screen.getByRole("button", { name: "Add Google" }));
    await flush();
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledWith(
      "https://accounts.google.com/gmail?state=gmail-state"
    );

    await focusWindow();
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledWith(
      "https://accounts.google.com/calendar?state=calendar-state"
    );
    expect(core.sentTo("plugin.authorization.check")).toEqual([{}]);
    expect(screen.getByRole("button", { name: "Add Google" })).not.toBeDisabled();

    await focusWindow();
    expect(core.sentTo("plugin.authorization.check")).toEqual([{}, {}]);
    expect(screen.queryByRole("button", { name: "Add Google" })).toBeNull();
    expect(core.sentTo("plugin.install")).toEqual([
      { plugin: "google", workspace: WS },
    ]);
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledTimes(2);
  });

  it("uses the supplied Google artwork throughout the plugin catalog and detail", async () => {
    const name = "Google";
    const logo = "google";
    const user = setupUser();
    script.catalog = [
      { ...notionPlugin, id: "feishu", brand: "feishu", name: "Feishu" },
      notionPlugin,
      ...availablePlugins,
    ];

    const { container } = render(<PluginsRoute />);
    await flush();
    expect(screen.getByRole("heading", { name: "Plugins" })).toBeVisible();

    for (const brand of ["github", "google", "linear", "notion", "slack"]) {
      expect(
        container.querySelector(
          `[data-plugin-brand="${brand}"] [data-provider-logo="${brand}"]`
        )
      ).toBeInTheDocument();
    }

    await user.click(
      screen.getByRole("button", { name: "Show all Integrations plugins" })
    );
    await user.click(
      screen.getByRole("button", { name: `View ${name} plugin details` })
    );
    await flush();
    expect(
      container.querySelector(
        `[data-slot="plugin-detail"] [data-provider-logo="${logo}"]`
      )
    ).toBeInTheDocument();
  });

  it("keeps unreleased Feishu out of catalog browsing and search", async () => {
    // The core keeps it off the lists it gives the page (core test: "keeps
    // Feishu off the Plugins page's lists").
    const user = setupUser();
    script.catalog = [
      { ...notionPlugin, id: "feishu", brand: "feishu", name: "Feishu" },
      ...availablePlugins,
    ];
    render(<PluginsRoute />);
    await flush();
    await user.click(
      screen.getByRole("button", { name: "Show all Integrations plugins" })
    );
    expect(
      screen.getByRole("button", { name: "View Google plugin details" })
    ).toBeVisible();
    expect(
      screen.queryByRole("button", { name: "View Feishu plugin details" })
    ).toBeNull();
    await user.type(screen.getByRole("textbox", { name: "Search plugins" }), "Feishu");
    expect(screen.getByText("No plugins found")).toBeVisible();
    expect(core.sentTo("plugin.install")).toEqual([]);
  });

  it("shows a skill loading state instead of an empty catalog", async () => {
    const user = setupUser();
    script.skills = { status: "loading", skills: [] };
    render(<PluginsRoute />);
    await flush();
    await user.click(screen.getByRole("tab", { name: "Skills" }));
    expect(screen.queryByText("No skills found")).toBeNull();
    expect(screen.getByRole("status", { name: "Loading…" })).toHaveAttribute(
      "aria-busy",
      "true"
    );
  });

  it("retries failed skill loads without poisoning the catalog cache", async () => {
    // The core keeps nothing of a failed read and reads again at once on
    // `skills.refresh` (core test: "says a failed read failed, keeps nothing for
    // it, and reads again at once on retry").
    const user = setupUser();
    script.skills = { status: "error", skills: [] };
    answers["skills.refresh"] = () => {
      say({ skills: { status: "ready", skills } });
      return null;
    };
    render(<PluginsRoute />);
    await flush();
    await user.click(screen.getByRole("tab", { name: "Skills" }));
    expect(screen.getByRole("alert")).toHaveTextContent("Couldn’t load skills.");
    expect(screen.queryByText("No skills found")).toBeNull();
    await user.click(screen.getByRole("tab", { name: "Plugins" }));
    expect(screen.queryByRole("alert")).toBeNull();
    expect(screen.getByText("Notion")).toBeVisible();
    await user.click(screen.getByRole("tab", { name: "Skills" }));
    await user.click(screen.getByRole("button", { name: "Retry" }));
    await flush();
    expect(screen.getByText("summarize")).toBeVisible();
    expect(core.sentTo("skills.refresh")).toEqual([{ workspace: WS }]);
    expect(screen.queryByRole("alert")).toBeNull();
  });

  it("refetches immediately after reopening a failed skill catalog", async () => {
    const user = setupUser();
    script.skills = { status: "error", skills: [] };
    answers["skills.refresh"] = () => {
      say({ skills: { status: "ready", skills } });
      return null;
    };
    const first = render(<PluginsRoute />);
    await flush();
    await user.click(screen.getByRole("tab", { name: "Skills" }));
    expect(screen.getByRole("alert")).toHaveTextContent("Couldn’t load skills.");
    expect(core.sentTo("skills.refresh")).toEqual([]);
    first.unmount();
    render(<PluginsRoute />);
    await flush();
    await user.click(screen.getByRole("tab", { name: "Skills" }));
    expect(screen.getByText("summarize")).toBeVisible();
    expect(core.sentTo("skills.refresh")).toEqual([{ workspace: WS }]);
  });

  it("shows the empty skill state only after a successful empty response", async () => {
    const user = setupUser();
    script.skills = { status: "ready", skills: [] };
    render(<PluginsRoute />);
    await flush();
    await user.click(screen.getByRole("tab", { name: "Skills" }));
    expect(screen.getByText("No skills found")).toBeVisible();
    expect(screen.queryByRole("alert")).toBeNull();
    expect(screen.queryByRole("button", { name: "Retry" })).toBeNull();
  });

  it("lists, categorizes, and searches workspace skills on the Skills tab", async () => {
    const user = setupUser();
    render(<PluginsRoute />);
    await flush();

    await user.click(screen.getByRole("tab", { name: "Skills" }));

    expect(subscribed).toContainEqual({ topic: "skills", workspace: WS });
    expect(screen.getByRole("heading", { level: 1, name: "Skills" })).toBeVisible();
    expect(screen.getByText("summarize")).toBeVisible();
    expect(screen.queryByText("weekly-report")).toBeNull();
    expect(screen.queryByText("Notion")).toBeNull();

    await user.click(screen.getByRole("button", { name: "System" }));
    expect(screen.getByText("Draft a weekly report")).toBeVisible();
    expect(screen.queryByText("summarize")).toBeNull();

    await user.type(screen.getByRole("textbox", { name: "Search skills" }), "summ");
    expect(screen.getByText("summarize")).toBeVisible();
    expect(screen.queryByText("weekly-report")).toBeNull();

    await user.click(screen.getByRole("tab", { name: "Plugins" }));
    expect(screen.getByRole("textbox", { name: "Search plugins" })).toHaveValue("");
    expect(screen.getByText("Notion")).toBeVisible();
  });

  it("opens a skill as a second-level page with its rendered instructions", async () => {
    // The core reads them (core test: "reads one skill and one of its files when
    // a page opens them").
    const user = setupUser();
    const { container } = render(<PluginsRoute />);
    await flush();

    await user.click(screen.getByRole("tab", { name: "Skills" }));
    await user.click(screen.getByRole("button", { name: "System" }));
    await user.click(
      screen.getByRole("button", { name: "View weekly-report skill details" })
    );

    expect(core.sentTo("skills.detail")).toEqual([
      { workspace: WS, skill: "weekly-report" },
    ]);
    expect(
      screen.getByRole("heading", { level: 1, name: "weekly-report" })
    ).toBeVisible();
    // The skill's file arrives after the detail page opens.
    expect(await screen.findByText("Reporting steps")).toBeVisible();
    const fileContent = container.querySelector('[data-slot="skill-file-content"]');
    expect(fileContent).not.toHaveTextContent("name: weekly-report");

    // Source view shows the raw file, front matter included.
    await user.click(screen.getByRole("button", { name: "Source" }));
    await flush();
    expect(fileContent).toHaveTextContent("name: weekly-report");
    expect(fileContent).toHaveTextContent("# Reporting steps");

    // A reference file loads on demand and keeps the chosen view.
    await user.click(screen.getByRole("button", { name: "format.md" }));
    expect(core.sentTo("skills.file")).toEqual([
      { workspace: WS, skill: "weekly-report", path: "references/format.md" },
    ]);
    await flush();
    // Highlighting splits a source line into token spans, so read the line as text.
    expect(fileContent).toHaveTextContent("# Report format");
    await user.click(screen.getByRole("button", { name: "Rendered" }));
    expect(screen.getByRole("heading", { name: "Report format" })).toBeVisible();

    // "Try in Chat" hands the skill's mention to Home's composer.
    await user.click(screen.getByRole("button", { name: "Try in Chat weekly-report" }));
    expect(harness.navigate).toHaveBeenCalledWith({
      search: { draft: "/weekly-report " },
      to: "/",
    });

    await user.click(screen.getByRole("button", { name: "Back to skills" }));
    expect(screen.getByRole("tab", { name: "Skills" })).toHaveAttribute(
      "aria-selected",
      "true"
    );
    expect(screen.getByRole("button", { name: "System" })).toHaveAttribute(
      "aria-pressed",
      "true"
    );
  });

  it("opens, reveals, and copies a skill's Markdown from its actions menu", async () => {
    const downloadRef = "dnl1_9Sm2XQ0pW7hVn4Lr8Tc6Jd1Fb3Zy5Ku0Ae7Ri2Ot4Gx";
    const saveDownload = vi.fn(async () => ({
      downloadRef,
      fileName: "weekly-report.md",
      status: "saved" as const,
    }));
    const openDownload = vi.fn(async () => ({ status: "opened" as const }));
    const revealDownload = vi.fn(async () => ({ status: "revealed" as const }));
    const writeText = vi.fn(async () => ({ ok: true as const }));
    installNativeBridgeMock({
      clipboard: { writeText },
      files: { openDownload, revealDownload, saveDownload },
      os: "macos",
      platform: "electron",
    });
    const user = setupUser();
    render(<PluginsRoute />);
    await flush();

    await user.click(screen.getByRole("tab", { name: "Skills" }));
    await user.click(screen.getByRole("button", { name: "System" }));
    await user.click(
      screen.getByRole("button", { name: "View weekly-report skill details" })
    );
    // The skill's file arrives after the detail page opens.
    expect(await screen.findByText("Reporting steps")).toBeVisible();

    await user.click(screen.getByRole("button", { name: "Skill actions" }));
    await flush();
    await user.click(screen.getByRole("menuitem", { name: "Open" }));
    await flush();
    expect(openDownload).toHaveBeenCalledWith({ downloadRef });
    expect(saveDownload).toHaveBeenCalledWith(
      expect.objectContaining({ fileName: "weekly-report.md" })
    );

    await user.click(screen.getByRole("button", { name: "Skill actions" }));
    await flush();
    await user.click(screen.getByRole("menuitem", { name: "Reveal in Finder" }));
    await flush();
    expect(revealDownload).toHaveBeenCalledWith({ downloadRef });
    // The second action reuses the copy the first one placed in Downloads.
    expect(saveDownload).toHaveBeenCalledTimes(1);

    await user.click(screen.getByRole("button", { name: "Skill actions" }));
    await flush();
    await user.click(screen.getByRole("menuitem", { name: "Copy Markdown" }));
    await flush();
    expect(writeText).toHaveBeenCalledWith({
      text: expect.stringContaining("# Reporting steps"),
    });
  });

  it("opens an installed plugin detail and uninstalls it", async () => {
    // The core asks the server and keeps what it answers (core test:
    // "uninstalls, and says what the server said when it could not").
    const user = setupUser();
    const { container } = render(<PluginsRoute />);
    await flush();

    expect(screen.getByRole("heading", { name: "Plugins" })).toBeVisible();
    expect(container.querySelector('[data-slot="plugin-catalog"]')).toHaveClass(
      "comma-plugins-route"
    );

    await user.click(
      screen.getByRole("button", { name: "View Notion plugin details" })
    );
    expect(container.querySelector('[data-slot="plugin-detail"]')).toHaveClass(
      "comma-plugins-route"
    );
    expect(screen.getByRole("heading", { level: 1, name: "Notion" })).toBeVisible();
    expect(screen.queryByRole("button", { name: "Connect" })).toBeNull();
    expect(
      container.querySelector(
        '[data-slot="plugin-detail"] li [data-provider-logo="notion"]'
      )
    ).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Uninstall Notion" }));
    await flush();

    expect(core.sentTo("plugin.uninstall")).toEqual([
      { plugin: "notion", workspace: WS },
    ]);
    expect(screen.getByRole("button", { name: "Add to Comma Notion" })).toBeVisible();

    await user.click(screen.getByRole("button", { name: "Back to plugins" }));
    expect(screen.getByRole("heading", { name: "Plugins" })).toBeVisible();
  });

  it("turns a tool group of an installed plugin off with its switch", async () => {
    say({
      catalog: [{ ...notionPlugin, toolGroups: true }, linearPlugin],
      toolGroups: {
        groups: [
          { id: "insights", name: "Insights", category: "Analytics", enabled: true },
          { id: "sql", name: "SQL", category: "Analytics", enabled: true },
          {
            id: "flags",
            name: "Feature flags",
            category: "Flags and experiments",
            enabled: true,
          },
        ],
        error: null,
        pending: null,
      },
    });
    render(<PluginsRoute />);
    await flush();

    await press(screen.getByRole("button", { name: "View Notion plugin details" }));
    expect(subscribed).toContainEqual({
      topic: "pluginToolGroups",
      workspace: WS,
      plugin: "notion",
    });
    // Each category is listed under its own heading, its groups together.
    const analytics = screen.getByRole("region", { name: "Analytics" });
    expect(within(analytics).getAllByRole("switch")).toHaveLength(2);
    const release = screen.getByRole("region", { name: "Flags and experiments" });
    const flags = within(release).getByRole("switch", {
      name: "Turn Feature flags on or off",
    });
    expect(flags).toBeChecked();

    await press(flags);
    expect(core.sentTo("plugin.toolGroup.set")).toEqual([
      { workspace: WS, plugin: "notion", group: "flags", enabled: false },
    ]);
  });

  it("lists the still.fail workspaces it connected and disconnects one, asked first", async () => {
    say({
      catalog: [{ ...notionPlugin, stations: true }, linearPlugin],
      stations: {
        stations: [
          {
            id: "dev_a",
            name: "Acme · desk",
            connected: true,
            connectedAt: "2026-11-08T10:00:00Z",
            workspace: "Acme",
            emoji: null,
            station: "desk",
            stationCount: 3,
          },
          {
            id: "dev_b",
            name: null,
            connected: false,
            connectedAt: null,
            workspace: null,
            emoji: null,
            station: null,
            stationCount: null,
          },
        ],
        error: null,
        pending: null,
      },
    });
    render(<PluginsRoute />);
    await flush();

    await press(screen.getByRole("button", { name: "View Notion plugin details" }));
    expect(subscribed).toContainEqual({
      topic: "pluginStations",
      workspace: WS,
      plugin: "notion",
    });
    expect(screen.getByText("Acme")).toBeVisible();
    expect(screen.getByText("via desk")).toBeVisible();
    expect(screen.getByText("3 stations")).toBeVisible();
    expect(screen.getByText("Not connected yet")).toBeVisible();
    expect(screen.queryByRole("heading", { name: "Notifications" })).toBeNull();

    await press(screen.getByRole("button", { name: "More for Acme" }));
    await flush();
    await press(screen.getByRole("menuitem", { name: "Disconnect" }));
    await flush();
    expect(core.sentTo("plugin.station.disconnect")).toEqual([]);
    const dialog = screen.getByRole("dialog", { name: "Disconnect Acme?" });
    await press(within(dialog).getByRole("button", { name: "Disconnect" }));
    expect(core.sentTo("plugin.station.disconnect")).toEqual([
      { workspace: WS, plugin: "notion", station: "dev_a" },
    ]);
  });

  it("refreshes pending still.fail stations when the connect-line dialog closes", async () => {
    const stillfail = {
      ...notionPlugin,
      id: "stillfail",
      name: "Monoid",
      brand: "stillfail",
      installed: true,
      stations: true,
    };
    script.catalog = [stillfail];
    render(<PluginsRoute />);
    await flush();

    notify({
      kind: "configure",
      origin: "plugins",
      plugin: "stillfail",
      configuration: {
        workspace: WS,
        plugin: stillfail,
        operation: "install",
        setup: {
          format: "show",
          key: "line",
          label: "Connect line",
          value: "comma wss://salix.comma.surf salix_conn_test",
          helpUrl: "https://still.fail",
        },
      },
    });
    await flush();

    const dialog = await screen.findByRole("dialog");
    await press(within(dialog).getByRole("button", { name: "Done" }));
    await flush();
    expect(core.sentTo("plugin.authorization.check")).toEqual([{}]);
  });

  it("reads no tool groups for a plugin whose MCP has none", async () => {
    say({ toolGroups: { groups: null, error: "load_failed", pending: null } });
    render(<PluginsRoute />);
    await flush();

    await press(screen.getByRole("button", { name: "View Notion plugin details" }));
    expect(subscribed).not.toContainEqual(
      expect.objectContaining({ topic: "pluginToolGroups" })
    );
    expect(screen.queryByText("Couldn’t read which tools are on.")).toBeNull();
  });

  describe("installed plugins list", () => {
    it("opens the installed plugins list page from View all and returns via plugin detail", async () => {
      const user = setupUser();
      render(<PluginsRoute />);
      await flush();

      expect(screen.getByRole("heading", { name: "Installed" })).toBeVisible();
      await user.click(
        screen.getByRole("button", { name: "View all installed plugins" })
      );

      expect(
        screen.getByRole("heading", { level: 1, name: "Installed" })
      ).toBeVisible();
      await user.click(
        screen.getByRole("button", { name: "View Notion plugin details" })
      );

      expect(screen.getByRole("heading", { level: 1, name: "Notion" })).toBeVisible();
      await user.click(screen.getByRole("button", { name: "Back to plugins" }));

      // Returning from detail lands back on the installed plugins list.
      expect(
        screen.getByRole("heading", { level: 1, name: "Installed" })
      ).toBeVisible();
      await user.click(screen.getByRole("button", { name: "Back to plugins" }));

      expect(screen.getByRole("tab", { name: "Plugins" })).toBeVisible();
    });
  });

  describe("MCP servers", () => {
    const server = {
      id: "b1",
      name: "Shengcai",
      url: "https://shengcai.example/mcp",
      status: "needs_authorization" as const,
      tools: 0,
    };

    const openMcpsTab = async () => {
      const user = setupUser();
      await user.click(screen.getByRole("tab", { name: "MCPs" }));
      await flush();
    };

    it("adds a server by its address and opens its sign-in", async () => {
      answers["mcpServer.add"] = () => ({
        authorizationUrl: "https://auth.example/go",
      });
      render(<PluginsRoute />);
      await flush();
      await openMcpsTab();

      await press(screen.getByRole("button", { name: "Add MCP server" }));
      await flush();
      fireEvent.change(screen.getByRole("textbox", { name: "Server URL" }), {
        target: { value: " https://shengcai.example/mcp " },
      });
      await press(screen.getByRole("button", { name: "Connect" }));
      await flush();

      expect(core.sentTo("mcpServer.add")).toEqual([
        { workspace: WS, url: "https://shengcai.example/mcp" },
      ]);
      expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledWith(
        "https://auth.example/go"
      );
      expect(screen.queryByRole("textbox", { name: "Server URL" })).toBeNull();
    });

    it("keeps the form and says why when a server cannot be added", async () => {
      answers["mcpServer.add"] = () => {
        throw Object.assign(new Error("mcp_server_unreachable"), {
          code: "mcp_server_unreachable",
        });
      };
      render(<PluginsRoute />);
      await flush();
      await openMcpsTab();

      await press(screen.getByRole("button", { name: "Add MCP server" }));
      await flush();
      fireEvent.change(screen.getByRole("textbox", { name: "Server URL" }), {
        target: { value: "https://nothing.example" },
      });
      await press(screen.getByRole("button", { name: "Connect" }));
      await flush();

      expect(screen.getByRole("alert")).toHaveTextContent(
        "Couldn't connect to this server"
      );
      expect(screen.getByRole("textbox", { name: "Server URL" })).toHaveValue(
        "https://nothing.example"
      );
    });

    it("lists each server with its state and what can be done with it", async () => {
      say({
        mcpServers: {
          servers: [
            server,
            { ...server, id: "b2", name: "Docs", status: "connected", tools: 12 },
            { ...server, id: "b3", name: "Old", status: "failed" },
          ],
          error: null,
        },
      });
      render(<PluginsRoute />);
      await flush();
      await openMcpsTab();

      expect(screen.getByText("Needs sign-in")).toBeInTheDocument();
      expect(screen.getByText("Connected with 12 tools")).toBeInTheDocument();
      expect(screen.getByText("Couldn't connect")).toBeInTheDocument();

      await press(screen.getByRole("button", { name: "Sign in" }));
      await flush();
      expect(core.sentTo("mcpServer.connect")).toEqual([
        { workspace: WS, server: "b1" },
      ]);

      await press(screen.getByRole("button", { name: "Disconnect Old" }));
      await flush();
      expect(core.sentTo("mcpServer.remove")).toEqual([
        { workspace: WS, server: "b3" },
      ]);
    });

    it("filters MCP servers from the MCPs tab search field", async () => {
      say({
        mcpServers: {
          servers: [
            { ...server, id: "b1", name: "Mobbin", status: "connected", tools: 8 },
            {
              ...server,
              id: "b2",
              name: "DiDi MCP Server",
              status: "connected",
              tools: 13,
            },
          ],
          error: null,
        },
      });
      render(<PluginsRoute />);
      await flush();
      expect(screen.queryByRole("button", { name: "Add MCP server" })).toBeNull();
      await openMcpsTab();

      fireEvent.change(screen.getByRole("textbox", { name: "Search MCP servers" }), {
        target: { value: "mobbin" },
      });
      await flush();
      expect(screen.getByText("Mobbin")).toBeInTheDocument();
      expect(screen.queryByText("DiDi MCP Server")).toBeNull();

      fireEvent.change(screen.getByRole("textbox", { name: "Search MCP servers" }), {
        target: { value: "nonexistent" },
      });
      await flush();
      expect(screen.getByText("No MCP servers found")).toBeInTheDocument();
    });
  });

  it("shows a retryable error when the catalog request fails", async () => {
    // The core says why its read failed (core test: "says why a first read
    // failed, and reads again every 10 s until it can").
    const user = setupUser();
    script.catalog = {
      status: "error",
      workspace: WS,
      error: { code: "failed", message: "offline" },
    };
    answers["plugins.refresh"] = () => {
      say({ catalog: [notionPlugin, linearPlugin] });
      return null;
    };
    render(
      <>
        <Toaster />
        <PluginsRoute />
      </>
    );
    await flush();

    const errorToast = screen.getByTestId("plugins-load-error");
    expect(errorToast).toHaveTextContent("Couldn’t load plugins.");
    expect(errorToast).toHaveTextContent("offline");
    await user.click(
      within(errorToast).getByRole("button", { name: "Dismiss notification" })
    );
    // A closed toast leaves after its exit animation, which starts once the
    // close has rendered.
    await advance(300);
    await advance(300);
    expect(screen.queryByTestId("plugins-load-error")).toBeNull();

    // Dismissing transient feedback must not remove the only recovery path.
    await user.click(screen.getByRole("button", { name: "Retry" }));
    await flush();

    expect(screen.getByRole("heading", { name: "Plugins" })).toBeVisible();
    expect(core.sentTo("plugins.refresh")).toEqual([{ workspace: WS }]);
  });

  it("shows one remaining plugin directly without Show all", async () => {
    const plugins = availablePlugins.slice(0, 4);
    script.catalog = [notionPlugin, ...plugins];

    render(<PluginsRoute />);
    await flush();

    expect(screen.getByRole("heading", { name: "Integrations" })).toBeVisible();
    expect(
      screen.queryByRole("button", { name: "Show all Integrations plugins" })
    ).toBeNull();
    expect(
      screen.getByRole("button", { name: "View Google plugin details" })
    ).toBeVisible();
  });

  it.each([
    {
      availableCount: 5,
      expectedPreviewIds: ["google", "knowledge-base"],
      name: "previews both hidden plugins when two remain",
    },
    {
      availableCount: 7,
      expectedPreviewIds: ["google", "knowledge-base", "project-planning"],
      name: "caps the preview at three plugins when more than two remain",
    },
  ])("$name", async ({ availableCount, expectedPreviewIds }) => {
    const user = setupUser();
    const plugins = availablePlugins.slice(0, availableCount);
    script.catalog = [notionPlugin, ...plugins];

    render(<PluginsRoute />);
    await flush();

    expect(screen.getByRole("heading", { name: "Integrations" })).toBeVisible();
    const showAllButton = screen.getByRole("button", {
      name: "Show all Integrations plugins",
    });

    expect(within(showAllButton).getByText("Show all")).toBeVisible();
    expect(
      Array.from(showAllButton.querySelectorAll("[data-plugin-id]"), (element) =>
        element.getAttribute("data-plugin-id")
      )
    ).toEqual(expectedPreviewIds);

    await user.click(showAllButton);

    expect(
      screen.queryByRole("button", { name: "Show all Integrations plugins" })
    ).toBeNull();
    for (const plugin of plugins.slice(3)) {
      expect(
        screen.getByRole("button", { name: `View ${plugin.name} plugin details` })
      ).toBeVisible();
    }
  });

  it("localizes the catalog, detail actions, and dynamic accessibility copy", async () => {
    const user = setupUser();
    script.catalog = [notionPlugin, ...availablePlugins.slice(0, 5)];

    render(
      <CommaI18nProvider locale="zh-CN">
        <PluginsRoute />
      </CommaI18nProvider>
    );
    await flush();

    expect(screen.getByRole("heading", { name: "插件" })).toBeVisible();
    const searchInput = screen.getByRole("textbox", { name: "搜索插件" });
    expect(searchInput).toHaveAttribute("placeholder", "搜索插件…");
    expect(screen.getByRole("heading", { name: "已安装" })).toBeVisible();
    expect(screen.getAllByText("已安装")).toHaveLength(2);
    expect(screen.getByRole("heading", { name: "集成" })).toBeVisible();
    expect(screen.getByRole("button", { name: "查看 Notion 插件详情" })).toBeVisible();
    expect(screen.getByRole("button", { name: "添加 Linear" })).toBeVisible();

    const showAllButton = screen.getByRole("button", {
      name: "显示全部 集成 插件",
    });
    expect(showAllButton).toHaveTextContent("显示全部");

    await user.type(searchInput, "missing-plugin");
    expect(screen.getByText("未找到插件")).toBeVisible();
    await user.clear(searchInput);

    await user.click(screen.getByRole("button", { name: "查看 Notion 插件详情" }));

    expect(screen.getByRole("button", { name: "返回插件列表" })).toBeVisible();
    expect(screen.getByRole("heading", { name: "描述" })).toBeVisible();
    expect(screen.getByRole("heading", { name: "MCP" })).toBeVisible();
    expect(screen.getByRole("heading", { name: "技能" })).toBeVisible();
    expect(screen.getByRole("button", { name: "卸载 Notion" })).toBeVisible();
    await user.click(screen.getByRole("button", { name: "在聊天中试用 Notion" }));
    expect(harness.navigate).toHaveBeenCalledWith({
      search: { draft: "用 Notion " },
      to: "/",
    });

    await user.click(screen.getByRole("button", { name: "卸载 Notion" }));
    await flush();

    expect(
      screen.getByRole("button", { name: "将 Notion 添加到 Comma" })
    ).toBeVisible();
  });
});

const macSnapshot = (
  revision: number,
  enabled: readonly string[],
  requirements: Partial<Record<string, MacAppState["requirements"]>> = {}
): MacAppsSnapshot => ({
  revision,
  status: "ready",
  apps: macAppIds.map((id) => ({
    id,
    enabled: enabled.includes(id),
    tools: [{ name: `${id}_tool`, title: "Tool", readOnly: true, destructive: false }],
    requirements: requirements[id] ?? [],
  })),
  activity: [],
});

/** The workspace's Mac apps plugin as Salix lists it; the core keeps it off every list. */
const macAppsPlugin: CommaPlugin = {
  brand: null,
  category: "Mac",
  description: "Mac apps on your own Mac.",
  id: "mac-apps",
  installed: false,
  locked: false,
  mcps: [{ id: "mac", name: "Mac apps" }],
  name: "Mac apps",
  skills: [],
  summary: "Mac apps on your own Mac.",
};

const CALENDAR_ICON = "data:image/png;base64,Y2FsZW5kYXI=";

describe("PluginsRoute Mac apps", () => {
  /** This Mac: its app switches as Main keeps them, connected to the workspace as `dev_mac`. */
  function onMac(snapshot: MacAppsSnapshot, setEnabled: ReturnType<typeof vi.fn>) {
    const openPrivacySettings = vi.fn(async () => ({ opened: true }));
    installNativeBridgeMock({
      os: "macos",
      platform: "electron",
      macApps: {
        state: createNativeStateBridgeMock(() => snapshot),
        setEnabled,
        openPrivacySettings,
        icons: async () => ({ calendar: CALENDAR_ICON }),
      },
      connectorRuntime: {
        state: createNativeStateBridgeMock(() => ({
          revision: 1,
          scopes: [
            {
              workspaceId: WS,
              available: true,
              scope: "" as const,
              deviceId: "dev_mac",
            },
          ],
        })),
      },
    } as Parameters<typeof installNativeBridgeMock>[0]);
    return { openPrivacySettings };
  }

  beforeEach(() => {
    script = {
      catalog: [notionPlugin, linearPlugin, macAppsPlugin],
      activity: {},
      notices: [],
      skills: { status: "ready", skills },
      session: signedIn("user-1"),
      toolGroups: { groups: [], error: null, pending: null },
      mcpServers: { servers: [], error: null },
    };
    answers = { "plugin.install": () => ({}) };
    core = scriptedCore();
  });

  it("lists the Mac apps as one plugin and installs it with this Mac", async () => {
    const setEnabled = vi.fn();
    onMac(macSnapshot(1, []), setEnabled);
    render(<PluginsRoute />);
    await flush();

    expect(screen.getByRole("heading", { name: "Mac" })).toBeVisible();
    expect(screen.queryByRole("switch")).toBeNull();
    await press(screen.getByRole("button", { name: "View Mac apps plugin details" }));

    // Before it is installed, the apps are listed without their switches.
    expect(screen.getByRole("heading", { name: "Apps" })).toBeVisible();
    expect(screen.getByText("Calendar")).toBeVisible();
    expect(screen.queryByRole("switch")).toBeNull();

    await press(screen.getByRole("button", { name: "Add to Comma Mac apps" }));
    expect(core.sentTo("plugin.install")).toEqual([
      { workspace: WS, plugin: "mac-apps", deviceId: "dev_mac" },
    ]);
    expect(setEnabled).not.toHaveBeenCalled();
  });

  it("turns apps on inside the installed plugin, and leaves them to this Mac when it is uninstalled", async () => {
    say({ catalog: [notionPlugin, installed(macAppsPlugin)] });
    const setEnabled = vi.fn(async ({ enabled }: { enabled: boolean }) => ({
      enabled,
      snapshot: macSnapshot(enabled ? 2 : 3, enabled ? ["calendar"] : []),
    }));
    onMac(macSnapshot(1, []), setEnabled);
    const { container } = render(<PluginsRoute />);
    await flush();

    await press(screen.getByRole("button", { name: "View Mac apps plugin details" }));
    // Each app shows the icon this Mac draws for it.
    expect(container.querySelector(`image[href="${CALENDAR_ICON}"]`)).not.toBeNull();
    const calendar = screen.getByRole("switch", { name: "Turn Calendar on or off" });
    expect(calendar).not.toBeChecked();

    await press(calendar);
    expect(setEnabled).toHaveBeenCalledWith({ app: "calendar", enabled: true });
    // Salix rediscovers the tools this Mac serves.
    expect(core.sentTo("plugin.install")).toEqual([
      { workspace: WS, plugin: "mac-apps", deviceId: "dev_mac" },
    ]);
    expect(
      screen.getByRole("switch", { name: "Turn Calendar on or off" })
    ).toBeChecked();

    await press(screen.getByRole("button", { name: "Uninstall Mac apps" }));
    expect(core.sentTo("plugin.uninstall")).toEqual([
      { workspace: WS, plugin: "mac-apps" },
    ]);
    // Another workspace on this Mac may still use them.
    expect(setEnabled).toHaveBeenCalledTimes(1);
  });

  it("keeps an app off that macOS denied, and opens System Settings for it", async () => {
    say({ catalog: [notionPlugin, installed(macAppsPlugin)] });
    const denied = macSnapshot(1, [], {
      calendar: [
        { requirement: "calendars", state: "denied", onEnable: true, tools: [] },
      ],
    });
    const setEnabled = vi.fn(async () => ({ enabled: false, snapshot: denied }));
    const { openPrivacySettings } = onMac(denied, setEnabled);
    render(<PluginsRoute />);
    await flush();
    await press(screen.getByRole("button", { name: "View Mac apps plugin details" }));

    await press(screen.getByRole("switch", { name: "Turn Calendar on or off" }));
    expect(
      screen.getByRole("switch", { name: "Turn Calendar on or off" })
    ).not.toBeChecked();

    expect(screen.getByText("Denied")).toBeVisible();
    await press(screen.getByRole("button", { name: "Open System Settings" }));
    expect(openPrivacySettings).toHaveBeenCalledWith({ requirement: "calendars" });
  });

  it("says so when macOS did not allow an app, also when it never prompted", async () => {
    say({ catalog: [notionPlugin, installed(macAppsPlugin)] });
    // macOS could not show its prompt: the permission is still undecided.
    const undecided = macSnapshot(1, [], {
      calendar: [
        {
          requirement: "calendars",
          state: "not_determined",
          onEnable: true,
          tools: [],
        },
      ],
    });
    const setEnabled = vi.fn(async () => ({ enabled: false, snapshot: undecided }));
    const { openPrivacySettings } = onMac(undecided, setEnabled);
    render(
      <>
        <Toaster />
        <PluginsRoute />
      </>
    );
    await flush();
    await press(screen.getByRole("button", { name: "View Mac apps plugin details" }));
    expect(screen.queryByText("Denied")).toBeNull();

    await press(screen.getByRole("switch", { name: "Turn Calendar on or off" }));
    expect(
      screen.getByRole("switch", { name: "Turn Calendar on or off" })
    ).not.toBeChecked();
    expect(
      screen.getByText(
        "macOS did not allow Calendar. Allow Comma in System Settings, then turn Calendar on again."
      )
    ).toBeVisible();
    expect(screen.getByText("Denied")).toBeVisible();
    await press(screen.getByRole("button", { name: "Open System Settings" }));
    expect(openPrivacySettings).toHaveBeenCalledWith({ requirement: "calendars" });
  });

  it("lists no Mac apps outside the Mac app", async () => {
    installNativeBridgeMock({ platform: "web" } as Parameters<
      typeof installNativeBridgeMock
    >[0]);
    render(<PluginsRoute />);
    await flush();
    expect(screen.queryByRole("heading", { name: "Mac" })).toBeNull();
    expect(screen.queryByText("Mac apps")).toBeNull();
  });
});

/** The workspace's Blender plugin as Salix lists it to Comma on a computer. */
const blenderPlugin: CommaPlugin = {
  brand: "blender",
  category: "Design",
  description: "Your Blender scenes on this computer.",
  id: "blender",
  installed: false,
  locked: false,
  mcps: [{ id: "blender", name: "Blender" }],
  name: "Blender",
  skills: [],
  summary: "Your Blender scenes on this computer.",
};

const blenderSnapshot = (revision: number, enabled: boolean): BlenderSnapshot => ({
  revision,
  enabled,
  installs: [
    { path: "/Applications/Blender.app/Contents/MacOS/Blender", version: "4.2" },
  ],
  versions: enabled ? ["4.2"] : [],
  instances: [],
  waiting: 0,
});

describe("PluginsRoute Blender", () => {
  /** This computer: Blender as Main keeps it, connected to the workspace as `dev_pc`. */
  function onComputer(blender: Record<string, unknown>) {
    installNativeBridgeMock({
      os: "macos",
      platform: "electron",
      blender: {
        state: createNativeStateBridgeMock(() => blenderSnapshot(1, true)),
        ...blender,
      },
      connectorRuntime: {
        state: createNativeStateBridgeMock(() => ({
          revision: 1,
          scopes: [
            {
              workspaceId: WS,
              available: true,
              scope: "" as const,
              deviceId: "dev_pc",
            },
          ],
        })),
      },
    } as Parameters<typeof installNativeBridgeMock>[0]);
  }

  beforeEach(() => {
    script = {
      catalog: [notionPlugin, blenderPlugin],
      activity: {},
      notices: [],
      skills: { status: "ready", skills },
      session: signedIn("user-1"),
      toolGroups: { groups: [], error: null, pending: null },
      mcpServers: { servers: [], error: null },
    };
    answers = { "plugin.install": () => ({}) };
    subscribed = [];
    core = scriptedCore();
  });

  it("installs it in the workspace with this computer and leaves the bridge to Main", async () => {
    const setEnabled = vi.fn();
    onComputer({ setEnabled });
    render(<PluginsRoute />);
    await flush();

    await press(screen.getByRole("button", { name: "View Blender plugin details" }));
    await press(screen.getByRole("button", { name: "Add to Comma Blender" }));
    expect(core.sentTo("plugin.install")).toEqual([
      { workspace: WS, plugin: "blender", deviceId: "dev_pc" },
    ]);
    expect(setEnabled).not.toHaveBeenCalled();
  });

  it("says why Blender did not open, and when the call itself failed", async () => {
    say({ catalog: [notionPlugin, installed(blenderPlugin)] });
    const open = vi.fn(async () => ({
      opened: false as const,
      reason: "start_failed" as const,
      path: "/Volumes/Gone/Blender",
      detail: "spawn ENOENT",
    }));
    // The native gateway rejects with its own generic message.
    const chooseApp = vi.fn(async () => {
      throw new Error("Native command failed.");
    });
    onComputer({ open, chooseApp });
    render(
      <>
        <Toaster />
        <PluginsRoute />
      </>
    );
    await flush();
    await press(screen.getByRole("button", { name: "View Blender plugin details" }));

    await press(screen.getByRole("button", { name: "Open Blender" }));
    expect(open).toHaveBeenCalledWith({});
    expect(
      screen.getByText(
        "Blender couldn’t start from /Volumes/Gone/Blender. Choose Blender again."
      )
    ).toBeVisible();
    // The page is usable again.
    expect(screen.getByRole("button", { name: "Open Blender" })).toBeEnabled();

    await press(screen.getByRole("button", { name: "Choose Blender…" }));
    expect(
      screen.getByText("Comma couldn’t do that with Blender. Try again.")
    ).toBeVisible();
    expect(screen.queryByText("Native command failed.")).toBeNull();
  });

  it("puts this computer's state, switch and windows on one row group", async () => {
    say({ catalog: [notionPlugin, installed(blenderPlugin)] });
    onComputer({
      state: createNativeStateBridgeMock(() => ({
        ...blenderSnapshot(1, true),
        instances: [
          {
            id: "b1",
            version: "4.2.23 LTS",
            file: "/Users/me/scene.blend",
            dirty: true,
          },
        ],
      })),
    });
    render(<PluginsRoute />);
    await flush();
    await press(screen.getByRole("button", { name: "View Blender plugin details" }));

    expect(screen.getByText("Connected to 1 window")).toBeVisible();
    expect(screen.getByText("scene.blend")).toBeVisible();
    expect(screen.getByText("4.2.23 LTS · Unsaved changes")).toBeVisible();
    // The switch is the plugin's one MCP; no catalog row repeats it.
    expect(screen.queryByRole("heading", { name: "MCPs" })).toBeNull();
  });

  it("offers no Blender actions while this computer's switch is off", async () => {
    say({ catalog: [notionPlugin, installed(blenderPlugin)] });
    onComputer({ state: createNativeStateBridgeMock(() => blenderSnapshot(1, false)) });
    render(<PluginsRoute />);
    await flush();
    await press(screen.getByRole("button", { name: "View Blender plugin details" }));

    expect(
      screen.getByText("Off. Agents can’t use Blender on this computer.")
    ).toBeVisible();
    expect(screen.queryByRole("button", { name: "Open Blender" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Choose Blender…" })).toBeNull();
  });

  it("turns this computer's bridge off without uninstalling it from the workspace", async () => {
    say({ catalog: [notionPlugin, installed(blenderPlugin)] });
    const setEnabled = vi.fn(async ({ enabled }: { enabled: boolean }) =>
      blenderSnapshot(2, enabled)
    );
    onComputer({ setEnabled });
    render(<PluginsRoute />);
    await flush();
    await press(screen.getByRole("button", { name: "View Blender plugin details" }));

    await press(
      screen.getByRole("switch", { name: "Connect Blender on this computer" })
    );
    expect(setEnabled).toHaveBeenCalledWith({ enabled: false });
    expect(
      screen.getByRole("switch", { name: "Connect Blender on this computer" })
    ).not.toBeChecked();
    expect(core.sentTo("plugin.uninstall")).toEqual([]);
  });
});

describe("PluginsRoute Google Colab", () => {
  beforeEach(() => {
    nextNotice = 0;
    subscribed = [];
    script = {
      catalog: [notionPlugin],
      activity: {},
      notices: [],
      skills: { status: "ready", skills },
      session: signedIn("user-1"),
      toolGroups: { groups: [], error: null, pending: null },
      mcpServers: { servers: [], error: null },
    };
    answers = {
      "plugin.notice.claim": ({ id }) => {
        say({ notices: script.notices.filter((notice) => notice.id !== id) });
        return true;
      },
      "plugin.uninstall": () => null,
    };
    core = scriptedCore();
    harness.navigate.mockReset();
    harness.openNativePlatformExternalUrl.mockReset();
    harness.openNativePlatformExternalUrl.mockResolvedValue(undefined);
  });

  it("connects Google Colab via two-step oauth_code dialog, refreshes PKCE in place, displays CU/VM stats, reconnects with bindingId, and confirms uninstall", async () => {
    const user = setupUser();
    const colabPlugin: CommaPlugin = {
      brand: "google-colab",
      category: "Compute",
      description: "Connect your Google Colab account for GPU workloads.",
      id: "google-colab",
      installed: false,
      locked: false,
      mcps: [],
      name: "Google Colab",
      skills: [{ id: "colab-gpu", name: "Colab GPU" }],
      summary: "Run GPU workloads on your Google Colab account",
    };
    script.catalog = [notionPlugin, colabPlugin];
    answers["plugin.install"] = (params) => {
      if (!params.configValues) {
        notify({
          kind: "configure",
          origin: "plugins",
          plugin: "google-colab",
          configuration: {
            workspace: WS,
            plugin: colabPlugin,
            operation: "install",
            setup: {
              key: "GOOGLE_COLAB_AUTH_CODE",
              label: "Authorization code",
              helpUrl: "https://accounts.google.com/o/oauth2/v2/auth?state=s1",
              format: "oauth_code",
              attemptId: "colab_att_1",
            },
          },
        });
        return {};
      }
      if (params.attemptId === "colab_att_1") {
        notify({
          kind: "configure",
          origin: "plugins",
          plugin: "google-colab",
          configuration: {
            workspace: WS,
            plugin: colabPlugin,
            operation: "install",
            setup: {
              key: "GOOGLE_COLAB_AUTH_CODE",
              label: "Authorization code",
              helpUrl: "https://accounts.google.com/o/oauth2/v2/auth?state=s2",
              format: "oauth_code",
              attemptId: "colab_att_2",
              error: "Authorization expired. Sign in again to get a new code.",
            },
          },
        });
        return {};
      }
      say({ catalog: withPlugin(installed(colabPlugin)) });
      return {};
    };
    answers["plugin.reauthorize"] = (params) => {
      if (!params.configValues) {
        notify({
          kind: "configure",
          origin: "plugins",
          plugin: "google-colab",
          configuration: {
            workspace: WS,
            plugin: installed(colabPlugin),
            operation: "reauthorize",
            connectionId: "google-colab-oauth",
            bindingId: "colab_acc_1",
            setup: {
              key: "GOOGLE_COLAB_AUTH_CODE",
              label: "Authorization code",
              helpUrl: "https://accounts.google.com/o/oauth2/v2/auth?state=reauth",
              format: "oauth_code",
              attemptId: "colab_reauth_1",
            },
          },
        });
        return {};
      }
      return {};
    };

    render(<PluginsRoute />);
    await flush();

    // Catalog shows Google Colab with its brand artwork
    expect(
      document.querySelector(
        '[data-plugin-brand="googlecolab"] [data-provider-logo="google-colab"]'
      )
    ).not.toBeNull();

    // Step 1: click Add Google Colab -> opens two-step OAuth dialog
    await user.click(screen.getByRole("button", { name: "Add Google Colab" }));
    await flush();
    await flush();
    const dialog = await screen.findByRole("dialog", { name: "Connect Google Colab" });
    await user.click(
      within(dialog).getByRole("button", { name: "Sign in with Google" })
    );
    expect(harness.openNativePlatformExternalUrl).toHaveBeenCalledWith(
      "https://accounts.google.com/o/oauth2/v2/auth?state=s1"
    );
    // The sign-in page names another app; the dialog says so before the reader goes there.
    expect(dialog).toHaveTextContent(/Google Cloud SDK/);

    // Step 2 (expired attempt) -> refreshes PKCE helpUrl & attemptId in place and clears input
    const input = within(dialog).getByRole("textbox", { name: "Authorization code" });
    await user.type(input, "  expired-code  ");
    await user.click(within(dialog).getByRole("button", { name: "Connect" }));
    await flush();
    await flush();
    const refreshedDialog = await screen.findByRole("dialog", {
      name: "Connect Google Colab",
    });
    expect(core.sentTo("plugin.install").at(-1)).toEqual({
      workspace: WS,
      plugin: "google-colab",
      attemptId: "colab_att_1",
      configValues: { GOOGLE_COLAB_AUTH_CODE: "expired-code" },
    });
    expect(
      within(refreshedDialog).getByText(
        "Authorization expired. Sign in again to get a new code."
      )
    ).toBeVisible();
    expect(
      within(refreshedDialog).getByRole("textbox", { name: "Authorization code" })
    ).toHaveValue("");

    // Step 2 (fresh attempt with full callback URL) -> completes install
    await user.type(
      within(refreshedDialog).getByRole("textbox", { name: "Authorization code" }),
      "https://localhost/?code=good-code&state=s2"
    );
    await user.click(within(refreshedDialog).getByRole("button", { name: "Connect" }));
    await flush();
    await flush();
    expect(core.sentTo("plugin.install").at(-1)).toEqual({
      workspace: WS,
      plugin: "google-colab",
      attemptId: "colab_att_2",
      configValues: {
        GOOGLE_COLAB_AUTH_CODE: "https://localhost/?code=good-code&state=s2",
      },
    });
    expect(screen.queryByRole("dialog", { name: "Connect Google Colab" })).toBeNull();

    // Open installed Google Colab details -> names the row by its email, with CU balance and active VM count under it
    say({
      personalSources: {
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
              ccuBalance: 2400,
              consumptionRateHourly: 1.96,
              activeVmCount: 1,
            },
          },
        ],
        error: null,
        confirmation: null,
        pending: null,
      },
    });
    await user.click(
      screen.getByRole("button", { name: "View Google Colab plugin details" })
    );
    await flush();
    expect(screen.getByText("alice@gmail.com")).toBeVisible();
    expect(screen.getByText("2,400 CU · 1 active VM")).toBeVisible();

    // Null ccuBalance omits CU gracefully
    say({
      personalSources: {
        sources: [
          {
            bindingId: "colab_acc_1",
            connectionId: "google-colab-oauth",
            toolkit: "google-colab",
            kind: "oauth_code_paste",
            state: "ready",
            selectedAccountId: "alice@gmail.com",
            candidates: [],
            metadata: { ccuBalance: null, activeVmCount: 0 },
          },
        ],
        error: null,
        confirmation: null,
        pending: null,
      },
    });
    await flush();
    expect(screen.getByText("alice@gmail.com")).toBeVisible();
    expect(screen.queryByText(/\d CU/)).toBeNull();

    // Reauthorize forwards bindingId and routes Step 2 to plugin.reauthorize
    await user.click(
      screen.getByRole("button", { name: "Reauthorize alice@gmail.com" })
    );
    await flush();
    await flush();
    expect(core.sentTo("plugin.reauthorize")[0]).toEqual({
      workspace: WS,
      plugin: "google-colab",
      connection: "google-colab-oauth",
      bindingId: "colab_acc_1",
    });
    const reauthDialog = await screen.findByRole("dialog", {
      name: "Reconnect Google Colab",
    });
    await user.type(
      within(reauthDialog).getByRole("textbox", { name: "Authorization code" }),
      "reauth-code"
    );
    await user.click(within(reauthDialog).getByRole("button", { name: "Reconnect" }));
    await flush();
    await flush();
    expect(core.sentTo("plugin.reauthorize").at(-1)).toEqual({
      workspace: WS,
      plugin: "google-colab",
      connection: "google-colab-oauth",
      bindingId: "colab_acc_1",
      attemptId: "colab_reauth_1",
      configValues: { GOOGLE_COLAB_AUTH_CODE: "reauth-code" },
    });

    // Uninstall prompts with active-VM & expired-credential warning before calling plugin.uninstall
    await user.click(screen.getByRole("button", { name: "Uninstall Google Colab" }));
    await flush();
    const uninstallDialog = await screen.findByRole("dialog", {
      name: "Uninstall Google Colab?",
    });
    expect(uninstallDialog).toHaveTextContent(/active Colab GPU VMs/i);
    // Uninstalling leaves the Google grant; the dialog opens where it is revoked.
    await user.click(
      within(uninstallDialog).getByRole("button", {
        name: "Open Google Account permissions",
      })
    );
    expect(harness.openNativePlatformExternalUrl).toHaveBeenLastCalledWith(
      "https://myaccount.google.com/permissions"
    );
    expect(core.sentTo("plugin.uninstall")).toEqual([]);
    await user.click(
      within(uninstallDialog).getByRole("button", { name: "Uninstall" })
    );
    await flush();
    expect(core.sentTo("plugin.uninstall")).toEqual([
      { plugin: "google-colab", workspace: WS },
    ]);
  });

  it("shows Monoid offline banner and Monoid brand copy without an inline task list", async () => {
    const user = setupUser();
    const monoidPlugin: CommaPlugin = {
      brand: "stillfail",
      category: "Integrations",
      description: "Connect Monoid workspaces.",
      id: "stillfail",
      installed: true,
      locked: false,
      mcps: [{ id: "stillfail-mcp", name: "Monoid" }],
      name: "Monoid",
      skills: [],
      stations: true,
      summary: "Connect Monoid workspaces.",
    };
    script.catalog = [monoidPlugin];
    script.stations = {
      stations: [
        {
          id: "dev_online",
          name: "AFK-surf · tokyo",
          connected: true,
          connectedAt: "2026-11-25T01:00:00.000Z",
          workspace: "AFK-surf",
          emoji: "🦊",
          station: "tokyo",
          stationCount: 2,
        },
        {
          id: "dev_offline",
          name: "Lab · mini",
          connected: false,
          connectedAt: "2026-11-24T20:00:00.000Z",
          workspace: "Lab",
          emoji: null,
          station: "mini",
          stationCount: 1,
        },
        {
          id: "dev_offline_2",
          name: "Staging · box",
          connected: false,
          connectedAt: "2026-11-24T19:00:00.000Z",
          workspace: "Staging",
          emoji: null,
          station: "box",
          stationCount: 1,
        },
      ],
      error: null,
      pending: null,
    };

    render(<PluginsRoute />);
    await flush();

    await user.click(
      screen.getByRole("button", { name: "View Monoid plugin details" })
    );
    await flush();

    // Offline banner uses plural-safe phrasing for multiple offline workspaces
    expect(screen.getByRole("status")).toHaveTextContent(/Offline: Lab, Staging\./i);

    // One-way Monoid integration: no reverse notification controls or inline task list
    expect(screen.queryByRole("heading", { name: "Notifications" })).toBeNull();
    expect(screen.queryByRole("heading", { name: "Monoid tasks" })).toBeNull();
  });

  it("shows connected account labels, reauthorized toast, and openExternal failure toast for personal sources", async () => {
    const user = setupUser();
    const googlePlugin: CommaPlugin = {
      brand: "google",
      category: "Integrations",
      description: "Gmail and Google Calendar.",
      id: "google",
      installed: true,
      locked: false,
      mcps: [{ id: "mcp-google", name: "google-workspace" }],
      name: "Google Workspace",
      skills: [],
      summary: "Gmail and Google Calendar.",
    };
    script.catalog = [googlePlugin];
    script.personalSources = {
      sources: [
        {
          connectionId: "gmail-composio",
          toolkit: "gmail",
          kind: "composio",
          state: "ready",
          selectedAccountId: "ca_1",
          accountLabels: ["lin@example.com"],
          candidates: [],
        },
        {
          connectionId: "googlecalendar-composio",
          toolkit: "googlecalendar",
          kind: "composio",
          state: "ready",
          selectedAccountId: "ca_2",
          candidates: [],
        },
      ],
      error: null,
      confirmation: null,
      pending: null,
    };

    render(
      <>
        <Toaster />
        <PluginsRoute />
      </>
    );
    await flush();

    await user.click(
      screen.getByRole("button", { name: "View Google Workspace plugin details" })
    );
    await flush();

    expect(screen.getByText("Ready · lin@example.com")).toBeVisible();

    // Reauthorized notice surfaces a visible success toast naming the reconnected source.
    notify({
      kind: "reauthorized",
      origin: "plugins",
      plugin: "google",
      connection: "gmail-composio",
    });
    await flush();
    await flush();
    expect(await screen.findByText("Reconnected Gmail.")).toBeVisible();

    // Failing to open the browser during reconnect shows an error toast instead of staying silent.
    answers["plugin.reauthorize"] = () => ({
      authorizationUrl: "https://connect.composio.dev/googlecalendar",
      authorizationState: "st-gcal-shell",
    });
    answers["plugin.cancel"] = () => null;
    harness.openNativePlatformExternalUrl.mockRejectedValueOnce(
      new Error("shell failed")
    );

    await user.click(
      screen.getByRole("button", { name: "Reauthorize Google Calendar" })
    );
    await flush();
    await flush();
    expect(await screen.findByText("Couldn’t reconnect this account.")).toBeVisible();
    expect(core.sentTo("plugin.cancel")).toContainEqual({
      plugin: "google",
      workspace: WS,
      state: "st-gcal-shell",
    });
  });

  it("pre-opens a browser window on click and shows an error toast when Web blocks the reconnect popup", async () => {
    const user = setupUser();
    const googlePlugin: CommaPlugin = {
      brand: "google",
      category: "Integrations",
      description: "Gmail and Google Calendar.",
      id: "google",
      installed: true,
      locked: false,
      mcps: [{ id: "mcp-google", name: "google-workspace" }],
      name: "Google Workspace",
      skills: [],
      summary: "Gmail and Google Calendar.",
    };
    script.catalog = [googlePlugin];
    script.personalSources = {
      sources: [
        {
          connectionId: "gmail-composio",
          toolkit: "gmail",
          kind: "composio",
          state: "ready",
          selectedAccountId: "ca_1",
          accountLabels: ["lin@example.com"],
          candidates: [],
        },
        {
          connectionId: "googlecalendar-composio",
          toolkit: "googlecalendar",
          kind: "composio",
          state: "ready",
          selectedAccountId: "ca_2",
          candidates: [],
        },
      ],
      error: null,
      confirmation: null,
      pending: null,
    };

    installNativeBridgeMock({ platform: "web" });
    harness.useRealUserActionOpen = true;
    const open = vi.spyOn(window, "open");

    try {
      render(
        <>
          <Toaster />
          <PluginsRoute />
        </>
      );
      await flush();

      await user.click(
        screen.getByRole("button", { name: "View Google Workspace plugin details" })
      );
      await flush();

      // When popups are allowed, the blank window is reserved synchronously on click and navigated once the URL arrives.
      const popup = {
        close: vi.fn(),
        location: { href: "about:blank" },
        opener: {} as Window | null,
      };
      open.mockReturnValueOnce(popup as unknown as Window);
      let resolveReauthorize!: (answer: PluginInstallAnswer) => void;
      answers["plugin.reauthorize"] = () =>
        new Promise<PluginInstallAnswer>((resolve) => {
          resolveReauthorize = resolve;
        });

      await user.click(screen.getByRole("button", { name: "Reauthorize Gmail" }));
      expect(open).toHaveBeenCalledWith("about:blank", "_blank");
      expect(popup.opener).toBeNull();
      expect(popup.location.href).toBe("about:blank");

      resolveReauthorize({
        authorizationUrl: "https://connect.composio.dev/gmail",
        authorizationState: "st-gmail-ok",
      });
      await flush();
      await flush();
      expect(popup.location.href).toBe("https://connect.composio.dev/gmail");
      expect(popup.close).not.toHaveBeenCalled();

      // When the browser blocks the popup (window.open returns null), reconnect shows an error toast and cancels polling.
      open.mockReturnValueOnce(null);
      answers["plugin.reauthorize"] = () => ({
        authorizationUrl: "https://connect.composio.dev/googlecalendar",
        authorizationState: "st-gcal-blocked",
      });
      answers["plugin.cancel"] = () => null;

      await user.click(
        screen.getByRole("button", { name: "Reauthorize Google Calendar" })
      );
      await flush();
      await flush();

      expect(await screen.findByText("Couldn’t reconnect this account.")).toBeVisible();
      expect(core.sentTo("plugin.cancel")).toContainEqual({
        plugin: "google",
        workspace: WS,
        state: "st-gcal-blocked",
      });
    } finally {
      open.mockRestore();
      harness.useRealUserActionOpen = false;
      Reflect.deleteProperty(globalThis, "commaNative");
    }
  });

  it("scopes open-failure cancellation to the failed state and suppresses stale error toasts after switching rows", async () => {
    const user = setupUser();
    const googlePlugin: CommaPlugin = {
      brand: "google",
      category: "Integrations",
      description: "Gmail and Google Calendar.",
      id: "google",
      installed: true,
      locked: false,
      mcps: [{ id: "mcp-google", name: "google-workspace" }],
      name: "Google Workspace",
      skills: [],
      summary: "Gmail and Google Calendar.",
    };
    script.catalog = [googlePlugin];
    script.personalSources = {
      sources: [
        {
          connectionId: "gmail-composio",
          toolkit: "gmail",
          kind: "composio",
          state: "ready",
          selectedAccountId: "ca_1",
          candidates: [],
        },
        {
          connectionId: "googlecalendar-composio",
          toolkit: "googlecalendar",
          kind: "composio",
          state: "ready",
          selectedAccountId: "ca_2",
          candidates: [],
        },
      ],
      error: null,
      confirmation: null,
      pending: null,
    };

    answers["plugin.reauthorize"] = ({ connection }) =>
      connection === "gmail-composio"
        ? {
            authorizationUrl: "https://connect.composio.dev/gmail",
            authorizationState: "st-gmail-stale",
          }
        : {
            authorizationUrl: "https://connect.composio.dev/googlecalendar",
            authorizationState: "st-gcal-active",
          };
    answers["plugin.cancel"] = () => null;

    let rejectGmailOpen!: (error: Error) => void;
    harness.openNativePlatformExternalUrl
      .mockImplementationOnce(
        () =>
          new Promise<void>((_resolve, reject) => {
            rejectGmailOpen = reject;
          })
      )
      .mockResolvedValueOnce(undefined);

    render(
      <>
        <Toaster />
        <PluginsRoute />
      </>
    );
    await flush();

    await user.click(
      screen.getByRole("button", { name: "View Google Workspace plugin details" })
    );
    await flush();

    // Start Gmail reauthorize (its openExternal stays pending), then switch to Calendar reauthorize.
    await user.click(screen.getByRole("button", { name: "Reauthorize Gmail" }));
    await flush();
    await user.click(
      screen.getByRole("button", { name: "Reauthorize Google Calendar" })
    );
    await flush();

    // Now Gmail's delayed openExternal rejects: it sends only Gmail's state to cancel and shows no stale error toast.
    rejectGmailOpen(new Error("delayed shell error"));
    await flush();
    await flush();

    expect(core.sentTo("plugin.cancel")).toEqual([
      { plugin: "google", workspace: WS, state: "st-gmail-stale" },
    ]);
    expect(screen.queryByText("Couldn’t reconnect this account.")).toBeNull();
  });

  it("renders multiple connected accounts with Add account, per-account Reconnect, and Remove actions", async () => {
    const user = setupUser();
    const googlePlugin: CommaPlugin = {
      brand: "google",
      category: "Integrations",
      description: "Gmail and Google Calendar.",
      id: "google",
      installed: true,
      locked: false,
      mcps: [{ id: "mcp-google", name: "google-workspace" }],
      name: "Google Workspace",
      skills: [],
      summary: "Gmail and Google Calendar.",
    };
    script.catalog = [googlePlugin];
    script.personalSources = {
      sources: [
        {
          connectionId: "gmail-composio",
          toolkit: "gmail",
          kind: "composio",
          state: "ready",
          selectedAccountId: "ca_work",
          accountLabels: ["work@example.com", "personal@example.com"],
          accounts: [
            { id: "ca_work", label: "work@example.com", state: "ready" },
            {
              id: "ca_personal",
              label: "personal@example.com",
              state: "needs_reauthorization",
            },
          ],
          candidates: [],
        },
      ],
      error: null,
      confirmation: null,
      pending: null,
    };
    answers["plugin.reauthorize"] = () => ({});
    answers["plugin.sources.remove"] = () => null;

    render(
      <>
        <Toaster />
        <PluginsRoute />
      </>
    );
    await flush();

    await user.click(
      screen.getByRole("button", { name: "View Google Workspace plugin details" })
    );
    await flush();

    expect(screen.getByText("work@example.com")).toBeVisible();
    expect(screen.getByText("personal@example.com")).toBeVisible();

    await user.click(screen.getByRole("button", { name: "Add Gmail account" }));
    await flush();
    expect(core.sentTo("plugin.reauthorize")).toContainEqual({
      connection: "gmail-composio",
      mode: "add",
      plugin: "google",
      workspace: WS,
    });

    await user.click(
      screen.getByRole("button", { name: "Reconnect personal@example.com" })
    );
    await flush();
    expect(core.sentTo("plugin.reauthorize")).toContainEqual({
      accountId: "ca_personal",
      connection: "gmail-composio",
      mode: "repair",
      plugin: "google",
      workspace: WS,
    });

    await user.click(
      screen.getByRole("button", { name: "Remove personal@example.com" })
    );
    await flush();
    expect(core.sentTo("plugin.sources.remove")).toContainEqual({
      account: "ca_personal",
      plugin: "google",
      toolkit: "gmail",
      workspace: WS,
    });
  });
});
