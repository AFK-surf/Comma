import {
  act,
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createBftApi } from "../src/api";
import { App } from "../src/App";
import { ApiContext } from "../src/resource";
import { navigate } from "../src/router";
import {
  allSlackCredentialsValid,
  normalizeSlackCredentialInput,
  validateSlackCredential,
} from "../src/slackSetup";
import { buildOpenSlackHref } from "../src/TeamOnboardingPage";
import { DEFAULT_MONOID_ORIGIN, resolveMonoidOrigin } from "../src/useMonoidConnect";
import {
  isValidSlackConfigToken,
  previewSlackBotName,
  slackJoinChannelsSchema,
  slackPublicChannelsSchema,
  teamOnboardingSchema,
  type BftSlackJoinChannels,
  type BftSlackPublicChannels,
  type BftTeamOnboarding,
} from "../src/teamOnboardingApi";

function setLocale(locale: "en" | "zh_Hans") {
  let meta = document.querySelector('meta[name="bft-locale"]');
  if (!meta) {
    meta = document.createElement("meta");
    meta.setAttribute("name", "bft-locale");
    document.head.appendChild(meta);
  }
  meta.setAttribute("content", locale);
}

afterEach(() => {
  cleanup();
  document.querySelector('meta[name="bft-locale"]')?.remove();
  window.history.replaceState(null, "", "/");
});

function makeOnboarding(overrides: Partial<BftTeamOnboarding> = {}): BftTeamOnboarding {
  return {
    org: { slug: "northstar", name: "Northstar", role: "owner" },
    project: { id: "prj_1", name: "Northstar", slug: "northstar" },
    can_create_project: true,
    billing: {
      ready: true,
      status: "known",
      entitlement_mode: "credits",
      can_manage: true,
      current_credits: 5000,
      daily_spend_cap_credits: null,
      controls_status: "known",
    },
    slack: {
      status: "not_connected",
      connected: false,
      installed: false,
      connect_id: null,
      workspace_name: null,
      install_url: null,
      manifest_create_url: "https://api.slack.com/apps?new_app=1&manifest_json=%7B%7D",
      missing_scopes: [],
      scope_status: "unknown",
    },
    milestones: {
      org_and_billing_ready: {
        ready: true,
        status: "known",
        org_status: "active",
        entitlement_mode: "credits",
        current_credits: 5000,
      },
      default_swarm_ready: {
        ready: true,
        status: "known",
        project_id: "prj_1",
        salix_group_id: "grp_1",
        router_ready: true,
        remote_ready: true,
      },
      slack_app_configured: {
        ready: false,
        status: "not_connected",
        connect_id: null,
        app_id: null,
      },
      slack_oauth_installed: {
        ready: false,
        status: "not_connected",
        workspace_name: null,
        missing_scopes: [],
        scope_status: "unknown",
      },
      bot_joined_channel: {
        ready: false,
        status: "known",
        channel_count: 0,
      },
      tool_or_monoid_connected: {
        ready: false,
        status: "known",
        optional: true,
        oauth_connected: false,
        composio_connected: false,
        monoid_connected: false,
        monoid_bound: false,
      },
      first_activity_seen: {
        ready: false,
        status: "known",
        slack_activity_seen: false,
        observed_slack_conversations: 0,
        count_is_lower_bound: false,
      },
    },
    blocked_stage: "slack_app_configured",
    waiting_on: "customer",
    next_action: "Create and connect a Slack app",
    ...overrides,
  };
}

function installedOnboarding(
  overrides: Partial<BftTeamOnboarding> = {}
): BftTeamOnboarding {
  const base = makeOnboarding();
  return makeOnboarding({
    slack: {
      status: "installed",
      connected: true,
      installed: true,
      connect_id: "con_slack_1",
      workspace_name: "Northstar",
      install_url: "https://slack.com/oauth/v2/authorize?client_id=1",
      manifest_create_url: null,
      missing_scopes: [],
      scope_status: "known",
    },
    milestones: {
      ...base.milestones,
      slack_app_configured: {
        ready: true,
        status: "installed",
        connect_id: "con_slack_1",
        app_id: "A08K2M4QX7T",
      },
      slack_oauth_installed: {
        ready: true,
        status: "installed",
        workspace_name: "Northstar",
        missing_scopes: [],
        scope_status: "known",
      },
    },
    ...overrides,
  });
}

function jsonResponse(data: unknown, status = 200) {
  return new Response(JSON.stringify({ ok: true, data }), {
    status,
    headers: { "content-type": "application/json" },
  });
}

function errorResponse(
  status: number,
  code: string,
  message: string,
  details?: Record<string, unknown>
) {
  return new Response(
    JSON.stringify({
      ok: false,
      error: { code, message, ...(details ? { details } : {}) },
    }),
    {
      status,
      headers: { "content-type": "application/json" },
    }
  );
}

function makeChecksPayload(
  overrides: {
    credentials?: Record<string, unknown>;
    token_live?: Record<string, unknown>;
    scopes?: Record<string, unknown>;
    channels_joined?: Record<string, unknown>;
  } = {}
) {
  return {
    recorded: true,
    warning: null,
    checks: {
      ran_at: "2026-12-29T10:00:00Z",
      gates: [
        {
          gate_id: "credentials",
          label: "Credentials",
          status: "ok",
          reason_class: "configured",
          next_action: null,
          required: true,
          evidence: {},
          ...overrides.credentials,
        },
        {
          gate_id: "token_live",
          label: "Token",
          status: "ok",
          reason_class: "token_valid",
          next_action: null,
          required: true,
          evidence: {},
          ...overrides.token_live,
        },
        {
          gate_id: "scopes",
          label: "Scopes",
          status: "ok",
          reason_class: "scopes_complete",
          next_action: null,
          required: true,
          evidence: { missing_scopes: [] },
          ...overrides.scopes,
        },
        {
          gate_id: "channels_joined",
          label: "Bot joined at least one channel",
          status: "needs_manual",
          reason_class: "no_channels_joined",
          next_action: null,
          required: true,
          evidence: { channels_joined: 0, truncated: false },
          ...overrides.channels_joined,
        },
      ],
    },
  };
}

function renderAt(
  path: string,
  fetchImpl: typeof globalThis.fetch,
  locale: "en" | "zh_Hans" = "zh_Hans"
) {
  setLocale(locale);
  window.history.replaceState(null, "", path);
  const api = createBftApi({
    fetch: fetchImpl,
    csrfToken: () => "test-csrf",
  });
  return render(
    <ApiContext value={api}>
      <App />
    </ApiContext>
  );
}

describe("slackSetup, config token validator & lossless Zod contracts", () => {
  it("validates credentials, config tokens, bot name previews, open-Slack links, and preserves nullable booleans", () => {
    expect(isValidSlackConfigToken("xoxe.xoxp-1-abc")).toBe(true);
    expect(isValidSlackConfigToken("xoxe-1-abc")).toBe(true);
    expect(isValidSlackConfigToken("  xoxe-1-abc  ")).toBe(true);
    expect(isValidSlackConfigToken("xoxb-123")).toBe(false);
    expect(isValidSlackConfigToken("xoxe-")).toBe(false);
    expect(isValidSlackConfigToken(`xoxe-${"a".repeat(4100)}`)).toBe(false);
    expect(isValidSlackConfigToken("xoxe-abc\u0007def")).toBe(false);

    expect(previewSlackBotName("")).toEqual({
      appName: "Comma",
      displayName: "Comma",
      handle: "comma",
      fellBackToDefault: false,
    });
    expect(previewSlackBotName("Comma")).toEqual({
      appName: "Comma",
      displayName: "Comma",
      handle: "comma",
      fellBackToDefault: false,
    });
    expect(previewSlackBotName("Northstar AI")).toEqual({
      appName: "Northstar AI",
      displayName: "Northstar AI",
      handle: "northstarai",
      fellBackToDefault: false,
    });
    expect(previewSlackBotName("北极星助手")).toEqual({
      appName: "北极星助手",
      displayName: "Comma",
      handle: "comma",
      fellBackToDefault: true,
    });
    expect(previewSlackBotName("slackbot")).toMatchObject({
      displayName: "Comma",
      handle: "comma",
      fellBackToDefault: true,
    });
    expect(previewSlackBotName("Slack Bot")).toMatchObject({
      displayName: "Comma",
      handle: "comma",
      fellBackToDefault: true,
    });
    expect(previewSlackBotName("here")).toMatchObject({
      displayName: "Comma",
      handle: "comma",
      fellBackToDefault: true,
    });
    expect(previewSlackBotName("h e r e")).toMatchObject({
      displayName: "Comma",
      handle: "comma",
      fellBackToDefault: true,
    });

    expect(normalizeSlackCredentialInput("  A08K2M4QX7T \n")).toEqual({
      value: "A08K2M4QX7T",
      trimmed: true,
    });

    expect(
      validateSlackCredential("client_id", {
        app_id: "",
        client_id: "A08K2M4QX7T",
        client_secret: "",
        signing_secret: "",
      }).issue
    ).toEqual({ kind: "swapped", matchedLabel: "App ID" });

    expect(
      allSlackCredentialsValid({
        app_id: "A08K2M4QX7T",
        client_id: "7031946258.9184403172655",
        client_secret: "4e1b7c90d2a85f36c1e70b94a8d3f512",
        signing_secret: "b86f02d7e95a413c8d0f7a21c4e69b35",
      })
    ).toBe(true);

    expect(buildOpenSlackHref("A08K2M4QX7T")).toBe(
      "https://slack.com/app_redirect?app=A08K2M4QX7T"
    );
    expect(buildOpenSlackHref("A/B?C")).toBe(
      "https://slack.com/app_redirect?app=A%2FB%3FC"
    );
    expect(buildOpenSlackHref(null)).toBe("https://app.slack.com/client");

    const parsed = teamOnboardingSchema.parse(
      makeOnboarding({
        milestones: {
          ...makeOnboarding().milestones,
          default_swarm_ready: {
            ready: true,
            status: "known",
            project_id: "prj_1",
            salix_group_id: "grp_1",
            router_ready: true,
            remote_ready: null,
          },
          tool_or_monoid_connected: {
            ready: false,
            status: "unknown",
            optional: true,
            oauth_connected: null,
            composio_connected: null,
            monoid_connected: null,
            monoid_bound: true,
          },
        },
      })
    );
    expect(parsed.milestones.default_swarm_ready.remote_ready).toBeNull();
    expect(parsed.milestones.tool_or_monoid_connected.monoid_bound).toBe(true);

    const ch = slackPublicChannelsSchema.parse({
      connect_id: "con_1",
      channels: [{ id: "C1", name: "eng", is_member: false, num_members: 5 }],
      truncated: false,
    });
    expect(ch.channels[0]?.is_ext_shared).toBeNull();

    const joinRes = slackJoinChannelsSchema.parse({
      connect_id: "con_1",
      triage_enabled: null,
      results: [{ channel_id: "C1", ok: true, is_ext_shared: null }],
    });
    expect(joinRes.triage_enabled).toBeNull();
  });
});

describe("TeamOnboardingPage — S1 single-token default, error handling & S2a/S2b progressive disclosure", () => {
  it("renders S1 single-token default in en with password mask, Eye toggle, never-stored note, creates app -> S3, and handles visibilitychange return (uninstalled stays S3)", async () => {
    const user = userEvent.setup();
    const openSpy = vi.spyOn(window, "open").mockImplementation(() => null);
    let created = false;
    let botCheckCalls = 0;
    let tokenBody: Record<string, unknown> | null = null;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(
          makeOnboarding({
            slack: {
              status: created ? "pending_install" : "not_connected",
              connected: false,
              installed: false,
              connect_id: created ? "con_tok_1" : null,
              workspace_name: null,
              install_url: created
                ? "https://slack.com/oauth/v2/authorize?client_id=tok1"
                : null,
              manifest_create_url: "https://api.slack.com/apps?new_app=1",
              missing_scopes: [],
              scope_status: "unknown",
            },
          })
        );
      }
      if (
        url.endsWith("/projects/prj_1/connections/slack/from-config-token") &&
        method === "POST"
      ) {
        tokenBody = JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>;
        created = true;
        return jsonResponse(
          {
            connect: { connect_id: "con_tok_1" },
            oauth_url: "https://slack.com/oauth/v2/authorize?client_id=tok1",
            notice: "Created",
          },
          201
        );
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        botCheckCalls += 1;
        return jsonResponse(makeChecksPayload());
      }
      return errorResponse(404, "not_found", "Not found");
    });

    try {
      renderAt("/onboarding/team?org=northstar", fetchMock, "en");

      // S1a: Name your Slack bot (no token input, no manual 4-key link)
      await screen.findByRole("heading", { name: "Name your Slack bot" });
      expect(screen.getByText("@comma")).toBeInTheDocument();
      expect(screen.queryByLabelText(/Paste the code/)).toBeNull();
      expect(screen.queryByText(/Enter 4 keys/)).toBeNull();
      expect(screen.queryByLabelText(/Client Secret/)).toBeNull();

      const nameInput = screen.getByLabelText("Bot name") as HTMLInputElement;
      expect(nameInput.value).toBe("Comma");
      await user.clear(nameInput);
      await user.type(nameInput, "Northstar AI");
      expect(screen.getByText("@northstarai")).toBeInTheDocument();

      await user.click(screen.getByRole("button", { name: "Continue" }));

      // S1b: Open Slack to generate code + paste auto-submit
      await screen.findByRole("heading", { name: "Let Slack create “Northstar AI”" });
      expect(
        screen.getByText(
          "Pasting creates the bot right away. The code is used once and never stored."
        )
      ).toBeInTheDocument();
      expect(
        screen.getByRole("link", { name: "Open Slack to generate code" })
      ).toBeVisible();
      expect(screen.queryByRole("button", { name: "Create now" })).toBeNull();

      const tokenInput = screen.getByLabelText("Paste the code from Slack");
      expect(tokenInput).toHaveAttribute("type", "password");

      await user.click(screen.getByRole("button", { name: "Show code" }));
      expect(tokenInput).toHaveAttribute("type", "text");
      await user.click(screen.getByRole("button", { name: "Hide code" }));
      expect(tokenInput).toHaveAttribute("type", "password");

      // Pasting a valid Refresh Token (xoxe-...) auto-submits without needing a second click
      await user.click(tokenInput);
      await user.paste("xoxe-1-valid-refresh-token");

      await screen.findByRole("heading", { name: "Install to workspace" });
      expect(tokenBody).toMatchObject({
        config_token: "xoxe-1-valid-refresh-token",
        app_name: "Northstar AI",
        inbound_agent_id: null,
        member_scope: "organization",
      });
      expect(openSpy).toHaveBeenCalledWith(
        "https://slack.com/oauth/v2/authorize?client_id=tok1",
        "_blank",
        "noopener,noreferrer"
      );

      // Return from OAuth tab WITHOUT installing -> stays on S3 with hint, does NOT call bot-checks or jump to credentials
      act(() => {
        document.dispatchEvent(new Event("visibilitychange"));
      });
      await screen.findByText(/Not installed yet/);
      expect(
        screen.getByRole("heading", { name: "Install to workspace" })
      ).toBeInTheDocument();
      expect(botCheckCalls).toBe(0);
    } finally {
      openSpy.mockRestore();
    }
  });

  it("handles S1 422 invalid_configuration_token vs invalid_manifest, 403 configuration_access_denied, 502 slack_unavailable, 429 countdown, 504 timeout choices, and 502 -> S2b locked app_id with exact app_id guard", async () => {
    const user = userEvent.setup();
    const openSpy = vi.spyOn(window, "open").mockImplementation(() => null);
    let mode:
      | "422"
      | "422_manifest"
      | "403"
      | "502_unavail"
      | "429"
      | "504"
      | "502_created" = "422";
    let saved502 = false;
    let botCheckCalls = 0;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(
          makeOnboarding(
            saved502
              ? {
                  slack: {
                    status: "pending_install",
                    connected: false,
                    installed: false,
                    connect_id: "con_502_1",
                    workspace_name: null,
                    install_url: "https://slack.com/oauth/v2/authorize?client_id=502",
                    manifest_create_url: "https://api.slack.com/apps?new_app=1",
                    missing_scopes: [],
                    scope_status: "unknown",
                  },
                  milestones: {
                    ...makeOnboarding().milestones,
                    slack_app_configured: {
                      ready: true,
                      status: "pending_install",
                      connect_id: "con_502_1",
                      app_id: "A05WRONG999",
                    },
                  },
                }
              : {}
          )
        );
      }
      if (
        url.endsWith("/projects/prj_1/connections/slack/from-config-token") &&
        method === "POST"
      ) {
        if (mode === "422") {
          return errorResponse(422, "invalid_configuration_token", "Invalid token");
        }
        if (mode === "422_manifest") {
          return errorResponse(422, "invalid_manifest", "Manifest invalid");
        }
        if (mode === "403") {
          return errorResponse(403, "configuration_access_denied", "No permission");
        }
        if (mode === "502_unavail") {
          return errorResponse(502, "slack_unavailable", "Slack upstream unavailable");
        }
        if (mode === "429") {
          return errorResponse(429, "rate_limited", "Rate limited", {
            retry_after: 12,
          });
        }
        if (mode === "504") {
          return errorResponse(504, "slack_create_timeout", "Timeout");
        }
        return errorResponse(
          502,
          "slack_app_created_connect_failed",
          "Connect failed",
          {
            app_id: "A05CREATED9",
          }
        );
      }
      if (url.endsWith("/projects/prj_1/connections/slack") && method === "POST") {
        saved502 = true;
        return jsonResponse({ notice: "Saved" }, 201);
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        botCheckCalls += 1;
        return jsonResponse(makeChecksPayload());
      }
      return errorResponse(404, "not_found", "Not found");
    });

    try {
      renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

      await user.click(await screen.findByRole("button", { name: "继续" }));
      const tokenInput = await screen.findByLabelText("粘贴 Slack 生成的码");
      await user.type(tokenInput, "xoxe.xoxp-1-test");

      // 422 invalid_configuration_token
      await user.click(screen.getByRole("button", { name: "立即创建" }));
      await screen.findByText(/12 小时就过期/);

      // 422 invalid_manifest -> dedicated manifest message, NOT token expired
      mode = "422_manifest";
      await user.click(screen.getByRole("button", { name: "立即创建" }));
      await screen.findByText(/应用配置模板校验未通过/);
      expect(screen.queryByText(/12 小时就过期/)).toBeNull();
      expect(
        screen.getByRole("button", { name: "公司不允许粘贴？改用手动填 4 个密钥" })
      ).toBeEnabled();

      // 403 configuration_access_denied (stays in S1b, manual link visible, NOT adminForbidden)
      mode = "403";
      await user.click(screen.getByRole("button", { name: "立即创建" }));
      await screen.findByText(/这个账号不能在该工作区建应用/);

      // 502 slack_unavailable -> MUST stay in S1b with retryable error (never switch to S2b)
      mode = "502_unavail";
      await user.click(screen.getByRole("button", { name: "立即创建" }));
      await screen.findByText("没建成，请稍后再试。");
      expect(screen.queryByLabelText(/Client Secret/)).toBeNull();
      expect(screen.getByRole("button", { name: "立即创建" })).toBeEnabled();

      // 429 rate_limited -> real countdown hides/disables submit and shows wait alert
      mode = "429";
      await user.click(screen.getByRole("button", { name: "立即创建" }));
      await screen.findByText("Slack 让稍等一下，12 秒后可以再试。");
      expect(screen.queryByRole("button", { name: "立即创建" })).toBeNull();

      // Re-render fresh for 504 -> 502 slack_app_created_connect_failed -> S2b locked app_id
      cleanup();
      mode = "504";
      renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");
      await user.click(await screen.findByRole("button", { name: "继续" }));
      const tokenInput2 = await screen.findByLabelText("粘贴 Slack 生成的码");
      await user.type(tokenInput2, "xoxe.xoxp-1-test2");
      await user.click(screen.getByRole("button", { name: "立即创建" }));

      await screen.findByText(/Slack 没及时回应/);
      expect(
        screen.getByRole("link", { name: /打开 api\.slack\.com\/apps/ })
      ).toBeInTheDocument();

      mode = "502_created";
      await user.click(screen.getByRole("button", { name: "没有，再试一次" }));
      await screen.findByRole("heading", { name: "应用已建好，还差 3 个密钥" });
      const appIdInput = screen.getByLabelText(/App ID/) as HTMLInputElement;
      expect(appIdInput.value).toBe("A05CREATED9");
      expect(appIdInput).toHaveAttribute("readonly");

      // Saving 502 repair when refreshed app_id mismatches -> MUST NOT auto-open OAuth or force bot-checks
      await user.type(screen.getByLabelText(/Client ID/), "7031946258.9184403172655");
      await user.type(
        screen.getByLabelText(/Client Secret/),
        "4e1b7c90d2a85f36c1e70b94a8d3f512"
      );
      await user.type(
        screen.getByLabelText(/Signing Secret/),
        "b86f02d7e95a413c8d0f7a21c4e69b35"
      );
      await user.click(screen.getByRole("button", { name: "保存并安装到 Slack" }));
      await screen.findByRole("heading", { name: "装进工作区" });
      expect(openSpy).not.toHaveBeenCalled();
      expect(botCheckCalls).toBe(0);
    } finally {
      openSpy.mockRestore();
    }
  });

  it("auto-ensures default Swarm, traverses S1 -> S2a -> S2b -> S3, and auto-rechecks once on visibilitychange without re-clicking install", async () => {
    const user = userEvent.setup();
    const openSpy = vi.spyOn(window, "open").mockImplementation(() => null);
    let ensured = false;
    let saved = false;
    let installedNow = false;
    let ensureCalls = 0;
    let getAfterSaveCount = 0;
    let botCheckCalls = 0;
    let createBody: Record<string, unknown> | null = null;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (
        url.endsWith("/orgs/northstar/onboarding/team/ensure-swarm") &&
        method === "POST"
      ) {
        ensureCalls += 1;
        ensured = true;
        return jsonResponse({
          project: { id: "prj_1", name: "Northstar", slug: "northstar" },
          created: true,
        });
      }
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        if (!ensured) {
          return jsonResponse(
            makeOnboarding({
              project: null,
              milestones: {
                ...makeOnboarding().milestones,
                default_swarm_ready: {
                  ready: false,
                  status: "known",
                  project_id: null,
                  salix_group_id: null,
                  router_ready: false,
                  remote_ready: false,
                },
              },
            })
          );
        }
        if (saved && installedNow) getAfterSaveCount += 1;
        return jsonResponse(
          makeOnboarding({
            slack: {
              status: installedNow
                ? "installed"
                : saved
                  ? "pending_install"
                  : "not_connected",
              connected: installedNow,
              installed: installedNow,
              connect_id: saved ? "con_new_1" : null,
              workspace_name: installedNow ? "Northstar" : null,
              install_url: saved
                ? "https://slack.com/oauth/v2/authorize?client_id=7031946258.9184403172655"
                : null,
              manifest_create_url: "https://api.slack.com/apps?new_app=1",
              missing_scopes: [],
              scope_status: installedNow ? "known" : "unknown",
            },
          })
        );
      }
      if (url.endsWith("/projects/prj_1/connections/slack") && method === "POST") {
        createBody = JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>;
        saved = true;
        return jsonResponse({ notice: "Slack app saved." }, 201);
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        botCheckCalls += 1;
        return jsonResponse(makeChecksPayload());
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_new_1",
          truncated: false,
          channels: [],
        });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    try {
      renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

      await screen.findByRole("heading", { name: "给你的 Slack 助手起个名字" });
      expect(ensureCalls).toBe(1);

      // Default name "Comma" -> click "继续" -> S1b -> switch to manual 4 keys
      await user.click(screen.getByRole("button", { name: "继续" }));
      await screen.findByRole("heading", { name: "让 Slack 创建「Comma」" });

      await user.click(
        screen.getByRole("button", { name: "公司不允许粘贴？改用手动填 4 个密钥" })
      );
      await screen.findByRole("heading", { name: "在 Slack 里建应用" });
      expect(screen.queryByLabelText(/Client Secret/)).toBeNull();

      await user.click(screen.getByRole("button", { name: "已经建好了，直接填密钥" }));
      await screen.findByText("应用已建好");

      await user.type(screen.getByLabelText(/App ID/), "A08K2M4QX7T");
      await user.type(screen.getByLabelText(/Client ID/), "7031946258.9184403172655");
      await user.type(
        screen.getByLabelText(/Client Secret/),
        "4e1b7c90d2a85f36c1e70b94a8d3f512"
      );
      await user.type(
        screen.getByLabelText(/Signing Secret/),
        "b86f02d7e95a413c8d0f7a21c4e69b35"
      );

      await user.click(screen.getByRole("button", { name: "保存并安装到 Slack" }));

      await screen.findByRole("heading", { name: "装进工作区" });
      expect(createBody).toMatchObject({
        app_id: "A08K2M4QX7T",
        client_id: "7031946258.9184403172655",
      });
      expect(openSpy).toHaveBeenCalledWith(
        "https://slack.com/oauth/v2/authorize?client_id=7031946258.9184403172655",
        "_blank",
        "noopener,noreferrer"
      );

      // Without clicking install again on S3, dispatch visibilitychange twice -> exactly 1 GET + 1 bot-checks -> enters S4
      installedNow = true;
      act(() => {
        document.dispatchEvent(new Event("visibilitychange"));
        document.dispatchEvent(new Event("visibilitychange"));
      });
      await screen.findByRole("heading", { name: "先选一两个频道" });
      expect(getAfterSaveCount).toBe(1);
      expect(botCheckCalls).toBe(1);
    } finally {
      openSpy.mockRestore();
    }
  });

  it("asks user to choose an org when URL omits ?org= and session has multiple orgs (no silent ensure-swarm)", async () => {
    const user = userEvent.setup();
    const calls: string[] = [];
    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      calls.push(`${init?.method ?? "GET"} ${url}`);
      if (url.endsWith("/session")) {
        return jsonResponse({
          user: { id: "u1", name: "Maya", email: "maya@example.com" },
          orgs: [
            { slug: "alpha", name: "Alpha Co" },
            { slug: "beta", name: "Beta Labs" },
          ],
        });
      }
      if (url.endsWith("/orgs/beta/onboarding/team")) {
        return jsonResponse(
          makeOnboarding({ org: { slug: "beta", name: "Beta Labs", role: "owner" } })
        );
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team", fetchMock, "zh_Hans");

    await screen.findByRole("heading", { name: "选择要开通的组织" });
    expect(calls.some((c) => c.includes("ensure-swarm"))).toBe(false);

    await user.click(screen.getByRole("button", { name: /Beta Labs/ }));
    await screen.findByRole("heading", { name: "给你的 Slack 助手起个名字" });
    expect(window.location.search).toBe("?org=beta");
  });
});

describe("TeamOnboardingPage — S3 cross-day resume & visibilitychange auto-recheck", () => {
  it("lands directly on S3 for pending_install, auto-rechecks on visibilitychange after install click, and sends 1 bot-checks", async () => {
    const user = userEvent.setup();
    let installedNow = false;
    let botCheckCalls = 0;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(
          makeOnboarding({
            slack: {
              status: installedNow ? "installed" : "pending_install",
              connected: installedNow,
              installed: installedNow,
              connect_id: "con_slack_1",
              workspace_name: installedNow ? "Northstar" : null,
              install_url: "https://slack.com/oauth/v2/authorize?client_id=1",
              manifest_create_url: null,
              missing_scopes: [],
              scope_status: installedNow ? "known" : "unknown",
            },
            milestones: {
              ...makeOnboarding().milestones,
              slack_app_configured: {
                ready: true,
                status: installedNow ? "installed" : "pending_install",
                connect_id: "con_slack_1",
                app_id: "A08K2M4QX7T",
              },
            },
          })
        );
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        botCheckCalls += 1;
        return jsonResponse(makeChecksPayload());
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [
            {
              id: "C01ENG",
              name: "eng",
              is_member: false,
              num_members: 18,
              is_ext_shared: false,
            },
          ],
        });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    await screen.findByRole("heading", { name: "装进工作区" });
    expect(screen.getByText("上次建的应用还在，装上就能接着来。")).toBeInTheDocument();

    // Cross-day resume WITHOUT clicking Install: visibilitychange must NOT fire any request
    const callsBeforeIdleVisible = fetchMock.mock.calls.length;
    act(() => {
      document.dispatchEvent(new Event("visibilitychange"));
    });
    expect(fetchMock.mock.calls.length).toBe(callsBeforeIdleVisible);

    // Click Install link, then simulate returning to the tab via visibilitychange (jsdom visibilityState is "visible")
    await user.click(screen.getByRole("link", { name: "安装到 Slack" }));
    installedNow = true;
    act(() => {
      document.dispatchEvent(new Event("visibilitychange"));
    });

    await screen.findByRole("heading", { name: "先选一两个频道" });
    await screen.findByRole("checkbox", { name: "#eng" });
    expect(botCheckCalls).toBe(1);
  });

  it("disables install button on S3 when install_url is missing and shows checkError", async () => {
    const user = userEvent.setup();
    let getCount = 0;
    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        getCount += 1;
        if (getCount > 1) {
          return errorResponse(
            503,
            "backend_unavailable",
            "Salix temporarily unavailable"
          );
        }
        return jsonResponse(
          makeOnboarding({
            slack: {
              status: "pending_install",
              connected: false,
              installed: false,
              connect_id: "con_slack_1",
              workspace_name: null,
              install_url: null,
              manifest_create_url: null,
              missing_scopes: [],
              scope_status: "unknown",
            },
          })
        );
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    const installBtn = await screen.findByRole("button", { name: "安装到 Slack" });
    expect(installBtn).toBeDisabled();
    expect(screen.getByText(/暂未拿到安装链接/)).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "刷新状态" }));
    await screen.findByText(/Salix temporarily unavailable/);
  });
});

describe("TeamOnboardingPage — S4 channel picker, custom menu, external locks & S5 done + keepalive report", () => {
  it("hides search for <=8 channels, discloses 4 gates on status click, switches mode via custom menu, locks ext/unknown, and fires keepalive report on S5", async () => {
    const user = userEvent.setup();
    const joinCalls: Array<{ channel_ids: string[]; enable_triage: boolean }> = [];
    const reportCalls: Array<{
      url: string;
      keepalive: boolean | undefined;
      csrf: string | null;
      body: { connect_id: string; channel_ids: string[] };
    }> = [];
    let failMentionBatchOnce = true;

    const publicChannels: BftSlackPublicChannels = {
      connect_id: "con_slack_1",
      truncated: false,
      channels: [
        {
          id: "C01ENG",
          name: "eng",
          is_member: false,
          num_members: 23,
          is_ext_shared: false,
        },
        {
          id: "C02EXT",
          name: "ext-harbor",
          is_member: false,
          num_members: 11,
          is_ext_shared: true,
        },
        {
          id: "C03UNK",
          name: "partner-unknown",
          is_member: false,
          num_members: 7,
          is_ext_shared: null,
        },
      ],
    };

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(
          installedOnboarding({
            milestones: {
              ...installedOnboarding().milestones,
              tool_or_monoid_connected: {
                ready: false,
                status: "known",
                optional: true,
                oauth_connected: false,
                composio_connected: false,
                monoid_connected: false,
                monoid_bound: true,
              },
            },
          })
        );
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        return jsonResponse(makeChecksPayload());
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse(publicChannels);
      }
      if (url.endsWith("/join-channels") && method === "POST") {
        const body = JSON.parse(String(init?.body ?? "{}")) as {
          channel_ids: string[];
          enable_triage: boolean;
        };
        joinCalls.push(body);
        if (!body.enable_triage && failMentionBatchOnce) {
          failMentionBatchOnce = false;
          return errorResponse(503, "backend_unavailable", "Slack rate limited");
        }
        const res: BftSlackJoinChannels = {
          connect_id: "con_slack_1",
          triage_enabled: body.enable_triage,
          results: body.channel_ids.map((id) => ({
            channel_id: id,
            ok: true,
            name:
              id === "C01ENG" ? "" : id === "C02EXT" ? "ext-harbor" : "partner-unknown",
            is_ext_shared: id === "C02EXT" ? true : id === "C03UNK" ? null : false,
            triage_enabled: false,
            triage_skipped_reason: id === "C01ENG" ? "chat_already_claimed" : null,
            error: null,
          })),
        };
        return jsonResponse(res);
      }
      if (url.endsWith("/slack-onboarding-report") && method === "POST") {
        const headers = new Headers(init?.headers);
        reportCalls.push({
          url,
          keepalive: init?.keepalive,
          csrf: headers.get("x-csrf-token"),
          body: JSON.parse(String(init?.body ?? "{}")) as {
            connect_id: string;
            channel_ids: string[];
          },
        });
        return jsonResponse({ triggered: true });
      }
      if (url.includes("/onboarding/complete") && method === "POST") {
        return jsonResponse({ redirect: "/orgs/northstar", notice: null });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    // Search hidden when <=8 channels
    await screen.findByRole("checkbox", { name: "#eng" });
    expect(screen.queryByPlaceholderText("找公开频道")).toBeNull();

    // Status button discloses 4-gate popover on click
    await user.click(await screen.findByRole("button", { name: "Slack 已连通" }));
    const dialog = await screen.findByRole("dialog", { name: "Slack 连通自检" });
    expect(within(dialog).getByText("Token 有效")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Slack 已连通" }));

    // Select all 3 channels
    await user.click(screen.getByRole("checkbox", { name: "#eng" }));
    await user.click(screen.getByRole("checkbox", { name: "#ext-harbor" }));
    await user.click(screen.getByRole("checkbox", { name: "#partner-unknown" }));

    // #eng has custom mode trigger (NOT <select>), #ext-harbor and #partner-unknown have NO menu button
    const engTrigger = screen.getByRole("button", { name: "#eng 里怎么帮忙" });
    expect(engTrigger).toHaveTextContent("主动帮忙");
    expect(screen.queryByRole("button", { name: "#ext-harbor 里怎么帮忙" })).toBeNull();
    expect(
      screen.queryByRole("button", { name: "#partner-unknown 里怎么帮忙" })
    ).toBeNull();

    // Open custom menu and verify options, keep proactive
    await user.click(engTrigger);
    expect(screen.getByRole("menuitemradio", { name: /主动帮忙看群/ })).toHaveAttribute(
      "aria-checked",
      "true"
    );
    await user.click(screen.getByRole("menuitemradio", { name: /主动帮忙看群/ }));

    // Submit: batch 1 (#eng) succeeds, batch 2 fails -> transitions to S5 with skip reason + retry
    await user.click(screen.getByRole("button", { name: "加入所选频道（3）" }));

    await screen.findByRole("heading", { name: "已进 1 个频道" });
    expect(screen.getByText(/已有其他分诊规则接管/)).toBeInTheDocument();
    expect(screen.getByText(/Slack rate limited/)).toBeInTheDocument();

    // Verify background keepalive report triggered with CSRF and joined channel ID
    expect(reportCalls).toHaveLength(1);
    expect(reportCalls[0]).toEqual({
      url: "/dashboard/api/v1/orgs/northstar/projects/prj_1/slack-onboarding-report",
      keepalive: true,
      csrf: "test-csrf",
      body: { connect_id: "con_slack_1", channel_ids: ["C01ENG"] },
    });

    // Retry failed batch from S5 -> sends ONLY failed mention-only batch and does NOT re-trigger onboarding report
    await user.click(screen.getByRole("button", { name: "重试" }));
    await waitFor(() => {
      expect(joinCalls).toEqual([
        { channel_ids: ["C01ENG"], enable_triage: true },
        { channel_ids: ["C02EXT", "C03UNK"], enable_triage: false },
        { channel_ids: ["C02EXT", "C03UNK"], enable_triage: false },
      ]);
    });
    await screen.findByRole("heading", { name: "已进 3 个频道" });
    expect(reportCalls).toHaveLength(1);

    // S5 shows GitHub row directly (uncollapsed) and Monoid status line in alt
    expect(screen.getByText("GitHub")).toBeInTheDocument();

    // "Add more channels" returns to S4
    await user.click(screen.getByRole("button", { name: "再加几个频道" }));
    await screen.findByRole("heading", { name: "先选一两个频道" });
  });

  it("recovers from S5 partial failure + bot-checks 503 via recheck action before retrying remaining failed channels (report still triggered once)", async () => {
    const user = userEvent.setup();
    const joinCalls: Array<{ channel_ids: string[]; enable_triage: boolean }> = [];
    let reportCount = 0;
    let botCheckAttempt = 0;
    let failMentionOnce = true;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(installedOnboarding());
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        botCheckAttempt += 1;
        if (botCheckAttempt === 2) {
          return errorResponse(503, "backend_unavailable", "Bot check 503");
        }
        return jsonResponse(makeChecksPayload());
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [
            {
              id: "C01ENG",
              name: "eng",
              is_member: false,
              num_members: 23,
              is_ext_shared: false,
            },
            {
              id: "C02EXT",
              name: "ext-harbor",
              is_member: false,
              num_members: 11,
              is_ext_shared: true,
            },
          ],
        });
      }
      if (url.endsWith("/join-channels") && method === "POST") {
        const body = JSON.parse(String(init?.body ?? "{}")) as {
          channel_ids: string[];
          enable_triage: boolean;
        };
        joinCalls.push(body);
        if (!body.enable_triage && failMentionOnce) {
          failMentionOnce = false;
          return errorResponse(503, "backend_unavailable", "Batch 2 failed");
        }
        return jsonResponse({
          connect_id: "con_slack_1",
          triage_enabled: body.enable_triage,
          results: body.channel_ids.map((id) => ({
            channel_id: id,
            ok: true,
            name: id === "C01ENG" ? "eng" : "ext-harbor",
            is_ext_shared: id === "C02EXT",
            triage_enabled: id === "C01ENG",
            triage_skipped_reason: null,
            error: null,
          })),
        });
      }
      if (url.endsWith("/slack-onboarding-report") && method === "POST") {
        reportCount += 1;
        return jsonResponse({ triggered: true });
      }
      if (url.includes("/onboarding/complete") && method === "POST") {
        return jsonResponse({ redirect: "/orgs/northstar", notice: null });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    await user.click(await screen.findByRole("checkbox", { name: "#eng" }));
    await user.click(screen.getByRole("checkbox", { name: "#ext-harbor" }));
    await user.click(screen.getByRole("button", { name: "加入所选频道（2）" }));

    // Batch 1 ok, batch 2 503, post-join bot-checks 503 -> S5 offers actionable "再查一次" (not silent dead Retry)
    await screen.findByRole("heading", { name: "已进 1 个频道" });
    const recheckBtn = await screen.findByRole("button", { name: "再查一次" });
    expect(screen.queryByRole("button", { name: "重试" })).toBeNull();

    // Recheck succeeds -> "重试" unlocks -> sends ONLY C02EXT -> reportCount stays 1
    await user.click(recheckBtn);
    await user.click(await screen.findByRole("button", { name: "重试" }));
    await screen.findByRole("heading", { name: "已进 2 个频道" });
    expect(joinCalls).toEqual([
      { channel_ids: ["C01ENG"], enable_triage: true },
      { channel_ids: ["C02EXT"], enable_triage: false },
      { channel_ids: ["C02EXT"], enable_triage: false },
    ]);
    expect(reportCount).toBe(1);
  });

  it("re-runs bot-checks on manual recheck when pending_install has missing_scopes and first bot-checks returned skipped", async () => {
    const user = userEvent.setup();
    let botCheckCalls = 0;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(
          makeOnboarding({
            slack: {
              status: "pending_install",
              connected: false,
              installed: false,
              connect_id: "con_slack_1",
              workspace_name: "Northstar",
              install_url: "https://slack.com/oauth/v2/authorize?client_id=1",
              manifest_create_url: null,
              missing_scopes: ["reactions:write"],
              scope_status: "known",
            },
            milestones: {
              ...makeOnboarding().milestones,
              slack_app_configured: {
                ready: true,
                status: "installed",
                connect_id: "con_slack_1",
                app_id: "A08K2M4QX7T",
              },
              slack_oauth_installed: {
                ready: false,
                status: "known",
                workspace_name: "Northstar",
                missing_scopes: ["reactions:write"],
                scope_status: "known",
              },
            },
          })
        );
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        botCheckCalls += 1;
        if (botCheckCalls === 1) {
          return jsonResponse(
            makeChecksPayload({
              token_live: { status: "skipped", reason_class: "slack_api_unavailable" },
              scopes: { status: "skipped", reason_class: "slack_api_unavailable" },
              channels_joined: {
                status: "skipped",
                reason_class: "slack_api_unavailable",
                evidence: {},
              },
            })
          );
        }
        return jsonResponse(
          makeChecksPayload({
            scopes: {
              status: "fail",
              reason_class: "missing_scopes",
              evidence: { missing_scopes: ["reactions:write"] },
            },
          })
        );
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    // First auto bot-checks returns token_live=skipped -> lands on Slack API unavailable diagnosis
    await screen.findByRole("heading", { name: "Slack 接口暂时不可用" });
    expect(botCheckCalls).toBe(1);

    // Click "再查一次" -> MUST send 2nd POST /bot-checks (not short-circuited by pure-uninstalled guard) and show reactions:write + reinstall link
    await user.click(screen.getByRole("button", { name: "再查一次" }));
    await screen.findByRole("heading", { name: "还差 1 项权限" });
    expect(botCheckCalls).toBe(2);
    expect(screen.getByText("reactions:write")).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "重新安装" })).toHaveAttribute(
      "href",
      "https://slack.com/oauth/v2/authorize?client_id=1"
    );
  });
});

describe("TeamOnboardingPage — R1-R6 invariants preserved", () => {
  it("never POSTs ensure-swarm or shows S1 when project is null and status is unknown", async () => {
    const calls: string[] = [];
    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      calls.push(`${init?.method ?? "GET"} ${url}`);
      return jsonResponse(
        makeOnboarding({
          project: null,
          can_create_project: true,
          slack: {
            status: "unknown",
            connected: false,
            installed: false,
            connect_id: null,
            workspace_name: null,
            install_url: null,
            manifest_create_url: "https://api.slack.com/apps?new_app=1",
            missing_scopes: [],
            scope_status: "unknown",
          },
          milestones: {
            ...makeOnboarding().milestones,
            default_swarm_ready: {
              ready: false,
              status: "unknown",
              project_id: null,
              salix_group_id: null,
              router_ready: false,
              remote_ready: null,
            },
          },
          next_action: "retry_status_check",
        })
      );
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    await screen.findByRole("heading", { name: "暂时无法确认 Slack 连通状态" });
    expect(calls.some((c) => c.includes("ensure-swarm"))).toBe(false);
    expect(screen.queryByLabelText("Bot 名字")).toBeNull();
    expect(screen.queryByLabelText("粘贴 Slack 生成的码")).toBeNull();
  });

  it("handles real #9572 scopes_unknown payload through recheck to S4 without claiming 9 missing scopes", async () => {
    const user = userEvent.setup();
    const calls: string[] = [];
    let oauthRecovered = false;
    const candidateNine = [
      "app_mentions:read",
      "channels:history",
      "channels:join",
      "channels:read",
      "chat:write",
      "groups:history",
      "groups:read",
      "im:history",
      "im:read",
    ];

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      calls.push(`${method} ${url}`);
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        if (oauthRecovered) return jsonResponse(installedOnboarding());
        return jsonResponse(
          makeOnboarding({
            slack: {
              status: "unknown",
              connected: false,
              installed: false,
              connect_id: "con_slack_1",
              workspace_name: "Northstar",
              install_url: "https://slack.com/oauth/v2/authorize?client_id=1",
              manifest_create_url: "https://api.slack.com/apps?new_app=1",
              missing_scopes: [],
              scope_status: "unknown",
            },
            milestones: {
              ...makeOnboarding().milestones,
              slack_app_configured: {
                ready: true,
                status: "unknown",
                connect_id: "con_slack_1",
                app_id: "A08K2M4QX7T",
              },
              slack_oauth_installed: {
                ready: false,
                status: "unknown",
                workspace_name: "Northstar",
                missing_scopes: [],
                scope_status: "unknown",
              },
            },
            next_action: "retry_status_check",
          })
        );
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        if (oauthRecovered) return jsonResponse(makeChecksPayload());
        return jsonResponse(
          makeChecksPayload({
            scopes: {
              status: "fail",
              reason_class: "scopes_unknown",
              evidence: { missing_scopes: candidateNine },
            },
          })
        );
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [],
        });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    await screen.findByRole("heading", { name: "权限状态暂无法核实" });
    expect(screen.queryByText(/还差 9 项权限/)).toBeNull();
    expect(screen.queryByText("app_mentions:read")).toBeNull();
    expect(calls.some((c) => c.includes("ensure-swarm"))).toBe(false);

    await user.click(await screen.findByRole("button", { name: "再查一次" }));
    await screen.findByRole("button", { name: "再查一次" });
    expect(
      screen.getByRole("heading", { name: "权限状态暂无法核实" })
    ).toBeInTheDocument();

    oauthRecovered = true;
    await user.click(await screen.findByRole("button", { name: "再查一次" }));
    await screen.findByRole("heading", { name: "先选一两个频道" });
  });

  it("blocks channel join while initial bot-checks is pending, latches token_invalid across skipped, and repairs credentials with exact app_id check", async () => {
    const user = userEvent.setup();
    let resolveChecks!: (res: Response) => void;
    const checksPromise = new Promise<Response>((resolve) => {
      resolveChecks = resolve;
    });
    let joinCalls = 0;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(installedOnboarding());
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        return checksPromise;
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [
            {
              id: "C01ENG",
              name: "eng",
              is_member: false,
              num_members: 12,
              is_ext_shared: false,
            },
          ],
        });
      }
      if (url.endsWith("/join-channels") && method === "POST") {
        joinCalls += 1;
        return jsonResponse({
          connect_id: "con_slack_1",
          triage_enabled: true,
          results: [],
        });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    await user.click(await screen.findByRole("checkbox", { name: "#eng" }));
    expect(screen.getByRole("button", { name: "正在自检" })).toBeDisabled();
    expect(joinCalls).toBe(0);

    await act(async () => {
      resolveChecks(jsonResponse(makeChecksPayload()));
    });

    expect(
      await screen.findByRole("button", { name: "加入所选频道（1）" })
    ).toBeEnabled();
  });

  it("latches token_invalid through HTTP 200 skipped until all 3 prereq gates pass", async () => {
    const user = userEvent.setup();
    let attempt = 0;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(installedOnboarding());
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        attempt += 1;
        if (attempt === 1) {
          return jsonResponse(
            makeChecksPayload({
              token_live: { status: "fail", reason_class: "token_invalid" },
            })
          );
        }
        if (attempt === 2) {
          return jsonResponse(
            makeChecksPayload({
              token_live: { status: "skipped", reason_class: "slack_api_unavailable" },
              scopes: { status: "skipped", reason_class: "slack_api_unavailable" },
              channels_joined: {
                status: "skipped",
                reason_class: "slack_api_unavailable",
                evidence: {},
              },
            })
          );
        }
        return jsonResponse(makeChecksPayload());
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [],
        });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    await screen.findByRole("heading", { name: "Slack 不认这个 Token 了" });
    await user.click(screen.getByRole("button", { name: "再查一次" }));
    await screen.findByRole("heading", { name: "Slack 接口暂时不可用" });
    expect(screen.queryByRole("heading", { name: "先选一两个频道" })).toBeNull();

    await user.click(screen.getByRole("button", { name: "再查一次" }));
    await screen.findByRole("heading", { name: "先选一两个频道" });
  });

  it("repairs credentials fail in S2b with locked app_id, draft cleanup, single primary CTA, forced bot-checks, and exact app_id OAuth guard", async () => {
    for (const returnedAppId of ["A08K2M4QX7T", "A09OTHER999", null, "   "] as const) {
      cleanup();
      const user = userEvent.setup();
      const openSpy = vi.spyOn(window, "open").mockImplementation(() => null);
      let saved = false;
      let botCheckCount = 0;

      const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
        const url = typeof input === "string" ? input : input.toString();
        const method = init?.method ?? "GET";
        if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
          return jsonResponse(
            installedOnboarding({
              milestones: {
                ...installedOnboarding().milestones,
                slack_app_configured: {
                  ready: true,
                  status: "installed",
                  connect_id: "con_slack_1",
                  app_id: saved ? returnedAppId : "A08K2M4QX7T",
                },
              },
            })
          );
        }
        if (url.includes("/bot-checks") && method === "POST") {
          botCheckCount += 1;
          if (saved) return jsonResponse(makeChecksPayload());
          return jsonResponse(
            makeChecksPayload({
              credentials: { status: "fail", reason_class: "credentials_incomplete" },
              token_live: { status: "skipped", reason_class: "credentials_incomplete" },
              scopes: { status: "skipped", reason_class: "credentials_incomplete" },
              channels_joined: {
                status: "skipped",
                reason_class: "credentials_incomplete",
                evidence: {},
              },
            })
          );
        }
        if (url.endsWith("/projects/prj_1/connections/slack") && method === "POST") {
          saved = true;
          return jsonResponse({ notice: "Slack app saved." }, 201);
        }
        if (url.includes("/public-channels") && method === "GET") {
          return jsonResponse({
            connect_id: "con_slack_1",
            truncated: false,
            channels: [],
          });
        }
        return errorResponse(404, "not_found", "Not found");
      });

      try {
        const { container } = renderAt(
          "/onboarding/team?org=northstar",
          fetchMock,
          "zh_Hans"
        );
        await user.click(await screen.findByRole("button", { name: "修正应用凭据" }));
        const appIdInput = (await screen.findByLabelText(/App ID/)) as HTMLInputElement;
        expect(appIdInput.value).toBe("A08K2M4QX7T");
        expect(appIdInput).toHaveAttribute("readonly");
        expect(screen.queryByText("打开 Slack 建应用")).toBeNull();
        expect(container.querySelectorAll(".to-pri")).toHaveLength(1);

        await user.type(screen.getByLabelText(/Client ID/), "7031946258.9184403172655");
        await user.type(
          screen.getByLabelText(/Client Secret/),
          "4e1b7c90d2a85f36c1e70b94a8d3f512"
        );
        await user.type(
          screen.getByLabelText(/Signing Secret/),
          "b86f02d7e95a413c8d0f7a21c4e69b35"
        );
        const beforeSaveChecks = botCheckCount;
        await user.click(screen.getByRole("button", { name: "保存并安装到 Slack" }));
        await screen.findByRole("heading", { name: "先选一两个频道" });
        expect(botCheckCount).toBeGreaterThan(beforeSaveChecks);
        if (returnedAppId === "A08K2M4QX7T") {
          expect(openSpy).toHaveBeenCalledTimes(1);
        } else {
          expect(openSpy).not.toHaveBeenCalled();
        }
      } finally {
        openSpy.mockRestore();
      }
    }
  });

  it("isolates same-org connect switch A -> B, drops late A channels, transitions on 403, and isolates org switch", async () => {
    const user = userEvent.setup();
    let activeConnect = "con_a";
    let resolveLateAChannels: ((res: Response) => void) | null = null;
    const joinRequests: Array<{
      url: string;
      body: { channel_ids: string[]; enable_triage: boolean };
    }> = [];

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(
          installedOnboarding({
            slack: {
              ...installedOnboarding().slack,
              connect_id: activeConnect,
            },
          })
        );
      }
      if (url.includes("/bot-checks") && method === "POST") {
        return jsonResponse(makeChecksPayload());
      }
      if (url.includes("/con_a/public-channels") && method === "GET") {
        return new Promise<Response>((resolve) => {
          resolveLateAChannels = resolve;
        });
      }
      if (url.includes("/con_b/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_b",
          truncated: false,
          channels: [
            {
              id: "C_ONLY_B",
              name: "only-in-b",
              is_member: false,
              num_members: 9,
              is_ext_shared: false,
            },
          ],
        });
      }
      if (url.includes("/join-channels") && method === "POST") {
        const body = JSON.parse(String(init?.body ?? "{}")) as {
          channel_ids: string[];
          enable_triage: boolean;
        };
        joinRequests.push({ url, body });
        return jsonResponse({
          connect_id: activeConnect,
          triage_enabled: body.enable_triage,
          results: body.channel_ids.map((id) => ({
            channel_id: id,
            ok: true,
            name: "only-in-b",
            is_ext_shared: false,
            triage_enabled: true,
            triage_skipped_reason: null,
            error: null,
          })),
        });
      }
      if (url.endsWith("/slack-onboarding-report") && method === "POST") {
        return jsonResponse({ triggered: true });
      }
      if (url.includes("/onboarding/complete") && method === "POST") {
        return jsonResponse({ redirect: "/orgs/northstar", notice: null });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    await screen.findByRole("heading", { name: "先选一两个频道" });
    await waitFor(() => {
      expect(resolveLateAChannels).not.toBeNull();
    });

    activeConnect = "con_b";
    // Open status popover and click recheck to switch connect to con_b
    await user.click(await screen.findByRole("button", { name: "Slack 已连通" }));
    await user.click(await screen.findByRole("button", { name: "再查一次" }));
    await screen.findByRole("checkbox", { name: "#only-in-b" });

    await act(async () => {
      resolveLateAChannels!(
        jsonResponse({
          connect_id: "con_a",
          truncated: false,
          channels: [
            {
              id: "C_LATE_A",
              name: "late-from-a",
              is_member: false,
              num_members: 5,
              is_ext_shared: false,
            },
          ],
        })
      );
    });

    expect(screen.queryByRole("checkbox", { name: "#late-from-a" })).toBeNull();

    await user.click(screen.getByRole("checkbox", { name: "#only-in-b" }));
    await user.click(screen.getByRole("button", { name: "加入所选频道（1）" }));

    await waitFor(() => {
      expect(joinRequests).toHaveLength(1);
    });
    expect(joinRequests[0]?.url).toContain("/con_b/join-channels");
    expect(joinRequests[0]?.body).toEqual({
      channel_ids: ["C_ONLY_B"],
      enable_triage: true,
    });
  });

  it("renders read-only notice on real 403 and isolates SPA org switches", async () => {
    let resolveAlpha!: (res: Response) => void;
    const alphaPromise = new Promise<Response>((resolve) => {
      resolveAlpha = resolve;
    });

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input) => {
      const url = typeof input === "string" ? input : input.toString();
      if (url.endsWith("/orgs/alpha/onboarding/team")) return alphaPromise;
      if (url.endsWith("/orgs/beta/onboarding/team")) {
        return jsonResponse(
          installedOnboarding({
            org: { slug: "beta", name: "Beta Org", role: "member" },
            can_create_project: false,
            slack: {
              ...installedOnboarding().slack,
              workspace_name: "Beta HQ",
            },
          })
        );
      }
      if (url.includes("/bot-checks") || url.includes("/public-channels")) {
        return errorResponse(403, "forbidden", "Admin required");
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=alpha", fetchMock, "zh_Hans");

    act(() => {
      navigate("/onboarding/team?org=beta");
    });

    await screen.findByRole("heading", { name: "由组织管理员管理 Slack 连接" });
    expect(screen.getByText(/Beta HQ/)).toBeInTheDocument();

    await act(async () => {
      resolveAlpha(
        jsonResponse(
          makeOnboarding({
            org: { slug: "alpha", name: "Alpha Org", role: "owner" },
          })
        )
      );
    });

    expect(screen.getByText("Beta Org")).toBeInTheDocument();
    expect(screen.queryByText("Alpha Org")).toBeNull();
  });

  it("keeps the 6th channel visible in S5 when triage_skipped_reason is present and triggers onboarding report once", async () => {
    const user = userEvent.setup();
    const sixChannels = [
      {
        id: "C01",
        name: "alpha-ops",
        is_member: false,
        num_members: 20,
        is_ext_shared: false,
      },
      {
        id: "C02",
        name: "beta-eng",
        is_member: false,
        num_members: 18,
        is_ext_shared: false,
      },
      {
        id: "C03",
        name: "gamma-qa",
        is_member: false,
        num_members: 15,
        is_ext_shared: false,
      },
      {
        id: "C04",
        name: "delta-sec",
        is_member: false,
        num_members: 12,
        is_ext_shared: false,
      },
      {
        id: "C05",
        name: "epsilon-ui",
        is_member: false,
        num_members: 11,
        is_ext_shared: false,
      },
      {
        id: "C06",
        name: "zeta-claimed",
        is_member: false,
        num_members: 9,
        is_ext_shared: false,
      },
    ];
    let reportCalls = 0;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(installedOnboarding());
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        return jsonResponse(makeChecksPayload());
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: sixChannels,
        });
      }
      if (url.endsWith("/join-channels") && method === "POST") {
        const body = JSON.parse(String(init?.body ?? "{}")) as {
          channel_ids: string[];
          enable_triage: boolean;
        };
        return jsonResponse({
          connect_id: "con_slack_1",
          triage_enabled: body.enable_triage,
          results: body.channel_ids.map((id) => {
            const ch = sixChannels.find((item) => item.id === id)!;
            const claimed = id === "C06";
            return {
              channel_id: id,
              ok: true,
              name: ch.name,
              is_ext_shared: false,
              triage_enabled: !claimed,
              triage_skipped_reason: claimed ? "chat_already_claimed" : null,
              error: null,
            };
          }),
        });
      }
      if (url.endsWith("/slack-onboarding-report") && method === "POST") {
        reportCalls += 1;
        return jsonResponse({ triggered: true });
      }
      if (url.includes("/onboarding/complete") && method === "POST") {
        return jsonResponse({ redirect: "/orgs/northstar", notice: null });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    for (const ch of sixChannels) {
      await user.click(await screen.findByRole("checkbox", { name: `#${ch.name}` }));
    }
    await user.click(screen.getByRole("button", { name: "加入所选频道（6）" }));

    await screen.findByRole("heading", { name: "已进 6 个频道" });
    const sixthRow = screen.getByText("zeta-claimed").closest("li");
    expect(sixthRow).not.toBeNull();
    expect(sixthRow).toHaveTextContent("zeta-claimed");
    expect(sixthRow).toHaveTextContent("已有其他分诊规则接管");
    expect(sixthRow).toHaveTextContent("仅 @");
    expect(screen.queryByText(/还有 \d+ 个/)).toBeNull();
    await waitFor(() => {
      expect(reportCalls).toBe(1);
    });
  });

  it("fetches effectiveBotName manifest for S2a/S2b (including default Comma), blocks stale fallback while loading, preserves URL into S2b, falls back on error, and ignores late responses after rename", async () => {
    const user = userEvent.setup();
    const manifestRequests: string[] = [];
    const deferredByName = new Map<string, (res: Response) => void>();
    let savedBody: Record<string, unknown> | null = null;
    let saved = false;
    let failNextManifest = false;

    const fallbackUrl =
      "https://api.slack.com/apps?new_app=1&manifest_json=%7B%22name%22%3A%22Comma+-+Alpha%22%7D";

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(
          makeOnboarding({
            project: { id: "prj_1", name: "Alpha", slug: "alpha" },
            slack: {
              status: saved ? "pending_install" : "not_connected",
              connected: false,
              installed: false,
              connect_id: saved ? "con_man_1" : null,
              workspace_name: null,
              install_url: saved
                ? "https://slack.com/oauth/v2/authorize?client_id=7031946258.9184403172655"
                : null,
              manifest_create_url: fallbackUrl,
              missing_scopes: [],
              scope_status: "unknown",
            },
          })
        );
      }
      if (url.includes("/connections/slack/manifest") && method === "GET") {
        const parsedUrl = new URL(url, "https://example.test");
        const requestedName = parsedUrl.searchParams.get("app_name") ?? "";
        manifestRequests.push(requestedName);
        if (failNextManifest) {
          return errorResponse(503, "unavailable", "Manifest service unavailable");
        }
        return new Promise<Response>((resolve) => {
          deferredByName.set(requestedName, resolve);
        });
      }
      if (url.endsWith("/projects/prj_1/connections/slack") && method === "POST") {
        savedBody = JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>;
        saved = true;
        return jsonResponse({ notice: "Saved" }, 201);
      }
      return errorResponse(404, "not_found", "Not found");
    });

    // 1. Default "Comma" requests app_name="Comma" (not fallback "Comma - Alpha")
    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");
    await user.click(await screen.findByRole("button", { name: "继续" }));
    await user.click(
      screen.getByRole("button", { name: "公司不允许粘贴？改用手动填 4 个密钥" })
    );
    await screen.findByRole("heading", { name: "在 Slack 里建应用" });
    expect(manifestRequests).toEqual(["Comma"]);
    // While loading, button is disabled and does NOT expose stale fallback link
    expect(screen.getByRole("button", { name: "打开 Slack 建应用" })).toBeDisabled();
    expect(screen.queryByRole("link", { name: "打开 Slack 建应用" })).toBeNull();

    // 2. Rename to "Northstar" before old "Comma" request resolves -> late "Comma" response MUST be ignored
    await user.click(screen.getByRole("button", { name: "改用粘贴授权码" }));
    await user.click(screen.getByRole("button", { name: "改名" }));
    const nameInput = screen.getByLabelText("Bot 名字");
    await user.clear(nameInput);
    await user.type(nameInput, "Northstar");
    await user.click(screen.getByRole("button", { name: "继续" }));
    await user.click(
      screen.getByRole("button", { name: "公司不允许粘贴？改用手动填 4 个密钥" })
    );
    await screen.findByRole("heading", { name: "在 Slack 里建应用" });
    expect(manifestRequests).toEqual(["Comma", "Northstar"]);
    expect(screen.getByRole("button", { name: "打开 Slack 建应用" })).toBeDisabled();

    // Resolve stale "Comma" response -> ignored, button stays disabled until "Northstar" resolves
    await act(async () => {
      deferredByName.get("Comma")?.(
        jsonResponse({
          manifest: {
            json: "{}",
            create_url: "https://api.slack.com/apps?new_app=1&name=Comma",
            redirect_url: null,
            events_url: null,
            interactions_url: null,
          },
        })
      );
    });
    expect(screen.getByRole("button", { name: "打开 Slack 建应用" })).toBeDisabled();

    // Resolve "Northstar" response -> href carries Northstar
    const northstarUrl = "https://api.slack.com/apps?new_app=1&name=Northstar";
    await act(async () => {
      deferredByName.get("Northstar")?.(
        jsonResponse({
          manifest: {
            json: "{}",
            create_url: northstarUrl,
            redirect_url: null,
            events_url: null,
            interactions_url: null,
          },
        })
      );
    });
    const openLink = await screen.findByRole("link", { name: "打开 Slack 建应用" });
    expect(openLink).toHaveAttribute("href", northstarUrl);

    // 3. Enter S2b -> "再打开一次" keeps Northstar href (no refetch/reset) and save sends app_name="Northstar"
    await user.click(screen.getByRole("button", { name: "已经建好了，直接填密钥" }));
    const reopenLink = await screen.findByRole("link", { name: "再打开一次" });
    expect(reopenLink).toHaveAttribute("href", northstarUrl);
    expect(manifestRequests).toEqual(["Comma", "Northstar"]);

    await user.type(screen.getByLabelText(/App ID/), "A08K2M4QX7T");
    await user.type(screen.getByLabelText(/Client ID/), "7031946258.9184403172655");
    await user.type(
      screen.getByLabelText(/Client Secret/),
      "4e1b7c90d2a85f36c1e70b94a8d3f512"
    );
    await user.type(
      screen.getByLabelText(/Signing Secret/),
      "b86f02d7e95a413c8d0f7a21c4e69b35"
    );
    await user.click(screen.getByRole("button", { name: "保存并安装到 Slack" }));
    await screen.findByRole("heading", { name: "装进工作区" });
    expect(savedBody).toMatchObject({ app_name: "Northstar" });

    // 4. Explicit slackManifest failure smoothly falls back to data.slack.manifest_create_url
    cleanup();
    saved = false;
    failNextManifest = true;
    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");
    await user.click(await screen.findByRole("button", { name: "继续" }));
    await user.click(
      screen.getByRole("button", { name: "公司不允许粘贴？改用手动填 4 个密钥" })
    );
    const fallbackLink = await screen.findByRole("link", { name: "打开 Slack 建应用" });
    expect(fallbackLink).toHaveAttribute("href", fallbackUrl);
  });
});

describe("TeamOnboardingPage — KR-PostDogfood exit completion, Monoid /stillfail link & bot-neutral copy", () => {
  it("calls completeWizard once when handleJoinSelected succeeds, and 0 times when all channels fail", async () => {
    const user = userEvent.setup();
    let completeCalls = 0;
    let joinShouldFail = true;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(installedOnboarding());
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        return jsonResponse(makeChecksPayload());
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [
            {
              id: "C01ENG",
              name: "eng",
              is_member: false,
              num_members: 23,
              is_ext_shared: false,
            },
          ],
        });
      }
      if (url.endsWith("/join-channels") && method === "POST") {
        if (joinShouldFail) {
          return jsonResponse({
            connect_id: "con_slack_1",
            triage_enabled: true,
            results: [
              {
                channel_id: "C01ENG",
                ok: false,
                name: "eng",
                is_ext_shared: false,
                triage_enabled: false,
                triage_skipped_reason: null,
                error: "is_archived",
              },
            ],
          });
        }
        return jsonResponse({
          connect_id: "con_slack_1",
          triage_enabled: true,
          results: [
            {
              channel_id: "C01ENG",
              ok: true,
              name: "eng",
              is_ext_shared: false,
              triage_enabled: true,
              triage_skipped_reason: null,
              error: null,
            },
          ],
        });
      }
      if (url.endsWith("/slack-onboarding-report") && method === "POST") {
        return jsonResponse({ triggered: true });
      }
      if (
        url.endsWith("/dashboard/api/v1/onboarding/complete?org=northstar") &&
        method === "POST"
      ) {
        completeCalls += 1;
        return jsonResponse({ redirect: "/orgs/northstar", notice: null });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    await user.click(await screen.findByRole("checkbox", { name: "#eng" }));
    // Verify custom bot-neutral S4 mode description & private channel note (no hardcoded @Comma)
    await user.click(screen.getByRole("button", { name: "#eng 里怎么帮忙" }));
    expect(screen.getByText("有人 @ 它才回复")).toBeInTheDocument();
    expect(screen.queryByText(/有人 @Comma/)).toBeNull();
    expect(screen.queryByText("/invite @Comma")).toBeNull();
    await user.click(screen.getByRole("menuitemradio", { name: /主动帮忙看群/ }));

    // All channels fail -> okResults.length === 0 -> completeWizard called 0 times
    await user.click(screen.getByRole("button", { name: "加入所选频道（1）" }));
    await screen.findByText(/is_archived/);
    expect(completeCalls).toBe(0);

    // Join succeeds -> okResults.length > 0 -> completeWizard called once
    joinShouldFail = false;
    await user.click(screen.getByRole("button", { name: "加入所选频道（1）" }));
    await screen.findByRole("heading", { name: "已进 1 个频道" });
    await waitFor(() => {
      expect(completeCalls).toBe(1);
    });
  });

  it("shows retryable error in S5 when completeWizard fails on join, clears on retry without re-triggering onboarding report", async () => {
    const user = userEvent.setup();
    let completeCalls = 0;
    let reportCalls = 0;
    let failCompleteOnce = true;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(installedOnboarding());
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        return jsonResponse(makeChecksPayload());
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [
            {
              id: "C01ENG",
              name: "eng",
              is_member: false,
              num_members: 23,
              is_ext_shared: false,
            },
          ],
        });
      }
      if (url.endsWith("/join-channels") && method === "POST") {
        return jsonResponse({
          connect_id: "con_slack_1",
          triage_enabled: true,
          results: [
            {
              channel_id: "C01ENG",
              ok: true,
              name: "eng",
              is_ext_shared: false,
              triage_enabled: true,
              triage_skipped_reason: null,
              error: null,
            },
          ],
        });
      }
      if (url.endsWith("/slack-onboarding-report") && method === "POST") {
        reportCalls += 1;
        return jsonResponse({ triggered: true });
      }
      if (
        url.endsWith("/dashboard/api/v1/onboarding/complete?org=northstar") &&
        method === "POST"
      ) {
        completeCalls += 1;
        if (failCompleteOnce) {
          failCompleteOnce = false;
          return errorResponse(503, "backend_unavailable", "Wizard completion 503");
        }
        return jsonResponse({ redirect: "/orgs/northstar", notice: null });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "zh_Hans");

    await user.click(await screen.findByRole("checkbox", { name: "#eng" }));
    await user.click(screen.getByRole("button", { name: "加入所选频道（1）" }));

    await screen.findByRole("heading", { name: "已进 1 个频道" });
    await screen.findByText("Wizard completion 503");
    expect(completeCalls).toBe(1);
    expect(reportCalls).toBe(1);

    // Retry completeWizard only -> clears error, does NOT re-trigger report
    await user.click(screen.getByRole("button", { name: "重试" }));
    await waitFor(() => {
      expect(screen.queryByText("Wizard completion 503")).toBeNull();
    });
    expect(completeCalls).toBe(2);
    expect(reportCalls).toBe(1);
  });

  it("does not call completeWizard when rendering S5 for returning users (gateJoinedCount >= 1), and gates S5 /stillfail link click on completeWizard", async () => {
    const user = userEvent.setup();
    let completeCalls = 0;
    let failCompleteOnce = true;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(installedOnboarding());
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        return jsonResponse(
          makeChecksPayload({
            channels_joined: {
              status: "ok",
              reason_class: "channels_joined",
              evidence: { channels_joined: 2, truncated: false },
            },
          })
        );
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [
            {
              id: "C01ENG",
              name: "eng",
              is_member: true,
              num_members: 23,
              is_ext_shared: false,
            },
            {
              id: "C02OPS",
              name: "ops",
              is_member: true,
              num_members: 14,
              is_ext_shared: false,
            },
          ],
        });
      }
      if (url.endsWith("/stillfail") && method === "GET") {
        return jsonResponse({
          project: { id: "prj_1", name: "Northstar", role: "admin" },
          days: 30,
          stations: [],
          tasks: [],
          usage: [],
          takeover: {
            enabled: false,
            device_id: null,
            ready: false,
            station_ready: false,
          },
        });
      }
      if (
        url.endsWith("/dashboard/api/v1/onboarding/complete?org=northstar") &&
        method === "POST"
      ) {
        completeCalls += 1;
        if (failCompleteOnce) {
          failCompleteOnce = false;
          return errorResponse(503, "backend_unavailable", "Complete failed");
        }
        return jsonResponse({ redirect: "/orgs/northstar", notice: null });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", fetchMock, "en");

    // Returning user lands directly on S5 with bot-neutral English heading; 0 completeWizard calls on render
    await screen.findByRole("heading", { name: "Joined 2 channels" });
    expect(completeCalls).toBe(0);

    // S5 shows in-place Monoid connect controls in alt and direct GitHub link
    expect(await screen.findByRole("button", { name: "Connect it" })).toBeVisible();
    const githubLink = screen.getByRole("link", { name: "Connect GitHub" });
    expect(githubLink).toHaveAttribute(
      "href",
      "/orgs/northstar/projects/prj_1/plugins"
    );

    // Clicking GitHub link when completeWizard fails -> stays on S5, shows error, does NOT navigate
    await user.click(githubLink);
    await screen.findByText("Complete failed");
    expect(completeCalls).toBe(1);
    expect(window.location.pathname).toBe("/onboarding/team");

    // Clicking GitHub link again when completeWizard succeeds -> navigates to /plugins
    await user.click(githubLink);
    await waitFor(() => {
      expect(window.location.pathname).toBe("/orgs/northstar/projects/prj_1/plugins");
    });
    expect(completeCalls).toBe(2);
  });

  it("ignores stale in-flight completeWizard response after switching org", async () => {
    const user = userEvent.setup();
    let resolveAlphaComplete!: (res: Response) => void;
    const alphaCompletePromise = new Promise<Response>((resolve) => {
      resolveAlphaComplete = resolve;
    });
    const completedOrgs: string[] = [];

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/alpha/onboarding/team") && method === "GET") {
        return jsonResponse(
          installedOnboarding({
            org: { slug: "alpha", name: "Alpha", role: "owner" },
          })
        );
      }
      if (url.endsWith("/orgs/beta/onboarding/team") && method === "GET") {
        return jsonResponse(
          installedOnboarding({
            org: { slug: "beta", name: "Beta", role: "owner" },
            project: { id: "prj_2", name: "Beta", slug: "beta" },
          })
        );
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        return jsonResponse(
          makeChecksPayload({
            channels_joined: {
              status: "ok",
              reason_class: "channels_joined",
              evidence: { channels_joined: 1, truncated: false },
            },
          })
        );
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [
            {
              id: "C01ENG",
              name: "eng",
              is_member: true,
              num_members: 10,
              is_ext_shared: false,
            },
          ],
        });
      }
      if (url.endsWith("/stillfail") && method === "GET") {
        const isBeta = url.includes("/orgs/beta/");
        return jsonResponse({
          project: {
            id: isBeta ? "prj_2" : "prj_1",
            name: isBeta ? "Beta" : "Alpha",
            role: "admin",
          },
          days: 30,
          stations: [],
          tasks: [],
          usage: [],
          takeover: null,
        });
      }
      if (url.includes("/onboarding/complete?org=alpha") && method === "POST") {
        completedOrgs.push("alpha");
        return alphaCompletePromise;
      }
      if (url.includes("/onboarding/complete?org=beta") && method === "POST") {
        completedOrgs.push("beta");
        return jsonResponse({ redirect: "/orgs/beta", notice: null });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=alpha", fetchMock, "en");
    await screen.findByRole("heading", { name: "Joined 1 channel" });
    await user.click(await screen.findByRole("link", { name: "Connect GitHub" }));
    expect(completedOrgs).toEqual(["alpha"]);

    // Switch org while alpha's completeWizard is still in-flight
    act(() => {
      navigate("/onboarding/team?org=beta");
    });
    await screen.findByText("Beta");
    await screen.findByRole("heading", { name: "Joined 1 channel" });

    // Late alpha resolution must NOT navigate to alpha's /plugins or pollute beta's state
    await act(async () => {
      resolveAlphaComplete(jsonResponse({ redirect: "/orgs/alpha", notice: null }));
    });
    expect(window.location.pathname).toBe("/onboarding/team");
    expect(window.location.search).toBe("?org=beta");

    // Clicking GitHub link on beta still calls completeWizard("beta") and navigates to beta's /plugins
    await user.click(await screen.findByRole("link", { name: "Connect GitHub" }));
    await waitFor(() => {
      expect(window.location.pathname).toBe("/orgs/beta/projects/prj_2/plugins");
    });
    expect(completedOrgs).toEqual(["alpha", "beta"]);
  });

  it("cancels pending S5 link navigation when returning to S4, and deduplicates rapid GitHub -> Monoid clicks to only the latest target", async () => {
    const user = userEvent.setup();
    let resolveComplete!: (res: Response) => void;
    let completeCalls = 0;

    const makeFetch = () =>
      vi.fn<typeof globalThis.fetch>(async (input, init) => {
        const url = typeof input === "string" ? input : input.toString();
        const method = init?.method ?? "GET";
        if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
          return jsonResponse(installedOnboarding());
        }
        if (url.endsWith("/bot-checks") && method === "POST") {
          return jsonResponse(
            makeChecksPayload({
              channels_joined: {
                status: "ok",
                reason_class: "channels_joined",
                evidence: { channels_joined: 1, truncated: false },
              },
            })
          );
        }
        if (url.endsWith("/public-channels") && method === "GET") {
          return jsonResponse({
            connect_id: "con_slack_1",
            truncated: false,
            channels: [
              {
                id: "C01ENG",
                name: "eng",
                is_member: true,
                num_members: 10,
                is_ext_shared: false,
              },
            ],
          });
        }
        if (url.endsWith("/stillfail") && method === "GET") {
          return jsonResponse({
            project: { id: "prj_1", name: "Northstar", role: "admin" },
            days: 30,
            stations: [
              {
                id: "dev_1",
                name: "Monoid A",
                workspace_id: "ws_1",
                connected: true,
                connected_at: 1_700_000_000_000,
              },
              {
                id: "dev_2",
                name: "Monoid B",
                workspace_id: "ws_2",
                connected: false,
                connected_at: 1_700_000_000_000,
              },
            ],
            tasks: [],
            usage: [],
            takeover: null,
          });
        }
        if (
          url.endsWith("/dashboard/api/v1/onboarding/complete?org=northstar") &&
          method === "POST"
        ) {
          completeCalls += 1;
          return new Promise<Response>((resolve) => {
            resolveComplete = resolve;
          });
        }
        return errorResponse(404, "not_found", "Not found");
      });

    // Case 1: click Monoid Manage link in S5 -> immediately click "Add more channels" -> resolve completeWizard -> stays on S4 with 0 navigations
    const pushStateSpy = vi.spyOn(window.history, "pushState");
    try {
      renderAt("/onboarding/team?org=northstar", makeFetch(), "en");
      await screen.findByRole("heading", { name: "Joined 1 channel" });
      await user.click(await screen.findByRole("link", { name: "Manage" }));
      expect(completeCalls).toBe(1);

      await user.click(screen.getByRole("button", { name: "Add more channels" }));
      await screen.findByRole("heading", {
        name: "Pick one or two channels",
      });

      await act(async () => {
        resolveComplete(jsonResponse({ redirect: "/orgs/northstar", notice: null }));
      });
      expect(window.location.pathname).toBe("/onboarding/team");
      expect(pushStateSpy).not.toHaveBeenCalled();
      expect(
        screen.getByRole("heading", { name: "Pick one or two channels" })
      ).toBeInTheDocument();

      // Case 2: rapid GitHub -> Monoid Manage clicks while completeWizard is in-flight -> 1 POST total, only navigates to /stillfail (1 history entry)
      cleanup();
      completeCalls = 0;
      pushStateSpy.mockClear();
      renderAt("/onboarding/team?org=northstar", makeFetch(), "en");
      await screen.findByRole("heading", { name: "Joined 1 channel" });

      await user.click(screen.getByRole("link", { name: "Connect GitHub" }));
      await user.click(await screen.findByRole("link", { name: "Manage" }));
      expect(completeCalls).toBe(1);

      await act(async () => {
        resolveComplete(jsonResponse({ redirect: "/orgs/northstar", notice: null }));
      });
      await waitFor(() => {
        expect(window.location.pathname).toBe(
          "/orgs/northstar/projects/prj_1/stillfail"
        );
      });
      expect(pushStateSpy).toHaveBeenCalledTimes(1);
      expect(pushStateSpy).toHaveBeenCalledWith(
        null,
        "",
        "/orgs/northstar/projects/prj_1/stillfail"
      );
    } finally {
      pushStateSpy.mockRestore();
    }
  });

  it("gates Cmd/Ctrl+click on S5 tool links with popup lifecycle when uncompleted, and preserves native behavior once completed", async () => {
    const user = userEvent.setup();
    let completeCalls = 0;
    let failCompleteOnce = true;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(installedOnboarding());
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        return jsonResponse(
          makeChecksPayload({
            channels_joined: {
              status: "ok",
              reason_class: "channels_joined",
              evidence: { channels_joined: 1, truncated: false },
            },
          })
        );
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [
            {
              id: "C01ENG",
              name: "eng",
              is_member: true,
              num_members: 10,
              is_ext_shared: false,
            },
          ],
        });
      }
      if (url.endsWith("/stillfail") && method === "GET") {
        return jsonResponse({
          project: { id: "prj_1", name: "Northstar", role: "admin" },
          days: 30,
          stations: [],
          tasks: [],
          usage: [],
          takeover: {
            enabled: false,
            device_id: null,
            ready: false,
            station_ready: false,
          },
        });
      }
      if (
        url.endsWith("/dashboard/api/v1/onboarding/complete?org=northstar") &&
        method === "POST"
      ) {
        completeCalls += 1;
        if (failCompleteOnce) {
          failCompleteOnce = false;
          return errorResponse(503, "backend_unavailable", "Popup gate 503");
        }
        return jsonResponse({ redirect: "/orgs/northstar", notice: null });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    const popups: Array<{
      opener: unknown;
      closed: boolean;
      close: ReturnType<typeof vi.fn>;
      location: { assign: ReturnType<typeof vi.fn> };
    }> = [];
    const openSpy = vi.spyOn(window, "open").mockImplementation(() => {
      const popup = {
        opener: window,
        closed: false,
        close: vi.fn(() => {
          popup.closed = true;
        }),
        location: { assign: vi.fn() },
      };
      popups.push(popup);
      return popup as unknown as Window;
    });

    try {
      renderAt("/onboarding/team?org=northstar", fetchMock, "en");
      await screen.findByRole("heading", { name: "Joined 1 channel" });
      const githubLink = await screen.findByRole("link", {
        name: "Connect GitHub",
      });

      // 1. Uncompleted + Cmd/Ctrl+click + completeWizard 503 -> closes blank popup, stays on S5 with error
      await user.keyboard("{Control>}");
      await user.click(githubLink);
      await user.keyboard("{/Control}");

      await screen.findByText("Popup gate 503");
      expect(completeCalls).toBe(1);
      expect(openSpy).toHaveBeenCalledTimes(1);
      expect(openSpy).toHaveBeenCalledWith("", "_blank");
      expect(popups[0]?.opener).toBeNull();
      expect(popups[0]?.close).toHaveBeenCalledTimes(1);
      expect(popups[0]?.location.assign).not.toHaveBeenCalled();
      expect(window.location.pathname).toBe("/onboarding/team");

      // 2. Uncompleted + Cmd/Ctrl+click + completeWizard succeeds -> redirects popup to /plugins
      await user.keyboard("{Meta>}");
      await user.click(githubLink);
      await user.keyboard("{/Meta}");

      await waitFor(() => {
        expect(popups[1]?.location.assign).toHaveBeenCalledWith(
          "/orgs/northstar/projects/prj_1/plugins"
        );
      });
      expect(completeCalls).toBe(2);
      expect(openSpy).toHaveBeenCalledTimes(2);
      expect(popups[1]?.opener).toBeNull();
      expect(popups[1]?.close).not.toHaveBeenCalled();
      expect(window.location.pathname).toBe("/onboarding/team");

      // 3. Already completed + Cmd/Ctrl+click -> native behavior: does NOT intercept or call window.open
      let prevented = true;
      const onDocumentClick = (ev: Event) => {
        prevented = ev.defaultPrevented;
        ev.preventDefault(); // prevent jsdom navigation error after inspecting defaultPrevented
      };
      document.addEventListener("click", onDocumentClick);
      try {
        await user.keyboard("{Control>}");
        await user.click(githubLink);
        await user.keyboard("{/Control}");
      } finally {
        document.removeEventListener("click", onDocumentClick);
      }

      expect(prevented).toBe(false);
      expect(openSpy).toHaveBeenCalledTimes(2);
      expect(completeCalls).toBe(2);
    } finally {
      openSpy.mockRestore();
    }
  });

  it("does not hijack the original tab when user closes the pending Cmd/Ctrl+click popup before completeWizard resolves", async () => {
    const user = userEvent.setup();
    let resolveComplete!: (res: Response) => void;

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(installedOnboarding());
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        return jsonResponse(
          makeChecksPayload({
            channels_joined: {
              status: "ok",
              reason_class: "channels_joined",
              evidence: { channels_joined: 1, truncated: false },
            },
          })
        );
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [
            {
              id: "C01ENG",
              name: "eng",
              is_member: true,
              num_members: 10,
              is_ext_shared: false,
            },
          ],
        });
      }
      if (url.endsWith("/stillfail") && method === "GET") {
        return jsonResponse({
          project: { id: "prj_1", name: "Northstar", role: "admin" },
          days: 30,
          stations: [],
          tasks: [],
          usage: [],
          takeover: null,
        });
      }
      if (
        url.endsWith("/dashboard/api/v1/onboarding/complete?org=northstar") &&
        method === "POST"
      ) {
        return new Promise<Response>((resolve) => {
          resolveComplete = resolve;
        });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    const popup = {
      opener: window as unknown,
      closed: false,
      close: vi.fn(() => {
        popup.closed = true;
      }),
      location: { assign: vi.fn() },
    };
    const openSpy = vi
      .spyOn(window, "open")
      .mockImplementation(() => popup as unknown as Window);
    const pushStateSpy = vi.spyOn(window.history, "pushState");

    try {
      renderAt("/onboarding/team?org=northstar", fetchMock, "en");
      await screen.findByRole("heading", { name: "Joined 1 channel" });
      const githubLink = await screen.findByRole("link", {
        name: "Connect GitHub",
      });

      await user.keyboard("{Meta>}");
      await user.click(githubLink);
      await user.keyboard("{/Meta}");

      expect(openSpy).toHaveBeenCalledTimes(1);
      expect(popup.opener).toBeNull();

      // User manually closes the new tab before completeWizard finishes
      popup.closed = true;

      await act(async () => {
        resolveComplete(jsonResponse({ redirect: "/orgs/northstar", notice: null }));
      });

      expect(pushStateSpy).not.toHaveBeenCalled();
      expect(window.location.pathname).toBe("/onboarding/team");
      expect(popup.location.assign).not.toHaveBeenCalled();
    } finally {
      openSpy.mockRestore();
      pushStateSpy.mockRestore();
    }
  });
});

describe("TeamOnboardingPage — Track 7 pre-join Monoid status & custom bot name", () => {
  function makeS4Fetch(options: {
    botName?: string | null;
    stillfail?: () => Response;
    onComplete?: () => void;
    joinedCount?: number;
  }) {
    return vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(
          installedOnboarding({
            slack: {
              ...installedOnboarding().slack,
              bot_name: options.botName ?? null,
            },
          })
        );
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        return jsonResponse(
          makeChecksPayload({
            channels_joined: {
              status: (options.joinedCount ?? 0) > 0 ? "ok" : "needs_manual",
              reason_class:
                (options.joinedCount ?? 0) > 0
                  ? "channels_joined"
                  : "no_channels_joined",
              evidence: {
                channels_joined: options.joinedCount ?? 0,
                truncated: false,
              },
            },
          })
        );
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [
            {
              id: "C01ENG",
              name: "eng",
              is_member: (options.joinedCount ?? 0) > 0,
              num_members: 23,
              is_ext_shared: false,
            },
          ],
        });
      }
      if (url.endsWith("/stillfail") && method === "GET") {
        return options.stillfail
          ? options.stillfail()
          : jsonResponse({
              project: { id: "prj_1", name: "Northstar", role: "admin" },
              days: 30,
              stations: [],
              tasks: [],
              usage: [],
              takeover: {
                enabled: false,
                device_id: null,
                ready: false,
                station_ready: false,
              },
            });
      }
      if (url.endsWith("/stillfail/line") && method === "POST") {
        return jsonResponse({
          line: "comma wss://salix.example.test tok_s4_1",
          device_id: "dev_s4_1",
        });
      }
      if (url.includes("/onboarding/complete") && method === "POST") {
        options.onComplete?.();
        return jsonResponse({ redirect: "/orgs/northstar", notice: null });
      }
      return errorResponse(404, "not_found", "Not found");
    });
  }

  it("renders custom bot_name and unnamed fallback without hardcoded Comma, and opens Monoid connect in-place without calling completeWizard", async () => {
    const user = userEvent.setup();
    let completeCalls = 0;
    const popup = {
      closed: false,
      focus: vi.fn(),
      close: vi.fn(),
      postMessage: vi.fn(),
    };
    const openSpy = vi
      .spyOn(window, "open")
      .mockReturnValue(popup as unknown as Window);

    try {
      // 1. Named bot from backend
      renderAt(
        "/onboarding/team?org=northstar",
        makeS4Fetch({
          botName: "Northstar AI",
          onComplete: () => {
            completeCalls += 1;
          },
        }),
        "zh_Hans"
      );
      await screen.findByRole("heading", { name: "先选一两个频道" });
      expect(
        screen.getByText("选好后 Northstar AI 立刻进群，后面都在 Slack 里继续。")
      ).toBeVisible();
      expect(screen.getByText("/invite @Northstar AI")).toBeVisible();

      expect(screen.queryByRole("button", { name: "改用命令" })).toBeNull();
      const connectBtn = await screen.findByRole("button", { name: "连上它" });
      await user.click(connectBtn);
      expect(openSpy).not.toHaveBeenCalled();
      expect(
        await screen.findByDisplayValue("comma wss://salix.example.test tok_s4_1")
      ).toBeVisible();
      expect(window.location.pathname).toBe("/onboarding/team");
      expect(completeCalls).toBe(0);
      cleanup();

      // 2. Unnamed bot (bot_name: null) falls back to unnamed copy (no hardcoded "Comma")
      renderAt("/onboarding/team?org=northstar", makeS4Fetch({ botName: null }), "en");
      await screen.findByRole("heading", { name: "Pick one or two channels" });
      expect(
        screen.getByText(
          "Your bot joins right away. Everything after this happens in Slack."
        )
      ).toBeVisible();
      expect(screen.getByText("/invite")).toBeVisible();
      expect(screen.getByText(/and choose your bot/)).toBeVisible();
    } finally {
      openSpy.mockRestore();
    }
  });

  it("maps every Monoid cardState, takingOver danger styling, unreadable fallback, non-admin hiding, and visibilitychange silent refresh", async () => {
    let stillfailCalls = 0;
    let payload: Record<string, unknown> = {
      project: { id: "prj_1", name: "Northstar", role: "admin" },
      days: 30,
      stations: [
        {
          id: "dev_1",
          name: "Monoid Tokyo",
          workspace_id: "ws_1",
          connected: true,
          connected_at: 1_700_000_000_000,
        },
      ],
      tasks: [],
      usage: [],
      takeover: { enabled: false, device_id: null, ready: false, station_ready: true },
    };

    const fetchMock = makeS4Fetch({
      botName: "Northstar AI",
      stillfail: () => {
        stillfailCalls += 1;
        return jsonResponse(payload);
      },
    });

    // online -> "Monoid is connected, but this team isn't running on it yet." + "Turn on" button
    renderAt("/onboarding/team?org=northstar", fetchMock, "en");
    await screen.findByText(
      "Monoid is connected, but this team isn't running on it yet."
    );
    expect(screen.getByRole("button", { name: "Turn on" })).toBeVisible();
    expect(stillfailCalls).toBe(1);

    // visibilitychange to visible triggers silent refresh -> transitions to router
    payload = {
      ...payload,
      takeover: { enabled: true, device_id: "dev_1", ready: true, station_ready: true },
    };
    const visSpy = vi
      .spyOn(document, "visibilityState", "get")
      .mockReturnValue("visible");
    act(() => {
      document.dispatchEvent(new Event("visibilitychange"));
    });
    visSpy.mockRestore();
    await screen.findByText("Running on your Monoid");
    expect(screen.queryByRole("button", { name: "Turn on" })).toBeNull();
    expect(stillfailCalls).toBe(2);
    cleanup();

    // offline + takingOver -> bad tone (red)
    renderAt(
      "/onboarding/team?org=northstar",
      makeS4Fetch({
        stillfail: () =>
          jsonResponse({
            project: { id: "prj_1", name: "Northstar", role: "admin" },
            days: 30,
            stations: [
              {
                id: "dev_1",
                name: "Monoid Tokyo",
                workspace_id: "ws_1",
                connected: false,
                connected_at: 1_700_000_000_000,
              },
            ],
            tasks: [],
            usage: [],
            takeover: {
              enabled: true,
              device_id: "dev_1",
              ready: false,
              station_ready: true,
            },
          }),
      }),
      "en"
    );
    const offlineText = await screen.findByText(
      "Monoid Tokyo is offline. New messages wait until it is back."
    );
    expect(offlineText.closest(".to-run")).toHaveAttribute("data-s", "bad");
    expect(screen.getByRole("button", { name: "Check again" })).toBeVisible();
    cleanup();

    // stations.length > 0 with takeover: null -> unreadable
    renderAt(
      "/onboarding/team?org=northstar",
      makeS4Fetch({
        stillfail: () =>
          jsonResponse({
            project: { id: "prj_1", name: "Northstar", role: "admin" },
            days: 30,
            stations: [
              {
                id: "dev_1",
                name: "Monoid Tokyo",
                workspace_id: "ws_1",
                connected: true,
                connected_at: 1_700_000_000_000,
              },
            ],
            tasks: [],
            usage: [],
            takeover: null,
          }),
      }),
      "en"
    );
    await screen.findByText("Couldn't read Monoid's status");
    expect(screen.getByRole("button", { name: "Try again" })).toBeVisible();
    cleanup();

    // non-admin: none hides row completely; online shows text without action link
    renderAt(
      "/onboarding/team?org=northstar",
      makeS4Fetch({
        stillfail: () =>
          jsonResponse({
            project: { id: "prj_1", name: "Northstar", role: "member" },
            days: 30,
            stations: [],
            tasks: [],
            usage: [],
            takeover: {
              enabled: false,
              device_id: null,
              ready: false,
              station_ready: false,
            },
          }),
      }),
      "en"
    );
    await screen.findByRole("heading", { name: "Pick one or two channels" });
    await waitFor(() => {
      expect(screen.queryByRole("link", { name: /Using Monoid/ })).toBeNull();
    });
    cleanup();

    renderAt(
      "/onboarding/team?org=northstar",
      makeS4Fetch({
        stillfail: () =>
          jsonResponse({
            project: { id: "prj_1", name: "Northstar", role: "member" },
            days: 30,
            stations: [
              {
                id: "dev_1",
                name: "Monoid Tokyo",
                workspace_id: "ws_1",
                connected: true,
                connected_at: 1_700_000_000_000,
              },
            ],
            tasks: [],
            usage: [],
            takeover: {
              enabled: false,
              device_id: null,
              ready: false,
              station_ready: true,
            },
          }),
      }),
      "en"
    );
    await screen.findByText(
      "Monoid is connected, but this team isn't running on it yet. An admin can fix this."
    );
    expect(screen.queryByRole("button", { name: "Turn on" })).toBeNull();
  });

  it("auto-retries fresh group_not_ready (status=unknown, remote_ready=false) up to 4 times with bounded backoff before showing status-unknown", async () => {
    const groupNotReadyPayload = makeOnboarding({
      milestones: {
        ...makeOnboarding().milestones,
        default_swarm_ready: {
          ready: false,
          status: "unknown",
          project_id: "prj_1",
          salix_group_id: "grp_1",
          router_ready: false,
          remote_ready: false,
        },
      },
      blocked_stage: "default_swarm_ready",
      waiting_on: "unknown",
      next_action: "retry_status_check",
    });

    // Case 1: first GET returns group_not_ready, second GET returns known -> smoothly enters S1a without flashing status-unknown
    let calls = 0;
    const recoverFetch = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        calls += 1;
        return jsonResponse(calls === 1 ? groupNotReadyPayload : makeOnboarding());
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", recoverFetch, "en");
    await act(async () => {
      await Promise.resolve();
    });
    expect(calls).toBe(1);
    expect(
      screen.queryByRole("heading", { name: "Slack status is temporarily unavailable" })
    ).toBeNull();

    await act(async () => {
      await vi.advanceTimersByTimeAsync(1000);
      await Promise.resolve();
    });
    expect(calls).toBe(2);
    expect(
      await screen.findByRole("heading", { name: "Name your Slack bot" })
    ).toBeVisible();
    cleanup();

    // Case 2: 5 consecutive group_not_ready responses -> exhausts 4 bounded retries (1000 + 1500 + 2000 + 3000ms), falls back to status-unknown and stops polling
    let stuckCalls = 0;
    const stuckFetch = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        stuckCalls += 1;
        return jsonResponse(groupNotReadyPayload);
      }
      return errorResponse(404, "not_found", "Not found");
    });

    renderAt("/onboarding/team?org=northstar", stuckFetch, "en");
    await act(async () => {
      await Promise.resolve();
    });
    expect(stuckCalls).toBe(1);

    for (const delay of [1000, 1500, 2000, 3000]) {
      expect(
        screen.queryByRole("heading", {
          name: "Slack status is temporarily unavailable",
        })
      ).toBeNull();
      await act(async () => {
        await vi.advanceTimersByTimeAsync(delay);
      });
    }

    expect(stuckCalls).toBe(5);
    expect(
      screen.getByRole("heading", {
        name: "Slack status is temporarily unavailable",
      })
    ).toBeVisible();

    // No further automatic retries after exhaustion
    await act(async () => {
      await vi.advanceTimersByTimeAsync(10_000);
    });
    expect(stuckCalls).toBe(5);

    // Clicking manual retry after exhaustion recovers to S1a
    let manualRecovered = false;
    stuckFetch.mockImplementation(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        manualRecovered = true;
        return jsonResponse(makeOnboarding());
      }
      return errorResponse(404, "not_found", "Not found");
    });
    await act(async () => {
      fireEvent.click(screen.getByRole("button", { name: "Check status again" }));
      await Promise.resolve();
    });
    expect(manualRecovered).toBe(true);
    expect(
      await screen.findByRole("heading", { name: "Name your Slack bot" })
    ).toBeVisible();
  });

  it("handles multiple legacy Monoid stations without promising Turn it on, gates error-state Check link by known admin role, and drops out-of-order stillfail refreshes", async () => {
    const makeMultiS4Fetch = (stillfail: () => Promise<Response> | Response) =>
      vi.fn<typeof globalThis.fetch>(async (input, init) => {
        const url = typeof input === "string" ? input : input.toString();
        const method = init?.method ?? "GET";
        if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
          return jsonResponse(
            makeOnboarding({
              slack: {
                status: "installed",
                connected: true,
                installed: true,
                connect_id: "con_1",
                workspace_name: "Northstar",
                bot_name: "Northstar AI",
                install_url: "https://slack.com/oauth/v2/authorize?client_id=1",
                manifest_create_url: null,
                missing_scopes: [],
                scope_status: "known",
              },
              milestones: {
                ...makeOnboarding().milestones,
                slack_app_configured: {
                  ready: true,
                  status: "installed",
                  connect_id: "con_1",
                  app_id: "A08K2M4QX7T",
                },
                slack_oauth_installed: {
                  ready: true,
                  status: "known",
                  workspace_name: "Northstar",
                  missing_scopes: [],
                  scope_status: "known",
                },
              },
            })
          );
        }
        if (url.includes("/bot-checks") && method === "POST") {
          return jsonResponse({
            recorded: true,
            warning: null,
            checks: {
              ran_at: "2026-12-29T10:00:00Z",
              gates: [
                {
                  gate_id: "credentials",
                  label: "Creds",
                  status: "ok",
                  reason_class: "configured",
                  next_action: null,
                  required: true,
                  evidence: {},
                },
                {
                  gate_id: "token_live",
                  label: "Token",
                  status: "ok",
                  reason_class: "token_valid",
                  next_action: null,
                  required: true,
                  evidence: {},
                },
                {
                  gate_id: "scopes",
                  label: "Scopes",
                  status: "ok",
                  reason_class: "scopes_complete",
                  next_action: null,
                  required: true,
                  evidence: { missing_scopes: [] },
                },
                {
                  gate_id: "channels_joined",
                  label: "Channels",
                  status: "needs_manual",
                  reason_class: "no_channels_joined",
                  next_action: null,
                  required: true,
                  evidence: { channels_joined: 0, truncated: false },
                },
              ],
            },
          });
        }
        if (url.includes("/public-channels") && method === "GET") {
          return jsonResponse({
            connect_id: "con_1",
            truncated: false,
            channels: [
              {
                id: "C01",
                name: "general",
                is_member: false,
                num_members: 10,
                is_ext_shared: false,
              },
            ],
          });
        }
        if (
          url.endsWith("/orgs/northstar/projects/prj_1/stillfail") &&
          method === "GET"
        ) {
          return stillfail();
        }
        return errorResponse(404, "not_found", "Not found");
      });

    const dev1Offline = {
      id: "dev_1",
      name: "Monoid A",
      workspace_id: "ws_1",
      connected: false,
      connected_at: 1_700_000_000_000,
    };
    const dev2Offline = {
      id: "dev_2",
      name: "Monoid B",
      workspace_id: "ws_2",
      connected: false,
      connected_at: 1_700_000_000_000,
    };
    const dev1Online = { ...dev1Offline, connected: true };

    // 1. Two offline stations (admin) -> monoidMultiple + Manage link, never "Turn it on"
    let multiPayload: Record<string, unknown> = {
      project: { id: "prj_1", name: "Northstar", role: "admin" },
      days: 30,
      stations: [dev1Offline, dev2Offline],
      tasks: [],
      usage: [],
      takeover: { enabled: false, device_id: null, ready: false, station_ready: false },
    };
    renderAt(
      "/onboarding/team?org=northstar",
      makeMultiS4Fetch(() => jsonResponse(multiPayload)),
      "en"
    );
    await screen.findByText("More than one Monoid is connected — keep one");
    expect(screen.queryByRole("link", { name: "Turn it on" })).toBeNull();
    expect(screen.getByRole("link", { name: "Manage" })).toHaveAttribute(
      "href",
      "/orgs/northstar/projects/prj_1/stillfail?from=onboarding"
    );

    // 2. One online + one offline -> still monoidMultiple, never "Turn it on"
    multiPayload = {
      ...multiPayload,
      stations: [dev1Online, dev2Offline],
    };
    const visSpy = vi
      .spyOn(document, "visibilityState", "get")
      .mockReturnValue("visible");
    act(() => {
      document.dispatchEvent(new Event("visibilitychange"));
    });
    await screen.findByText("More than one Monoid is connected — keep one");
    expect(screen.queryByRole("link", { name: "Turn it on" })).toBeNull();

    // 3. Reduced to 1 online station via visibilitychange -> recovers cardState ("online")
    multiPayload = {
      ...multiPayload,
      stations: [dev1Online],
      takeover: { enabled: false, device_id: null, ready: false, station_ready: true },
    };
    act(() => {
      document.dispatchEvent(new Event("visibilitychange"));
    });
    await screen.findByText(
      "Monoid is connected, but this team isn't running on it yet."
    );
    expect(screen.getByRole("button", { name: "Turn on" })).toBeVisible();
    cleanup();

    // 4. Two stations as non-admin -> text only, no Manage link
    renderAt(
      "/onboarding/team?org=northstar",
      makeMultiS4Fetch(() =>
        jsonResponse({
          project: { id: "prj_1", name: "Northstar", role: "member" },
          days: 30,
          stations: [dev1Offline, dev2Offline],
          tasks: [],
          usage: [],
          takeover: {
            enabled: false,
            device_id: null,
            ready: false,
            station_ready: false,
          },
        })
      ),
      "en"
    );
    await screen.findByText("More than one Monoid is connected — keep one");
    expect(screen.queryByRole("link", { name: "Manage" })).toBeNull();
    cleanup();

    // 5. Initial error state (unknown role) -> shows unreadable text without Try again button
    renderAt(
      "/onboarding/team?org=northstar",
      makeMultiS4Fetch(() => errorResponse(500, "internal", "boom")),
      "en"
    );
    await screen.findByText("Couldn't read Monoid's status");
    expect(screen.queryByRole("button", { name: "Try again" })).toBeNull();
    cleanup();

    // 6. Out-of-order stillfail refreshes: older response arriving after newer is dropped
    let resolveFirst: ((res: Response) => void) | null = null;
    let resolveSecond: ((res: Response) => void) | null = null;
    let callIdx = 0;
    renderAt(
      "/onboarding/team?org=northstar",
      makeMultiS4Fetch(() => {
        callIdx += 1;
        if (callIdx === 1) {
          return new Promise<Response>((resolve) => {
            resolveFirst = resolve;
          });
        }
        return new Promise<Response>((resolve) => {
          resolveSecond = resolve;
        });
      }),
      "en"
    );
    await screen.findByRole("heading", { name: "Pick one or two channels" });
    expect(callIdx).toBe(1);

    act(() => {
      document.dispatchEvent(new Event("visibilitychange"));
    });
    expect(callIdx).toBe(2);

    // Newer request resolves first with router state
    await act(async () => {
      resolveSecond?.(
        jsonResponse({
          project: { id: "prj_1", name: "Northstar", role: "admin" },
          days: 30,
          stations: [dev1Online],
          tasks: [],
          usage: [],
          takeover: {
            enabled: true,
            device_id: "dev_1",
            ready: true,
            station_ready: true,
          },
        })
      );
      await Promise.resolve();
    });
    await screen.findByText("Running on your Monoid");

    // Stale first request resolves later with offline state -> must be ignored
    await act(async () => {
      resolveFirst?.(
        jsonResponse({
          project: { id: "prj_1", name: "Northstar", role: "admin" },
          days: 30,
          stations: [dev1Offline],
          tasks: [],
          usage: [],
          takeover: {
            enabled: true,
            device_id: "dev_1",
            ready: false,
            station_ready: true,
          },
        })
      );
      await Promise.resolve();
    });
    expect(screen.getByText("Running on your Monoid")).toBeVisible();
    expect(screen.queryByText(/is offline/)).toBeNull();
    visSpy.mockRestore();
  });

  it("connects Monoid via manual command drawer without opening a popup, auto-enables takeover on connect, and persists S4 picks in sessionStorage", async () => {
    const user = userEvent.setup();
    window.sessionStorage.clear();

    const takeoverCalls: Array<{ enabled: boolean; device_id?: string }> = [];
    let stillfailPayload: Record<string, unknown> = {
      project: { id: "prj_1", name: "Orbit AI", role: "admin" },
      days: 30,
      stations: [],
      tasks: [],
      usage: [],
      takeover: { enabled: false, device_id: null, ready: false, station_ready: false },
    };

    const fetchMock = vi.fn<typeof globalThis.fetch>(async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = (init?.method ?? "GET").toUpperCase();
      if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
        return jsonResponse(
          installedOnboarding({
            slack: {
              ...installedOnboarding().slack,
              bot_name: "Orbit AI",
            },
          })
        );
      }
      if (url.endsWith("/bot-checks") && method === "POST") {
        return jsonResponse(
          makeChecksPayload({
            channels_joined: {
              status: "needs_manual",
              reason_class: "no_channels_joined",
              evidence: { channels_joined: 0, truncated: false },
            },
          })
        );
      }
      if (url.endsWith("/public-channels") && method === "GET") {
        return jsonResponse({
          connect_id: "con_slack_1",
          truncated: false,
          channels: [
            {
              id: "C01ENG",
              name: "eng",
              is_member: false,
              num_members: 23,
              is_ext_shared: false,
            },
          ],
        });
      }
      if (url.endsWith("/stillfail") && method === "GET") {
        return jsonResponse(stillfailPayload);
      }
      if (url.endsWith("/stillfail/line") && method === "POST") {
        return jsonResponse({
          line: "comma wss://salix.example.test tok_cmd_1",
          device_id: "dev_cmd_1",
        });
      }
      if (url.endsWith("/stillfail/takeover") && method === "PUT") {
        const body = JSON.parse(String(init?.body ?? "{}")) as {
          enabled: boolean;
          device_id?: string;
        };
        takeoverCalls.push(body);
        stillfailPayload = {
          ...stillfailPayload,
          takeover: {
            enabled: true,
            device_id: body.device_id ?? "dev_cmd_1",
            ready: true,
            station_ready: true,
          },
        };
        return jsonResponse({
          notice: "Monoid now runs this Agent Swarm as its Router.",
          takeover: {
            enabled: true,
            device_id: body.device_id ?? "dev_cmd_1",
            ready: true,
          },
        });
      }
      return errorResponse(404, "not_found", "Not found");
    });

    const openSpy = vi.spyOn(window, "open").mockReturnValue(null);
    const pollCallbacks: Array<() => void> = [];
    const origSetInterval = window.setInterval.bind(window);
    const intervalSpy = vi.spyOn(window, "setInterval").mockImplementation(((
      cb: TimerHandler,
      ms?: number,
      ...args: unknown[]
    ) => {
      if (ms === 5_000 && typeof cb === "function") {
        pollCallbacks.push(cb as () => void);
        return 0 as unknown as number;
      }
      return origSetInterval(cb, ms, ...args);
    }) as typeof window.setInterval);
    try {
      renderAt("/onboarding/team?org=northstar", fetchMock, "en");
      await screen.findByRole("heading", { name: "Pick one or two channels" });

      // Select a channel in S4 — should be persisted to sessionStorage.
      await user.click(await screen.findByRole("checkbox", { name: "#eng" }));
      expect(
        window.sessionStorage.getItem(
          "bft.teamOnboarding.s4.northstar:prj_1:con_slack_1"
        )
      ).toContain("C01ENG");

      // One-click popup button is hidden: no separate "use a command" link, clicking "Connect it" opens command drawer directly.
      expect(screen.queryByRole("button", { name: "use a command" })).toBeNull();
      await user.click(await screen.findByRole("button", { name: "Connect it" }));
      expect(openSpy).not.toHaveBeenCalled();
      expect(
        await screen.findByDisplayValue("comma wss://salix.example.test tok_cmd_1")
      ).toBeVisible();

      // When the command-owned device connects and becomes ready, takeover auto-enables -> C4 router.
      stillfailPayload = {
        ...stillfailPayload,
        stations: [
          {
            id: "dev_cmd_1",
            name: "Acme · studio-1",
            workspace_id: "ws_1",
            connected: true,
            connected_at: 1_700_000_000_000,
            shared: false,
            workspace: { name: "Acme", station: "studio-1" },
          },
        ],
        takeover: {
          enabled: false,
          device_id: null,
          ready: false,
          station_ready: true,
        },
      };
      await act(async () => {
        for (const cb of pollCallbacks) cb();
        await Promise.resolve();
      });

      await waitFor(() => {
        expect(takeoverCalls).toEqual([{ enabled: true, device_id: "dev_cmd_1" }]);
      });
      expect(
        await screen.findByText("Runs on Monoid: Acme, on studio-1")
      ).toBeVisible();

      // Unmount and remount -> S4 channel pick is restored from sessionStorage.
      cleanup();
      renderAt("/onboarding/team?org=northstar", fetchMock, "en");
      await screen.findByRole("heading", { name: "Pick one or two channels" });
      expect(
        await screen.findByRole("button", { name: "Join selected (1)" })
      ).toBeEnabled();
    } finally {
      intervalSpy.mockRestore();
      openSpy.mockRestore();
      window.sessionStorage.clear();
    }
  });

  it("hides popup retry in C8 waiting, cleans up waiting/in-flight command lines via pending_only DELETE, and preserves C10 unreadable, offline & shared station states", async () => {
    const user = userEvent.setup();

    // resolveMonoidOrigin protocol allowlist
    expect(resolveMonoidOrigin("https://monoid.example.com/path")).toBe(
      "https://monoid.example.com"
    );
    expect(resolveMonoidOrigin("http://localhost/connect")).toBe("http://localhost");
    expect(resolveMonoidOrigin("http://127.0.0.1/connect")).toBe("http://127.0.0.1");
    expect(resolveMonoidOrigin("http://evil.example")).toBe(DEFAULT_MONOID_ORIGIN);
    expect(resolveMonoidOrigin("file:///etc/passwd")).toBe(DEFAULT_MONOID_ORIGIN);
    expect(resolveMonoidOrigin("javascript:alert(1)")).toBe(DEFAULT_MONOID_ORIGIN);

    let deleteUrls: string[] = [];
    let stillfailPayload: Record<string, unknown> = {
      project: { id: "prj_1", name: "Orbit AI", role: "admin" },
      days: 30,
      stations: [
        {
          id: "dev_wait_1",
          name: "Monoid",
          workspace_id: null,
          connected: false,
          connected_at: null,
          shared: false,
        },
      ],
      tasks: [],
      usage: [],
      takeover: { enabled: false, device_id: null, ready: false, station_ready: false },
    };
    let lineHandler: () => Promise<Response> = async () =>
      jsonResponse({
        line: "comma wss://salix.example.test tok_line",
        device_id: "dev_line_1",
      });

    const makeFetch = () =>
      vi.fn<typeof globalThis.fetch>(async (input, init) => {
        const url = typeof input === "string" ? input : input.toString();
        const method = (init?.method ?? "GET").toUpperCase();
        if (url.endsWith("/orgs/northstar/onboarding/team") && method === "GET") {
          return jsonResponse(
            installedOnboarding({
              slack: {
                ...installedOnboarding().slack,
                bot_name: "Orbit AI",
              },
            })
          );
        }
        if (url.endsWith("/bot-checks") && method === "POST") {
          return jsonResponse(
            makeChecksPayload({
              channels_joined: {
                status: "needs_manual",
                reason_class: "no_channels_joined",
                evidence: { channels_joined: 0, truncated: false },
              },
            })
          );
        }
        if (url.endsWith("/public-channels") && method === "GET") {
          return jsonResponse({
            connect_id: "con_slack_1",
            truncated: false,
            channels: [],
          });
        }
        if (url.endsWith("/stillfail") && method === "GET") {
          return jsonResponse(stillfailPayload);
        }
        if (url.endsWith("/stillfail/line") && method === "POST") {
          return lineHandler();
        }
        if (url.includes("/stillfail/stations/") && method === "DELETE") {
          deleteUrls.push(url);
          if (url.includes("dev_wait_1")) {
            stillfailPayload = { ...stillfailPayload, stations: [] };
          }
          return jsonResponse({ notice: "Cancelled." });
        }
        return errorResponse(404, "not_found", "Not found");
      });

    const openSpy = vi.spyOn(window, "open").mockReturnValue(null);
    try {
      // 1. C8 waiting: no "Open the window again" popup button; Cancel sends ONLY 1 DELETE to /pending.
      renderAt("/onboarding/team?org=northstar", makeFetch(), "en");
      await screen.findByText("Monoid isn't connected yet.");
      expect(
        screen.queryByRole("button", { name: "Open the window again" })
      ).toBeNull();
      expect(screen.getByRole("button", { name: "New line" })).toBeVisible();
      await user.click(screen.getByRole("button", { name: "Cancel" }));
      await waitFor(() => {
        expect(deleteUrls).toHaveLength(1);
        expect(deleteUrls[0]).toContain("/stillfail/stations/dev_wait_1/pending");
      });
      expect(openSpy).not.toHaveBeenCalled();
      cleanup();

      // 2. Cancelling an in-flight POST /stillfail/line cleans up its orphan device_id via /pending.
      deleteUrls = [];
      let resolveSlowLine!: (res: Response) => void;
      lineHandler = () =>
        new Promise<Response>((r) => {
          resolveSlowLine = r;
        });
      renderAt("/onboarding/team?org=northstar", makeFetch(), "en");
      await user.click(await screen.findByRole("button", { name: "Connect it" }));
      expect(openSpy).not.toHaveBeenCalled();
      await user.click(await screen.findByRole("button", { name: "Cancel" }));
      await act(async () => {
        resolveSlowLine(
          jsonResponse({
            line: "comma wss://salix.example.test tok_orphan",
            device_id: "dev_orphan_line",
          })
        );
        await Promise.resolve();
      });
      await waitFor(() => {
        expect(deleteUrls).toEqual([
          expect.stringContaining("/stillfail/stations/dev_orphan_line/pending"),
        ]);
      });
      cleanup();

      // 3. stations: [] with takeover: null -> C10 unreadable; non-takeover offline & shared station copy accuracy.
      renderAt(
        "/onboarding/team?org=northstar",
        makeS4Fetch({
          stillfail: () =>
            jsonResponse({
              project: { id: "prj_1", name: "Northstar", role: "admin" },
              days: 30,
              stations: [],
              tasks: [],
              usage: [],
              takeover: null,
            }),
        }),
        "en"
      );
      await screen.findByText("Couldn't read Monoid's status");
      cleanup();

      renderAt(
        "/onboarding/team?org=northstar",
        makeS4Fetch({
          stillfail: () =>
            jsonResponse({
              project: { id: "prj_1", name: "Northstar", role: "admin" },
              days: 30,
              stations: [
                {
                  id: "dev_off",
                  name: "Monoid Tokyo",
                  workspace_id: "ws_1",
                  connected: false,
                  connected_at: 1_700_000_000_000,
                },
              ],
              tasks: [],
              usage: [],
              takeover: {
                enabled: false,
                device_id: null,
                ready: false,
                station_ready: false,
              },
            }),
        }),
        "en"
      );
      expect(await screen.findByText("Monoid Tokyo is offline.")).toBeVisible();
      expect(screen.queryByText(/New messages wait/)).toBeNull();
      cleanup();

      renderAt(
        "/onboarding/team?org=northstar",
        makeS4Fetch({
          stillfail: () =>
            jsonResponse({
              project: { id: "prj_1", name: "Northstar", role: "admin" },
              days: 30,
              stations: [
                {
                  id: "dev_shared",
                  name: "Shared Monoid",
                  workspace_id: "ws_1",
                  connected: true,
                  connected_at: 1_700_000_000_000,
                  shared: true,
                },
              ],
              tasks: [],
              usage: [],
              takeover: {
                enabled: false,
                device_id: null,
                ready: false,
                station_ready: false,
              },
            }),
        }),
        "en"
      );
      expect(
        await screen.findByText(
          "Monoid is connected, but this team isn't running on it yet."
        )
      ).toBeVisible();
      expect(screen.queryByText(/needs a newer Monoid/)).toBeNull();
      expect(screen.queryByRole("button", { name: "Turn on" })).toBeNull();
    } finally {
      openSpy.mockRestore();
    }
  });
});
