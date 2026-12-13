import { fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  createBftApi,
  swarmConnectionsSchema,
  type BftSwarmConnections,
} from "../src/api";
import { messages } from "../src/messages";
import { ApiContext } from "../src/resource";
import { SwarmConnectionsPage } from "../src/SwarmConnectionsPage";

const t = messages.swarmConnections;

const ready = { status: "ready", connect_id: null, router: "Router" };

const slackConnect = (fields: Record<string, unknown> = {}) => ({
  connect_id: "imc1_slack",
  app_name: "Lin Helper",
  bot_username: "lin_helper",
  installed: true,
  disabled: false,
  workspace: "Acme Workspace",
  inbound_agent: "Router · router",
  install_url: null,
  client_secret_configured: true,
  signing_secret_configured: true,
  auto_join_public_channels: false,
  updated_at: null,
  ...fields,
});

const route = (status: string) => ({ status, connect_id: null, router: null });

const pendingSlack = slackConnect({
  connect_id: "imc1_pending",
  installed: false,
  install_url: "https://slack.example/install",
});

function page({
  operator = true,
  paused = false,
  greeted = false,
  messagingStatus = "ok",
  role = "admin",
  slack = [slackConnect()],
  feishu = [],
  feishuRoute = ready,
  lark = [],
  larkRoute = ready,
  qq = [],
  signal = [],
}: {
  operator?: boolean;
  paused?: boolean;
  greeted?: boolean;
  messagingStatus?: string;
  role?: string;
  slack?: unknown[];
  feishu?: unknown[];
  feishuRoute?: unknown;
  lark?: unknown[];
  larkRoute?: unknown;
  qq?: unknown[];
  signal?: unknown[];
}): BftSwarmConnections {
  return swarmConnectionsSchema.parse({
    project: {
      id: "p1",
      name: "Lin",
      role,
      operator,
      operator_paused: paused,
      operator_greeted: greeted,
    },
    org_admin: true,
    messaging: {
      status: messagingStatus,
      feishu: { apps: [], connects: feishu, route: feishuRoute },
      slack: {
        app_name: "Lin",
        manifest: null,
        inbound_agents: [],
        default_inbound_agent_id: null,
        task_models: [],
        connects: slack,
      },
      lark: { connects: lark, route: larkRoute, scope_json: null },
      qq: { connects: qq, route: ready },
      telegram: { connects: [], route: ready },
      wecom: { connects: [], route: ready },
    },
    signal: { status: "ok", number: null, bindings: signal, bindings_truncated: false },
    accounts: { status: "ok", connections: [], providers: [] },
    composio: { status: "ok", configured: false, toolkits: [] },
    tailnet: { status: "unavailable" },
  });
}

function renderPage(data: BftSwarmConnections) {
  const onReread = vi.fn(() => Promise.resolve());
  const view = (next: BftSwarmConnections) => (
    <ApiContext value={createBftApi()}>
      <SwarmConnectionsPage
        first={{ state: "ready", data: next }}
        onReread={onReread}
        onRetry={vi.fn()}
        org="acme"
        project="p1"
      />
    </ApiContext>
  );
  const { rerender } = render(view(data));
  return { onReread, reread: (next: BftSwarmConnections) => rerender(view(next)) };
}

const steps = () => screen.getByRole("region", { name: t.operatorStepsTitle("Lin") });
const step = (title: string) =>
  within(steps()).getByText(title, { exact: false }).closest("li")!;
const otherChannels = () => screen.getByText(t.moreChannels).closest("details");
const section = (title: string) =>
  screen.queryByRole("heading", { level: 3, name: title })?.closest("section") ?? null;
const choices = () =>
  screen.getByRole("region", {
    name: (name) => name === t.choicesFirst || name === t.choicesMore,
  });

afterEach(() => {
  window.history.replaceState(null, "", "/");
});

describe("Swarm Connections page", () => {
  it("shows every channel of an ordinary Swarm as before, with no steps or folds", () => {
    renderPage(page({ operator: false, slack: [pendingSlack] }));

    expect(screen.queryByText(t.moreChannels)).toBeNull();
    expect(
      screen.queryByRole("region", { name: t.operatorStepsTitle("Lin") })
    ).toBeNull();
    expect(section(t.qqTitle)?.closest("details")).toBeNull();
    for (const title of [t.feishuTitle, t.larkTitle, t.slackTitle])
      expect(section(title)).not.toBeNull();
    expect(screen.getByRole("link", { name: t.openInstall })).toBeTruthy();
    expect(within(section(t.qqTitle)!).getByText(t.qqNote)).toBeTruthy();
    expect(screen.getByRole("button", { name: t.addQq })).toBeTruthy();
  });

  it("offers an AI coworker with no chat one row per platform, and the steps say what comes next", () => {
    renderPage(page({ slack: [] }));

    expect(within(step(t.stepChat)).getByText(t.stepChatNone)).toBeTruthy();
    expect(within(step(t.stepDay1)).getByText(t.stepWaitsForChat)).toBeTruthy();
    const rows = within(choices()).getAllByRole("listitem");
    expect(rows.map((row) => row.id)).toEqual(["slack", "feishu", "lark"]);
    expect(within(rows[0]!).getByRole("button", { name: t.addSlack })).toBeTruthy();
    expect(section(t.slackTitle)).toBeNull();
    expect(section(t.larkTitle)).toBeNull();
  });

  it("opens a platform's whole section from Other ways or a ?provider= link", () => {
    window.history.replaceState(null, "", "/?provider=feishu");
    renderPage(page({ slack: [] }));
    expect(section(t.feishuTitle)).not.toBeNull();

    const lark = within(choices())
      .getAllByRole("listitem")
      .find((row) => row.id === "lark")!;
    fireEvent.click(within(lark).getByRole("button", { name: t.otherWays }));
    expect(
      within(section(t.larkTitle)!).getByRole("button", { name: t.addLarkByHand })
    ).toBeTruthy();
  });

  it("tells a member to ask an admin, with no connect or install action", () => {
    renderPage(page({ role: "user", slack: [pendingSlack] }));

    expect(
      within(step(t.stepChat)).getByText(t.stepChatAwaitingMember("Lin Helper"))
    ).toBeTruthy();
    expect(screen.queryByRole("link", { name: t.authorizeInSlack })).toBeNull();
    expect(within(choices()).queryByRole("button")).toBeNull();
  });

  it("keeps other channels folded, opens them when one is in use or linked, and keeps a person's toggle", () => {
    const { reread } = renderPage(page({}));
    const folded = otherChannels()!;
    expect(folded.open).toBe(false);
    expect(within(folded).getByRole("heading", { name: t.signalTitle })).toBeTruthy();
    folded.open = true;
    fireEvent(folded, new Event("toggle"));
    reread(page({}));
    expect(otherChannels()?.open).toBe(true);
  });

  it.each([
    [
      "a QQ connect, disabled too",
      "/",
      { qq: [{ connect_id: "imc1_qq", disabled: true, app_id: "q" }] },
    ],
    ["a ?provider=telegram link", "/?provider=telegram", {}],
  ])(
    "opens the other channels for %s, saying they are not its chats",
    (_, url, fields) => {
      window.history.replaceState(null, "", url);
      renderPage(page(fields));
      const other = otherChannels()!;
      expect(other.open).toBe(true);
      expect(within(other).getByText(t.otherChannelsNote("Lin"))).toBeTruthy();
      expect(within(section(t.qqTitle)!).getByText(t.otherChannelNote)).toBeTruthy();
      expect(within(other).queryByText(t.qqNote)).toBeNull();
      expect(within(other).queryByText(t.telegramNote)).toBeNull();
      expect(within(other).queryByText(t.qqCallbackHint)).toBeNull();
      expect(within(other).queryByText(messages.groupCoverage.unavailable)).toBeNull();
      expect(within(other).queryByRole("button", { name: t.addQq })).toBeNull();
      expect(within(other).queryByRole("button", { name: t.addTelegram })).toBeNull();
    }
  );

  it("promises no reply from a chat that is not ready", () => {
    const app = [{ connect_id: "imc1_app", disabled: false }];
    const { reread } = renderPage(
      page({ slack: [pendingSlack], feishu: app, feishuRoute: route("missing_router") })
    );
    expect(within(section(t.slackTitle)!).getByText(t.plainSlackPending)).toBeTruthy();
    expect(
      within(section(t.feishuTitle)!).getByText(t.plainFeishuPending)
    ).toBeTruthy();
    expect(screen.queryByText(t.plainSlackNote)).toBeNull();
    expect(screen.queryByText(t.plainFeishuNote)).toBeNull();
    expect(screen.getByText(t.operatorChatsPendingNote("Lin"))).toBeTruthy();

    reread(page({ slack: [slackConnect()], feishu: app }));
    expect(within(section(t.slackTitle)!).getByText(t.plainSlackNote)).toBeTruthy();
    expect(within(section(t.feishuTitle)!).getByText(t.plainFeishuNote)).toBeTruthy();
  });

  it("while paused, does not promise chat from connecting a platform", () => {
    renderPage(page({ paused: true, slack: [] }));
    const slackRow = within(choices())
      .getAllByRole("listitem")
      .find((row) => row.id === "slack")!;
    expect(within(slackRow).getByText(t.choicePausedNotes.slack)).toBeTruthy();
    expect(screen.queryByText(t.choiceNotes.slack)).toBeNull();
  });

  it("names a Slack app by its name, its id only beside a namesake, with no routing words", () => {
    const { reread } = renderPage(page({}));
    const list = () => screen.getByRole("list", { name: t.slackConnects });
    expect(within(list()).getByText("Lin Helper")).toBeTruthy();
    expect(within(list()).getByText("Acme Workspace")).toBeTruthy();
    // Its id, Router and secrets wait folded under More settings.
    const details = screen.getByText(/^imc1_slack · /).closest("details")!;
    expect(details.open).toBe(false);
    expect(within(details).getByText(t.moreSettings)).toBeTruthy();
    expect(screen.queryByText(messages.groupCoverage.unavailable)).toBeNull();
    expect(screen.queryByText(t.routeDetails)).toBeNull();

    reread(
      page({ slack: [slackConnect(), slackConnect({ connect_id: "imc1_other" })] })
    );
    // The id comes first, so a long workspace name cannot cut it off.
    expect(within(list()).getByText(/^imc1_slack · Acme Workspace/)).toBeTruthy();
    expect(within(list()).getByText(/^imc1_other · Acme Workspace/)).toBeTruthy();
  });

  it("asks the admin to authorize a new Slack app, and reads the page once on coming back", () => {
    const { onReread } = renderPage(page({ slack: [pendingSlack] }));
    expect(within(step(t.stepChat)).getByText(t.stepChatAwaiting)).toBeTruthy();
    const [primary, row] = screen.getAllByRole("link", { name: t.authorizeInSlack });
    expect(primary?.getAttribute("href")).toBe("https://slack.example/install");
    expect(
      within(section(t.slackTitle)!).getByRole("link", { name: t.authorizeInSlack })
    ).toBe(row);

    // Coming back without opening the install reads nothing.
    fireEvent(window, new Event("focus"));
    expect(onReread).not.toHaveBeenCalled();

    primary!.addEventListener("click", (event) => event.preventDefault());
    fireEvent.click(primary!);
    fireEvent(document, new Event("visibilitychange"));
    fireEvent(window, new Event("focus"));
    expect(onReread).toHaveBeenCalledTimes(1);
  });

  it("once Slack is installed, says Day 1 is starting until it starts, then gives the bot's invite", () => {
    const { reread } = renderPage(page({}));

    expect(within(step(t.stepChat)).getByText("Slack · Lin Helper")).toBeTruthy();
    expect(within(step(t.stepDay1)).getByText(t.stepDay1Starting)).toBeTruthy();
    expect(within(step(t.stepGroups)).getByText("/invite @lin_helper")).toBeTruthy();
    expect(within(step(t.stepGroups)).getByText(t.stepGroupsNoAutoJoin)).toBeTruthy();
    expect(screen.queryByRole("link", { name: t.authorizeInSlack })).toBeNull();

    reread(page({ greeted: true }));
    const day1 = step(t.stepDay1);
    expect(within(day1).getByText(t.stepDay1Started)).toBeTruthy();
    expect(
      within(day1).getByRole("link", { name: t.operatorBadgeLink }).getAttribute("href")
    ).toBe("/orgs/acme/projects/p1");
  });

  it("keeps Day 1 started once it has started, even with every chat turned off", () => {
    renderPage(page({ greeted: true, slack: [slackConnect({ disabled: true })] }));

    expect(within(step(t.stepChat)).getByText(t.stepChatNone)).toBeTruthy();
    expect(within(step(t.stepDay1)).getByText(t.stepDay1Started)).toBeTruthy();
    expect(within(step(t.stepDay1)).queryByText(t.stepWaitsForChat)).toBeNull();
  });

  it("says chats cannot be read when messaging is unavailable, not that none is connected", () => {
    renderPage(page({ messagingStatus: "unavailable", greeted: true }));

    expect(within(step(t.stepChat)).getByText(t.stepChatUnread)).toBeTruthy();
    expect(screen.queryByText(t.stepChatNoneBody)).toBeNull();
    expect(within(step(t.stepDay1)).getByText(t.stepDay1Started)).toBeTruthy();
  });

  it("invites a Slack bot by its handle only when Slack gave one", () => {
    const helper = slackConnect({ app_name: "客服同事", bot_username: "comma" });
    const { reread } = renderPage(page({ slack: [helper] }));
    expect(within(step(t.stepGroups)).getByText("/invite @comma")).toBeTruthy();

    reread(page({ slack: [{ ...helper, bot_username: null }] }));
    expect(within(step(t.stepGroups)).queryByText(/\/invite/)).toBeNull();
    expect(
      within(step(t.stepGroups)).getByText(t.stepGroupsSlackApp("客服同事"))
    ).toBeTruthy();
  });

  it("tells namesake Slack apps apart in the steps, and keeps every app waiting", () => {
    const second = {
      ...pendingSlack,
      connect_id: "imc1_second",
      install_url: "https://slack.example/2",
    };
    renderPage(page({ slack: [slackConnect(), pendingSlack, second] }));

    expect(
      within(step(t.stepChat)).getByText("Slack · Lin Helper · imc1_slack")
    ).toBeTruthy();
    const links = within(step(t.stepChat)).getAllByRole("link");
    expect(links.map((link) => link.textContent)).toEqual([
      t.authorizeAppInSlack("Lin Helper · imc1_pending"),
      t.authorizeAppInSlack("Lin Helper · imc1_second"),
    ]);
  });

  it("calls chat ready only for a Feishu or Lark app whose route is ready, and says unknown apart", () => {
    const app = [{ connect_id: "imc1_app", disabled: false }];
    const { reread } = renderPage(
      page({ slack: [], feishu: app, feishuRoute: route("missing_router") })
    );
    expect(within(step(t.stepChat)).getByText(t.stepChatStuck)).toBeTruthy();

    reread(page({ slack: [], lark: app, larkRoute: route("unknown") }));
    expect(within(step(t.stepChat)).getByText(t.stepChatUnsure)).toBeTruthy();
    expect(within(step(t.stepChat)).queryByText(t.stepChatStuck)).toBeNull();

    reread(page({ slack: [], lark: app }));
    expect(within(step(t.stepDay1)).getByText(t.stepDay1Starting)).toBeTruthy();
    expect(
      within(step(t.stepGroups)).getByText(t.stepGroupsLark(t.larkTitle))
    ).toBeTruthy();
  });

  it("while paused, says only that it is paused, and its chats do not promise replies", () => {
    renderPage(page({ paused: true }));

    expect(
      within(step(t.stepPausedTitle)).getByText(t.stepPausedBody("Lin"))
    ).toBeTruthy();
    expect(screen.queryByText(t.stepDay1)).toBeNull();
    expect(screen.queryByText(t.stepGroups)).toBeNull();
    expect(screen.queryByText("/invite @lin_helper")).toBeNull();
    expect(screen.queryByText(t.plainSlackNote)).toBeNull();
    expect(within(section(t.slackTitle)!).getByText(t.plainPausedNote)).toBeTruthy();
  });

  it("gives a member of a paused coworker no admin-only guidance", () => {
    renderPage(
      page({
        paused: true,
        role: "user",
        slack: [],
        lark: [{ connect_id: "imc1_app", disabled: false }],
        larkRoute: route("missing_router"),
      })
    );

    expect(
      within(step(t.stepPausedTitle)).getByText(t.stepPausedMember("Lin"))
    ).toBeTruthy();
    expect(screen.queryByRole("link", { name: t.stepPausedLink })).toBeNull();
    expect(screen.queryByText(t.plainSlackNote)).toBeNull();
    expect(
      within(step(t.stepChat)).getByText(t.stepChatNotRoutedMember(t.larkTitle))
    ).toBeTruthy();
    expect(screen.queryByText(/run the checks/i)).toBeNull();
    expect(screen.getByText(new RegExp(t.routeAskAdmin))).toBeTruthy();
  });
});
