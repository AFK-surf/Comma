import type {
  AgentLocationRequest,
  AgentOAuthRequest,
  AgentPersonalImSendRequest,
  AgentPhoneRequest,
  AgentPluginRequest,
  AgentRequest,
  AgentTaskCreateRequest,
  PluginRow,
} from "@comma/core-client";
import { act, render, screen, waitFor, within } from "@comma/test-utils/render";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { AgentRequestCard } from "../AgentRequestCard";
import { groupAgentRequestsByAnchor } from "../agentRequestAnchor";

const devicePosition = vi.hoisted(() => vi.fn());
vi.mock("../../../apps/miniAppDevices", () => ({ location: devicePosition }));

const NOW = 1_700_000_000_000;

const request = (extra: Partial<AgentOAuthRequest> = {}): AgentOAuthRequest => ({
  id: "cap-1",
  type: "oauth_authorization",
  status: "pending",
  outcome: null,
  expiresAt: NOW + 90_000,
  createdAt: NOW - 1_000,
  sourceMessageId: "msg-1",
  oauth: {
    provider: "github",
    alias: "github",
    reason: "An app keeps its code in GitHub.",
    scopes: ["repo", "read:org"],
    authorizationUrl: "https://github.com/login/oauth/authorize?state=s",
  },
  ...extra,
});

function show(value: AgentRequest) {
  const core = createScriptedCore();
  const view = render(
    <AgentRequestCard conversationId="cnv-1" groupId="grp-1" request={value} />,
    { wrapper: ({ children }) => core.wrap(children) }
  );
  return { core, ...view };
}

const receipt = () => screen.getByTestId("agent-request-receipt");

// jsdom tests run on the fake clock setup-clock.ts installs: set its time, and move it.
beforeEach(() => {
  vi.setSystemTime(NOW);
});

afterEach(() => {
  vi.restoreAllMocks();
});

describe("An Agent's location request", () => {
  const asked = (extra: Partial<AgentLocationRequest> = {}): AgentLocationRequest => ({
    id: "cap-2",
    type: "location",
    status: "pending",
    outcome: null,
    expiresAt: NOW + 90_000,
    createdAt: NOW - 1_000,
    sourceMessageId: "msg-1",
    location: { reason: "Find cafes near you." },
    ...extra,
  });

  it("asks the device when the person shares, and sends the position to the core", async () => {
    devicePosition.mockResolvedValue({
      ok: true,
      value: { latitude: 35.67, longitude: 139.76, accuracy: 20 },
    });
    const { core } = show(asked());
    const card = screen.getByTestId("agent-request-card");
    expect(within(card).getByText("Share your location")).toBeTruthy();
    expect(within(card).getByText("Find cafes near you.")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Only this time" }));
    expect(core.sentTo("agentRequests.shareLocation")).toEqual([
      {
        group: "grp-1",
        conversation: "cnv-1",
        request: "cap-2",
        latitude: 35.67,
        longitude: 139.76,
        accuracy: 20,
      },
    ]);
    // Once only: later messages carry no position.
    expect(core.sentTo("locationSharing.set")).toEqual([]);
  });

  it("shares and turns on sharing with each message when the person always shares", async () => {
    devicePosition.mockResolvedValue({
      ok: true,
      value: {
        latitude: 35.67,
        longitude: 139.76,
        accuracy: 20,
        at: "2026-11-23T03:14:00.000Z",
      },
    });
    const { core } = show(asked());
    await userEvent.click(screen.getByRole("button", { name: "Always share" }));
    expect(core.sentTo("agentRequests.shareLocation")).toHaveLength(1);
    expect(core.sentTo("locationSharing.set")).toEqual([{ enabled: true }]);
    // The next message carries this reading.
    await vi.waitFor(() =>
      expect(core.sentTo("locationSharing.report")).toHaveLength(1)
    );
    expect(core.sentTo("locationSharing.report")).toEqual([
      {
        position: {
          latitude: 35.67,
          longitude: 139.76,
          accuracy: 20,
          readAt: Date.parse("2026-11-23T03:14:00.000Z"),
        },
      },
    ]);
  });

  it("says when the system refused, sending nothing", async () => {
    devicePosition.mockResolvedValue({ ok: false, code: "denied", message: "No." });
    const { core } = show(asked());
    await userEvent.click(screen.getByRole("button", { name: "Always share" }));
    expect(screen.getByText(/Location is off for Comma/)).toBeTruthy();
    expect(core.sentTo("agentRequests.shareLocation")).toEqual([]);
    expect(core.sentTo("locationSharing.set")).toEqual([]);
  });

  it("on the desktop, stops at macOS when location is off for Comma, reading nothing", async () => {
    devicePosition.mockClear();
    installNativeBridgeMock({
      appPreferences: {
        requestLocationAuthorization: vi.fn(async () => "denied" as const),
      },
      os: "macos",
      platform: "electron",
    });
    const { core } = show(asked());
    await userEvent.click(screen.getByRole("button", { name: "Always share" }));
    expect(screen.getByText(/Location is off for Comma/)).toBeTruthy();
    expect(devicePosition).not.toHaveBeenCalled();
    expect(core.sentTo("agentRequests.shareLocation")).toEqual([]);
    expect(core.sentTo("locationSharing.set")).toEqual([]);
  });

  it("passes a decline on and closes into a receipt without coordinates", async () => {
    const { core, rerender } = show(asked());
    await userEvent.click(screen.getByRole("button", { name: "Decline" }));
    expect(core.sentTo("agentRequests.decline")).toEqual([
      { group: "grp-1", conversation: "cnv-1", request: "cap-2" },
    ]);
    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={asked({ status: "completed", outcome: "declined" })}
      />
    );
    expect(receipt().textContent).toContain("You did not share your location");
  });
});

describe("An Agent's connect-account request", () => {
  it("takes a secret on the card and sends it to the server, closing into a receipt without it", async () => {
    const user = userEvent.setup({ advanceTimers: (ms) => vi.advanceTimersByTime(ms) });
    const { core, rerender } = show(
      request({
        oauth: {
          provider: "secret",
          alias: "openai",
          label: "OpenAI API Key",
          reason: "The script needs it.",
          scopes: [],
          input: { kind: "secret", label: "OpenAI API Key" },
        },
      })
    );
    const card = screen.getByTestId("agent-request-card");
    expect(within(card).queryByRole("timer")).toBeNull();
    const save = within(card).getByRole("button", { name: "Save" });
    expect(
      save.getAttribute("disabled") ?? save.getAttribute("data-disabled")
    ).not.toBeNull();

    const field = within(card).getByLabelText("OpenAI API Key");
    expect(field.getAttribute("type")).toBe("password");
    await user.type(field, "sk-typed{Enter}");
    expect(core.sentTo("agentRequests.fill")).toEqual([
      {
        group: "grp-1",
        conversation: "cnv-1",
        request: "cap-1",
        values: { value: "sk-typed" },
      },
    ]);

    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={request({
          status: "completed",
          outcome: "connected",
          oauth: {
            provider: "secret",
            alias: "openai",
            label: "OpenAI API Key",
            reason: "The script needs it.",
            scopes: [],
          },
        })}
      />
    );
    expect(receipt().textContent).toContain("Saved");
    expect(receipt().textContent).toContain("OpenAI API Key");
    expect(receipt().textContent).not.toContain("sk-typed");
  });

  it("takes a secret's fields on the card: each required one, and an optional one may stay empty", async () => {
    const user = userEvent.setup({ advanceTimers: (ms) => vi.advanceTimersByTime(ms) });
    const { core } = show(
      request({
        oauth: {
          provider: "secret",
          alias: "lumen-erp",
          reason: "The ERP needs an app key and a secret.",
          scopes: [],
          authorizationUrl: "https://salix.example.com/oauth/secret/form?state=s",
          input: {
            kind: "secret",
            fields: [
              { name: "app_key", label: "App Key", secret: false, optional: false },
              {
                name: "app_secret",
                label: "App Secret",
                secret: true,
                optional: false,
              },
              { name: "token", label: "Token", secret: true, optional: true },
            ],
          },
        },
      })
    );
    const card = screen.getByTestId("agent-request-card");
    expect(within(card).queryByRole("button", { name: /Open form/ })).toBeNull();
    const save = within(card).getByRole("button", { name: "Save" });
    const disabled = () =>
      save.getAttribute("disabled") ?? save.getAttribute("data-disabled");

    expect(within(card).getByLabelText("App Key").getAttribute("type")).not.toBe(
      "password"
    );
    expect(within(card).getByLabelText("App Secret").getAttribute("type")).toBe(
      "password"
    );
    await user.type(within(card).getByLabelText("App Key"), "key-1");
    // A required field is still empty.
    expect(disabled()).not.toBeNull();
    await user.type(within(card).getByLabelText("App Secret"), "s3cr3t{Enter}");
    expect(core.sentTo("agentRequests.fill")).toEqual([
      {
        group: "grp-1",
        conversation: "cnv-1",
        request: "cap-1",
        values: { fields: { app_key: "key-1", app_secret: "s3cr3t", token: "" } },
      },
    ]);
  });

  it("shows a CLI login's device code and opens its page", async () => {
    const user = userEvent.setup({ advanceTimers: (ms) => vi.advanceTimersByTime(ms) });
    show(
      request({
        oauth: {
          provider: "cli",
          alias: "gh",
          reason: "Push the branch.",
          scopes: [],
          authorizationUrl: "https://github.com/login/device",
          input: { kind: "device", code: "ABCD-1234" },
        },
      })
    );
    const card = screen.getByTestId("agent-request-card");
    expect(within(card).getByText("Log in to gh CLI")).toBeTruthy();
    expect(within(card).getByText("ABCD-1234")).toBeTruthy();
    await user.click(within(card).getByRole("button", { name: "Copy code and open" }));
    expect(within(card).getByRole("button", { name: "Open again" })).toBeTruthy();
  });

  it("takes the code a CLI login's page gives and passes it on", async () => {
    const user = userEvent.setup({ advanceTimers: (ms) => vi.advanceTimersByTime(ms) });
    const { core } = show(
      request({
        oauth: {
          provider: "cli",
          alias: "gcloud",
          reason: "Deploy.",
          scopes: [],
          authorizationUrl: "https://accounts.google.com/o/oauth2/auth",
          input: { kind: "paste" },
        },
      })
    );
    const card = screen.getByTestId("agent-request-card");
    expect(within(card).getByRole("button", { name: "Submit" })).toBeTruthy();
    await user.type(within(card).getByLabelText("Code from the page"), "4/abc{Enter}");
    expect(core.sentTo("agentRequests.fill")).toEqual([
      {
        group: "grp-1",
        conversation: "cnv-1",
        request: "cap-1",
        values: { value: "4/abc" },
      },
    ]);
  });

  it("asks a Workspace's own app first, then offers its page on the same card", async () => {
    const user = userEvent.setup({ advanceTimers: (ms) => vi.advanceTimersByTime(ms) });
    const { core } = show(
      request({
        oauth: {
          provider: "lark",
          alias: "lark-ann",
          reason: "Send as you.",
          scopes: [],
          input: {
            kind: "app",
            helpUrl: "https://open.larksuite.com/app",
            redirectUri: "https://api.example.com/v1/oauth/lark/callback",
          },
        },
      })
    );
    const card = screen.getByTestId("agent-request-card");
    expect(
      within(card).getByText("https://api.example.com/v1/oauth/lark/callback")
    ).toBeTruthy();
    await user.type(within(card).getByLabelText("App ID"), "cli_own");
    await user.type(within(card).getByLabelText("App Secret"), "own-secret");
    await user.click(within(card).getByRole("button", { name: "Next" }));
    expect(core.sentTo("agentRequests.fill")).toEqual([
      {
        group: "grp-1",
        conversation: "cnv-1",
        request: "cap-1",
        values: { client_id: "cli_own", client_secret: "own-secret" },
      },
    ]);
  });

  it("asks with the Agent's reason, opens the provider's page, and waits for the browser", async () => {
    const open = vi.spyOn(window, "open").mockReturnValue(null);
    show(request());
    const card = screen.getByTestId("agent-request-card");
    expect(within(card).getByText("Connect GitHub")).toBeTruthy();
    expect(within(card).getByText("An app keeps its code in GitHub.")).toBeTruthy();
    expect(within(card).getByText("repo, read:org")).toBeTruthy();
    expect(within(card).getByRole("timer").textContent).toBe("Expires in 1:30");

    await userEvent.click(
      within(card).getByRole("button", { name: /Authorize in browser/ })
    );
    expect(open).toHaveBeenCalledWith(
      "https://github.com/login/oauth/authorize?state=s",
      "_blank",
      "noopener,noreferrer"
    );
    // The card waits for the browser and can open the page again.
    expect(within(card).getByText("Finish authorizing in your browser…")).toBeTruthy();
    expect(within(card).getByRole("button", { name: /Open again/ })).toBeTruthy();
  });

  it("sends a secret with fields to Comma's form, not to a provider's authorization", async () => {
    const open = vi.spyOn(window, "open").mockReturnValue(null);
    show(
      request({
        oauth: {
          provider: "secret",
          alias: "lumen-erp",
          reason: "The ERP needs an app id and a secret.",
          scopes: [],
          authorizationUrl: "https://salix.example.com/oauth/secret/form?state=s",
        },
      })
    );
    const card = screen.getByTestId("agent-request-card");
    expect(within(card).getByText("Fill in lumen-erp")).toBeTruthy();
    expect(within(card).queryByText(/Comma never sees your password/)).toBeNull();
    expect(within(card).getByText(/It never goes through the chat/)).toBeTruthy();
    expect(
      within(card).queryByRole("button", { name: /Authorize in browser/ })
    ).toBeNull();

    await userEvent.click(within(card).getByRole("button", { name: /Open form/ }));
    expect(open).toHaveBeenCalledWith(
      "https://salix.example.com/oauth/secret/form?state=s",
      "_blank",
      "noopener,noreferrer"
    );
    expect(within(card).getByText("Finish filling in the form…")).toBeTruthy();
  });

  it("shows a secret's service logo when its alias names a known brand, else a key", () => {
    const secret = (alias: string) =>
      request({
        oauth: {
          provider: "secret",
          alias,
          reason: "It is needed.",
          scopes: [],
          authorizationUrl: "https://salix.example.com/oauth/secret/form?state=s",
        },
      });
    const branded = show(secret("didi"));
    expect(
      branded.container.querySelector('[data-plugin-brand="didi"]')
    ).not.toBeNull();
    branded.unmount();
    const plain = show(secret("lumen-erp"));
    expect(plain.container.querySelector("[data-plugin-brand]")).toBeNull();
  });

  it("passes a decline on to the core", async () => {
    const { core } = show(request());
    await userEvent.click(screen.getByRole("button", { name: "Decline" }));
    expect(core.sentTo("agentRequests.decline")).toEqual([
      { group: "grp-1", conversation: "cnv-1", request: "cap-1" },
    ]);
  });

  it("closes into a receipt of how it ended", () => {
    const { rerender } = show(
      request({
        status: "completed",
        outcome: "connected",
        oauth: {
          provider: "github",
          alias: "github",
          reason: "An app keeps its code in GitHub.",
          scopes: [],
          account: "octocat",
        },
      })
    );
    expect(receipt().textContent).toContain("Connected GitHub");
    expect(receipt().textContent).toContain("octocat");
    expect(screen.queryByRole("button")).toBeNull();

    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={request({ status: "completed", outcome: "declined" })}
      />
    );
    expect(receipt().textContent).toContain("You did not connect GitHub");

    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={request({ status: "cancelled" })}
      />
    );
    expect(receipt().textContent).toContain("The Agent withdrew this request");
  });

  it("expires on screen when its deadline passes, though the server has not said so", () => {
    show(request({ expiresAt: NOW + 2_000 }));
    expect(screen.getByRole("timer").textContent).toBe("Expiring soon · 0:02");
    act(() => vi.advanceTimersByTime(2_000));
    expect(receipt().textContent).toContain("The request expired");
  });
});

describe("Where a request's card sits", () => {
  const messages = [
    { messageId: "msg-1", role: "user" },
    { messageId: "reply-1", role: "assistant" },
    { messageId: "msg-2", role: "user" },
  ];

  it("under the Agent's reply to the message its turn served, else on the newest turn", () => {
    const answered = request({ id: "cap-1", sourceMessageId: "msg-1" });
    const waiting = request({ id: "cap-2", sourceMessageId: "msg-2" });
    expect(groupAgentRequestsByAnchor([waiting, answered], messages)).toEqual([
      { messageId: "reply-1", requests: [answered] },
      { messageId: undefined, requests: [waiting] },
    ]);
  });

  it("leaves out a finished request whose turn is not loaded, rather than on the newest turn", () => {
    const waiting = request({ id: "cap-1", sourceMessageId: "msg-2" });
    const older = request({
      id: "cap-2",
      sourceMessageId: "msg-0",
      status: "completed",
      outcome: "connected",
    });
    const unsourced = request({
      id: "cap-3",
      sourceMessageId: null,
      status: "expired",
    });
    expect(groupAgentRequestsByAnchor([waiting, older, unsourced], messages)).toEqual([
      { messageId: undefined, requests: [waiting] },
    ]);
  });
});

describe("An Agent's request to use a phone", () => {
  const phone = (extra: Partial<AgentPhoneRequest> = {}): AgentPhoneRequest => ({
    id: "cap-p",
    type: "computer_use_start",
    status: "pending",
    outcome: null,
    expiresAt: NOW + 600_000,
    createdAt: NOW - 1_000,
    sourceMessageId: null,
    phone: {
      title: "Pixel 8 · Android 15",
      target: "android:3B162S00P0N00000",
      deviceId: "dev_mac",
    },
    ...extra,
  });

  it("passes its owner's answer on, and says when someone else may not answer", async () => {
    const core = createScriptedCore({
      calls: (name, params) => {
        if (
          name === "agentRequests.decide" &&
          (params as { approved: boolean }).approved
        )
          throw Object.assign(new Error("forbidden"), { code: "forbidden" });
        return null;
      },
    });
    render(
      <AgentRequestCard conversationId="cnv-1" groupId="grp-1" request={phone()} />,
      {
        wrapper: ({ children }) => core.wrap(children),
      }
    );
    const card = screen.getByTestId("agent-request-card");
    expect(within(card).getByText("Use Pixel 8 · Android 15?")).toBeTruthy();
    await userEvent.click(within(card).getByRole("button", { name: "Allow" }));
    expect(core.sentTo("agentRequests.decide")).toEqual([
      { group: "grp-1", conversation: "cnv-1", request: "cap-p", approved: true },
    ]);
    expect(
      await within(card).findByText("Only the phone's owner can answer this.")
    ).toBeTruthy();
    await userEvent.click(within(card).getByRole("button", { name: "Deny" }));
    expect(core.sentTo("agentRequests.decide")).toHaveLength(2);
  });

  it("closes into a receipt of the answer", () => {
    show(phone({ status: "completed", outcome: "allowed" }));
    expect(receipt().textContent).toContain("Allowed in this chat");
  });

  it("asks for a computer's simulator as the simulator it is, of that computer's owner", () => {
    show(
      phone({
        phone: {
          title: "iPhone 17 Pro · iOS 27.2",
          target: "simulator:0702F8CC-2E2A-4D0A-8401-C37FA01E1646",
          deviceId: "dev_mac",
        },
      })
    );
    const card = screen.getByTestId("agent-request-card");
    expect(within(card).getByText("Use iPhone 17 Pro · iOS 27.2?")).toBeTruthy();
    expect(
      within(card).getByText(
        "An agent in this chat asks to see and operate this simulator."
      )
    ).toBeTruthy();
    expect(
      within(card).getByText(
        "Only the owner of the computer the simulator runs on can answer."
      )
    ).toBeTruthy();
  });
});

const row = (extra: Partial<PluginRow> = {}): PluginRow => ({
  id: "notion",
  name: "Notion",
  summary: "",
  brand: "notion",
  category: "Productivity",
  installed: false,
  locked: false,
  mcps: [],
  skills: [],
  activity: "idle",
  ...extra,
});
const catalog = (plugin: PluginRow) => ({
  status: "ready",
  workspace: "wsp-1",
  plugins: [plugin],
  installed: [],
  categories: [],
});

describe("A Router's plugin install request", () => {
  const asked = (extra: Partial<AgentPluginRequest> = {}): AgentPluginRequest => ({
    id: "cap-plugin",
    type: "plugin_install",
    status: "pending",
    outcome: null,
    expiresAt: NOW + 600_000,
    createdAt: NOW - 1_000,
    sourceMessageId: "msg-1",
    plugin: {
      id: "notion",
      name: "Notion",
      reason: "To save the meeting notes in your workspace.",
      brand: "notion",
      workspace: "wsp-1",
    },
    ...extra,
  });
  function showWith(value: AgentPluginRequest, plugin: PluginRow) {
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "plugins" && topic.workspace === "wsp-1"
          ? catalog(plugin)
          : undefined,
      calls: () => ({}),
    });
    const view = render(
      <AgentRequestCard conversationId="cnv-1" groupId="grp-1" request={value} />,
      { wrapper: ({ children }) => core.wrap(children) }
    );
    return { core, ...view };
  }

  it("adds the plugin the way the Plugins page does, and closes into the server's receipt", async () => {
    const { core, rerender } = showWith(asked(), row());
    const card = screen.getByTestId("agent-request-card");
    expect(within(card).getByText("Add Notion")).toBeTruthy();
    const add = within(card).getByRole("button", { name: "Add to Comma" });
    expect(
      add.getAttribute("disabled") ?? add.getAttribute("data-disabled")
    ).toBeNull();
    expect(
      within(card).getByText("To save the meeting notes in your workspace.")
    ).toBeTruthy();
    await userEvent.click(add);
    expect(core.sentTo("plugin.install")).toEqual([
      { plugin: "notion", workspace: "wsp-1" },
    ]);
    // Installed, here or on the Plugins page: the server ends the request.
    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={asked({ status: "completed", outcome: "installed" })}
      />
    );
    expect(receipt().textContent).toContain("Added Notion");
  });

  it("waits while the install is under way, and shows the scan an install by a scan needs", async () => {
    const { core } = showWith(
      asked(),
      row({ activity: "scanning", scan: { url: "https://open.feishu.cn/scan/abc" } })
    );
    await act(async () => {});
    expect(screen.getByRole("dialog")).toBeTruthy();
    expect(screen.getByText("Adding…")).toBeTruthy();
    // The scan's dialog is modal: the card behind it is hidden from the accessibility tree.
    const add = screen.getByRole("button", { hidden: true, name: "Add to Comma" });
    expect(
      add.getAttribute("disabled") ?? add.getAttribute("data-disabled")
    ).not.toBeNull();
    expect(core.sentTo("plugin.install")).toEqual([]);
  });

  it("keeps the member's scan open after the bot's scan installs the plugin and ends the request", async () => {
    const { core, rerender } = showWith(
      asked(),
      row({ activity: "scanning", scan: { url: "https://open.feishu.cn/scan/bot" } })
    );
    await act(async () => {});
    expect(screen.getByRole("dialog", { name: "Connect Notion" })).toBeTruthy();
    // A new Lark/Feishu install is installed (the server ends the request) before the member's own sign-in.
    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={asked({ status: "completed", outcome: "installed" })}
      />
    );
    await act(async () => {
      core.emit(
        "plugins",
        catalog(
          row({
            installed: true,
            activity: "scanning",
            scan: { url: "https://open.feishu.cn/scan/member", step: "member" },
          })
        )
      );
    });
    expect(
      screen.getByRole("dialog", { name: "Let Comma use Notion as you" })
    ).toBeTruthy();
    expect(receipt().textContent).toContain("Added Notion");
    await act(async () => {
      core.emit("plugins", catalog(row({ installed: true })));
    });
    expect(screen.queryByRole("dialog")).toBeNull();
  });

  it("lets an install waiting on the browser start again, as the Plugins page does", async () => {
    const { core } = showWith(asked(), row({ activity: "authorizing" }));
    await act(async () => {});
    expect(screen.getByText("Finish authorizing in your browser…")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Open again" }));
    expect(core.sentTo("plugin.install")).toEqual([
      { plugin: "notion", workspace: "wsp-1" },
    ]);
  });

  it("passes a decline on, and closes into the receipt the server answers with", async () => {
    const { core, rerender } = showWith(asked(), row());
    await userEvent.click(screen.getByRole("button", { name: "Decline" }));
    expect(core.sentTo("agentRequests.decline")).toEqual([
      { group: "grp-1", conversation: "cnv-1", request: "cap-plugin" },
    ]);
    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={asked({ status: "completed", outcome: "declined" })}
      />
    );
    expect(receipt().textContent).toContain("You did not add Notion");
  });
});

describe("AgentRequestCard (task_create)", () => {
  const asked = (
    extra: Partial<AgentTaskCreateRequest> = {}
  ): AgentTaskCreateRequest => ({
    id: "cap-task",
    type: "task_create",
    status: "pending",
    outcome: null,
    expiresAt: NOW + 600_000,
    createdAt: NOW - 1_000,
    sourceMessageId: "msg-1",
    taskCreate: {
      prompt: "Refactor the login flow",
      title: null,
      result: null,
    },
    ...extra,
  });

  it("shows created, declined, and expired receipts", () => {
    const { rerender } = show(
      asked({
        status: "completed",
        outcome: "created",
        taskCreate: {
          prompt: "Refactor the login flow",
          title: "Refactor login",
          result: {
            kind: "task",
            conversationId: "cnv-new",
            groupId: "grp-new",
            targetLabel: "zanwei.guo",
            modelLabel: "claude-fable-5-2",
          },
        },
      })
    );
    expect(receipt().textContent).toContain("Task created");
    expect(receipt().textContent).toContain("zanwei.guo / claude-fable-5-2");

    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={asked({ status: "completed", outcome: "declined" })}
      />
    );
    expect(receipt().textContent).toContain("Cancelled");

    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={asked({ status: "expired" })}
      />
    );
    expect(receipt().textContent).toContain("No task was created");
  });
});

describe("AgentRequestCard (personal_im_send)", () => {
  const longMessage =
    "Release checklist for Q4 launch:\n" +
    "1. Verify Feishu and Lark confirmation cards render full text without truncating past 280 characters.\n" +
    "2. Confirm SHA-256 digest is recomputed locally on the client and submitted on approval.\n" +
    "3. Double-check that attribution suffix and allowlist checkbox work end-to-end across both providers. ".repeat(
      2
    );

  function buildSpec(
    overrides: Partial<AgentPersonalImSendRequest["personalImSend"]> = {}
  ): AgentPersonalImSendRequest["personalImSend"] {
    return {
      provider: "feishu" as const,
      senderOpenId: "ou_lin_01",
      senderName: "Lin Chen",
      targetType: "chat_id" as const,
      targetId: "oc_release_01",
      targetLabel: "Release Readiness",
      targetLabelVerified: true,
      replyToMessageId: "om_parent_42",
      replyInThread: true,
      text: longMessage,
      textPreview: longMessage.slice(0, 280),
      contentSha256: "a".repeat(64),
      digestMatches: true,
      attributionApplied: true,
      attributionText: "Sent via Comma",
      ...overrides,
    };
  }

  function asked(
    extra: Partial<AgentPersonalImSendRequest> = {},
    specOverrides: Partial<AgentPersonalImSendRequest["personalImSend"]> = {}
  ): AgentPersonalImSendRequest {
    return {
      id: "cap-pim-1",
      type: "personal_im_send",
      status: "pending",
      outcome: null,
      expiresAt: NOW + 600_000,
      createdAt: NOW - 1_000,
      sourceMessageId: "msg-1",
      personalImSend: buildSpec(specOverrides),
      ...extra,
    };
  }

  it("renders full text, verifies digest synchronously, and submits digest with trustTarget", async () => {
    const user = userEvent.setup();
    const req = asked();
    const { core } = show(req);

    expect(screen.getByText("Confirm Feishu message")).toBeVisible();
    expect(screen.getByText("Lin Chen")).toHaveAttribute("title", "ou_lin_01");
    expect(screen.queryByText("ou_lin_01")).toBeNull();
    expect(screen.getByText("Release Readiness")).toHaveAttribute(
      "title",
      "Group chat (oc_release_01)"
    );
    expect(screen.queryByText("Verified")).toBeNull();
    expect(screen.queryByText("oc_release_01")).toBeNull();
    expect(screen.getByText("Replying in thread")).toHaveAttribute(
      "title",
      "om_parent_42"
    );
    expect(screen.queryByText("om_parent_42")).toBeNull();
    expect(screen.getByTestId("personal-im-message-text").textContent).toBe(
      longMessage
    );
    expect(screen.getByText("— Sent via Comma")).toBeVisible();

    const confirmButton = screen.getByRole("button", { name: "Confirm & send" });
    expect(confirmButton).toBeEnabled();

    const trustCheckbox = screen.getByRole("checkbox", {
      name: "Always send to this target without asking",
    });
    await user.click(trustCheckbox);
    await user.click(confirmButton);

    expect(core.sentTo("agentRequests.decidePersonalImSend")).toEqual([
      {
        group: "grp-1",
        conversation: "cnv-1",
        request: "cap-pim-1",
        approved: true,
        trustTarget: true,
        contentSha256: req.personalImSend.contentSha256,
      },
    ]);
  });

  it("blocks approval when digestMatches is false", () => {
    const req = asked({}, { digestMatches: false });
    show(req);

    expect(screen.getByTestId("personal-im-digest-mismatch")).toBeVisible();
    expect(screen.getByRole("button", { name: "Confirm & send" })).toBeDisabled();
  });

  it("hides allowlist checkbox for unverified target and shows uncertain-outcome error on approve failure", async () => {
    const user = userEvent.setup();
    const req = asked(
      {},
      {
        provider: "lark",
        targetType: "open_id",
        targetId: "ou_peer_99",
        targetLabel: null,
        targetLabelVerified: false,
      }
    );
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "agentRequests.decidePersonalImSend") {
          throw new Error("network timeout");
        }
        return null;
      },
    });
    render(<AgentRequestCard conversationId="cnv-1" groupId="grp-1" request={req} />, {
      wrapper: ({ children }) => core.wrap(children),
    });

    expect(screen.getByText("Confirm Lark message")).toBeVisible();
    expect(screen.getByText("Unverified target — check ID")).toBeVisible();
    expect(screen.getByText("ou_peer_99")).toBeVisible();
    expect(
      screen.queryByRole("checkbox", {
        name: "Always send to this target without asking",
      })
    ).toBeNull();

    await user.click(screen.getByRole("button", { name: "Confirm & send" }));
    await waitFor(() => {
      expect(
        screen.getByText(
          "Delivery outcome uncertain. Check Feishu/Lark before retrying."
        )
      ).toBeVisible();
    });
  });

  it("disables actions while executing", () => {
    const req = asked(
      { status: "executing" },
      {
        provider: "lark",
        targetType: "open_id",
        targetId: "ou_peer_99",
        targetLabel: null,
        targetLabelVerified: false,
      }
    );
    show(req);

    expect(screen.getByText("Confirm Lark message")).toBeVisible();
    expect(screen.getByText("Unverified target — check ID")).toBeVisible();
    expect(screen.getByText("ou_peer_99")).toBeVisible();
    expect(screen.getByRole("button", { name: "Decline" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "Sending…" })).toBeDisabled();
  });

  it("shows sent, declined, unknown-outcome failed, and expired receipts", () => {
    const sentReq = asked(
      { status: "completed", outcome: "sent" },
      { messageId: "om_sent_77" }
    );
    const { rerender } = show(sentReq);
    expect(receipt().textContent).toContain("Sent to Release Readiness");
    expect(receipt().textContent).not.toContain("om_sent_77");
    expect(within(receipt()).getByText("Sent to Release Readiness")).toHaveAttribute(
      "title",
      "om_sent_77"
    );

    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={asked({ status: "completed", outcome: "declined" })}
      />
    );
    expect(receipt().textContent).toContain("Declined");

    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={asked(
          { status: "completed", outcome: "failed" },
          { error: "unknown_delivery_outcome_do_not_retry" }
        )}
      />
    );
    expect(receipt().textContent).toContain("Send failed");
    expect(receipt().textContent).toContain(
      "Delivery outcome unknown. Check Feishu/Lark before retrying."
    );

    rerender(
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={asked({ status: "expired" })}
      />
    );
    expect(receipt().textContent).toContain("No message was sent");
  });

  it("renders Slack personal_im_send confirmation card with Slack title and verified channel label", async () => {
    const user = userEvent.setup({ advanceTimers: (ms) => vi.advanceTimersByTime(ms) });
    const req = asked(
      { id: "cap-slack-1" },
      {
        provider: "slack",
        senderOpenId: "U0TEST123",
        senderName: "Lin Chen",
        targetType: "chat_id",
        targetId: "C0TEST123",
        targetLabel: "#engineering",
        targetLabelVerified: true,
        text: "Phase 3C is ready for review.",
        contentSha256: "slack-sha256-test",
      }
    );
    const { core } = show(req);

    const card = screen.getByTestId("agent-request-card");
    expect(within(card).getByText("Confirm Slack message")).toBeVisible();
    expect(within(card).getByText("Lin Chen")).toBeVisible();
    expect(within(card).getByText("#engineering")).toBeVisible();
    expect(within(card).getByText("Phase 3C is ready for review.")).toBeVisible();

    await user.click(
      within(card).getByRole("checkbox", {
        name: "Always send to this target without asking",
      })
    );
    await user.click(within(card).getByRole("button", { name: "Confirm & send" }));

    expect(core.sentTo("agentRequests.decidePersonalImSend")).toEqual([
      {
        group: "grp-1",
        conversation: "cnv-1",
        request: "cap-slack-1",
        approved: true,
        trustTarget: true,
        contentSha256: "slack-sha256-test",
      },
    ]);
  });
});
