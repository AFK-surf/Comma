import { render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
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

function renderPage(data: BftSwarmConnections, fetchImpl?: typeof globalThis.fetch) {
  const onReread = vi.fn(() => Promise.resolve());
  render(
    <ApiContext
      value={
        fetchImpl
          ? createBftApi({ fetch: fetchImpl, csrfToken: () => "test-csrf" })
          : createBftApi()
      }
    >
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

  it("normalizes Slack credentials via slackSetup while keeping member_scope and inbound_agent_id", async () => {
    const user = userEvent.setup();
    let postedBody: Record<string, unknown> | null = null;
    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      if (url.endsWith("/connections/slack") && init?.method === "POST") {
        postedBody = JSON.parse(String(init.body ?? "{}")) as Record<string, unknown>;
        return new Response(
          JSON.stringify({ ok: true, data: { notice: "Slack app connected." } }),
          { status: 201, headers: { "content-type": "application/json" } }
        );
      }
      return new Response(JSON.stringify({ ok: false }), { status: 404 });
    });

    renderPage(page({ slack: [] }), fetchMock);
    await user.click(screen.getByRole("button", { name: t.addSlack }));
    const dialog = screen.getByRole("dialog", { name: t.addSlack });

    await user.type(
      within(dialog).getByLabelText(new RegExp(t.appId), { selector: "input" }),
      " A08K2M4QX7T "
    );
    await user.type(
      within(dialog).getByLabelText(new RegExp(t.clientId), { selector: "input" }),
      " 7031946258.9184403172655 "
    );
    await user.type(
      within(dialog).getByLabelText(new RegExp(t.clientSecret), { selector: "input" }),
      " 4e1b7c90d2a85f36c1e70b94a8d3f512 "
    );
    await user.type(
      within(dialog).getByLabelText(new RegExp(t.signingSecret), { selector: "input" }),
      " b86f02d7e95a413c8d0f7a21c4e69b35 "
    );

    await user.click(within(dialog).getByRole("button", { name: t.connect }));

    await waitFor(() => {
      expect(postedBody).toEqual({
        app_name: "Lin",
        app_id: "A08K2M4QX7T",
        client_id: "7031946258.9184403172655",
        client_secret: "4e1b7c90d2a85f36c1e70b94a8d3f512",
        signing_secret: "b86f02d7e95a413c8d0f7a21c4e69b35",
        inbound_agent_id: null,
        member_scope: "organization",
      });
    });
  });
});
