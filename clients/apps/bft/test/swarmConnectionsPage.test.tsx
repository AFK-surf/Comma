import { render, screen, within } from "@testing-library/react";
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

const pendingSlack = {
  connect_id: "imc1_pending",
  app_name: "Lin Helper",
  bot_username: "lin_helper",
  installed: false,
  disabled: false,
  workspace: "Acme Workspace",
  inbound_agent: "Router · router",
  install_url: "https://slack.example/install",
  client_secret_configured: true,
  signing_secret_configured: true,
  auto_join_public_channels: false,
  updated_at: null,
};

function page({
  slack = [pendingSlack],
}: { slack?: unknown[] } = {}): BftSwarmConnections {
  return swarmConnectionsSchema.parse({
    project: {
      id: "p1",
      name: "Lin",
      role: "admin",
    },
    org_admin: true,
    messaging: {
      status: "ok",
      feishu: { apps: [], connects: [], route: ready },
      slack: {
        app_name: "Lin",
        manifest: null,
        inbound_agents: [],
        default_inbound_agent_id: null,
        task_models: [],
        connects: slack,
      },
      lark: { connects: [], route: ready, scope_json: null },
      qq: { connects: [], route: ready },
      telegram: { connects: [], route: ready },
      wecom: { connects: [], route: ready },
    },
    signal: { status: "ok", number: null, bindings: [], bindings_truncated: false },
    accounts: { status: "ok", connections: [], providers: [] },
    composio: { status: "ok", configured: false, toolkits: [] },
    tailnet: { status: "unavailable" },
  });
}

function renderPage(data: BftSwarmConnections) {
  const onReread = vi.fn(() => Promise.resolve());
  render(
    <ApiContext value={createBftApi()}>
      <SwarmConnectionsPage
        first={{ state: "ready", data }}
        onReread={onReread}
        onRetry={vi.fn()}
        org="acme"
        project="p1"
      />
    </ApiContext>
  );
  return { onReread };
}

const section = (title: string) =>
  screen.queryByRole("heading", { level: 3, name: title })?.closest("section") ?? null;

afterEach(() => {
  window.history.replaceState(null, "", "/");
});

describe("Swarm Connections page", () => {
  it("shows every channel of a Swarm directly", () => {
    renderPage(page({ slack: [pendingSlack] }));

    expect(section(t.qqTitle)?.closest("details")).toBeNull();
    for (const title of [t.feishuTitle, t.larkTitle, t.slackTitle])
      expect(section(title)).not.toBeNull();
    expect(screen.getByRole("link", { name: t.openInstall })).toBeTruthy();
    expect(within(section(t.qqTitle)!).getByText(t.qqNote)).toBeTruthy();
    expect(screen.getByRole("button", { name: t.addQq })).toBeTruthy();
  });
});
