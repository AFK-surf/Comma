import type { TeamAdminOverview, TeamAdminValue } from "@comma/core-client";
import { flush } from "@comma/test-utils/fake-clock";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { cleanup, render, screen, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  chooseScope,
  draftOf,
  policyChanges,
  policyProblems,
  togglePaid,
} from "../components/team-settings/teamModelPolicyDraft";
import { jsonResponse, WebSettings } from "./settingsHarness";
import {
  catalogOption,
  modelsValue,
  teamOverview,
  teamWorkspace,
} from "./teamGovernanceFixtures";

beforeEach(() => {
  installNativeBridgeMock({ platform: "web" });
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => jsonResponse({ data: [] }))
  );
});

afterEach(() => {
  vi.unstubAllGlobals();
});

const opus = catalogOption("claude-opus-5", "Claude Opus 5");
const sonnet = catalogOption("claude-sonnet-5", "Claude Sonnet 5");
const gpt = catalogOption("gpt-5.5", "GPT 5.5");

const setting = (id: string) => {
  const row = document.querySelector<HTMLElement>(`[data-setting-id="${id}"]`);
  if (!row) throw new Error(`no setting ${id}`);
  return within(row);
};
const hasSetting = (id: string) =>
  document.querySelector(`[data-setting-id="${id}"]`) !== null;
const sidebar = () => screen.getByRole("complementary", { name: "Settings sections" });

async function openTab(
  overview: TeamAdminOverview,
  tab: "Permissions" | "Usage",
  calls: (name: string, params: unknown) => unknown = () => null
) {
  const subscribed: Record<string, unknown>[] = [];
  const core = createScriptedCore({
    values: (topic) => {
      switch (topic.topic) {
        case "workspace":
          return { status: "ready", selected: true, workspace: teamWorkspace };
        case "workspaces":
          return {
            status: "ready",
            activeWorkspaceId: teamWorkspace.id,
            workspaces: [teamWorkspace],
          };
        case "teamAdmin":
          return {
            status: "ready",
            workspace: teamWorkspace.id,
            overview,
            error: null,
          } satisfies TeamAdminValue;
        case "models":
          return modelsValue();
        case "locationSharing":
          return { enabled: false };
        default:
          return undefined;
      }
    },
    onSubscribe: (topic) => subscribed.push(topic),
    calls: (name, params) =>
      name === "systemFiles.instructions"
        ? { content: "", hash: "h0" }
        : calls(name, params),
  });
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
  render(<WebSettings core={core} />);
  await flush();
  await user.click(within(sidebar()).getByRole("button", { name: tab }));
  await flush();
  return { core, user, subscribed };
}

const ownerPolicy = () =>
  teamOverview("owner", {
    allowedModels: [opus, sonnet],
    defaultRouterModel: sonnet,
    defaultTaskModel: opus,
  });

describe("Settings › Team Workspace › Permissions", () => {
  it("adds a model to the allowed list and saves only the list", async () => {
    const { core, user } = await openTab(ownerPolicy(), "Permissions");
    expect(
      setting("team.permissions.models.scope").getByRole("button", {
        name: "Only chosen models",
      })
    ).toHaveAttribute("aria-pressed", "true");
    expect(hasSetting("team.permissions.models.save")).toBe(false);

    await user.click(screen.getByRole("button", { name: "Add model" }));
    const panel = await screen.findByRole("dialog", { name: "Add model" });
    // The models already allowed are not offered again.
    expect(within(panel).queryByRole("button", { name: "Claude Opus 5" })).toBeNull();
    await user.click(within(panel).getByRole("button", { name: "GPT 5.5" }));
    await flush();
    expect(screen.queryByRole("dialog", { name: "Add model" })).toBeNull();
    expect(
      setting("team.permissions.models.allowed.catalog:gpt-5.5").getByText("GPT 5.5")
    ).toBeVisible();

    await user.click(
      setting("team.permissions.models.save").getByRole("button", { name: "Save" })
    );
    await flush();
    expect(core.sentTo("teamAdmin.updateModels")).toEqual([
      {
        workspace: "ws_team",
        allowedModels: [opus.choice, sonnet.choice, gpt.choice],
      },
    ]);
  });

  it("allows every model with an empty list", async () => {
    const { core, user } = await openTab(ownerPolicy(), "Permissions");
    await user.click(
      setting("team.permissions.models.scope").getByRole("button", {
        name: "All models",
      })
    );
    expect(hasSetting("team.permissions.models.allowed.catalog:claude-opus-5")).toBe(
      false
    );
    await user.click(
      setting("team.permissions.models.save").getByRole("button", { name: "Save" })
    );
    await flush();
    expect(core.sentTo("teamAdmin.updateModels")).toEqual([
      { workspace: "ws_team", allowedModels: [] },
    ]);
  });

  it("holds the save while a default is no longer allowed, until another default is chosen", async () => {
    const { core, user } = await openTab(ownerPolicy(), "Permissions");
    await user.click(screen.getByRole("button", { name: "Actions for Claude Opus 5" }));
    await user.click(await screen.findByRole("menuitem", { name: "Remove" }));
    await flush();
    expect(
      setting("team.permissions.models.task").getByText(
        "Claude Opus 5 is not an allowed model. Choose another default."
      )
    ).toBeVisible();
    const save = setting("team.permissions.models.save").getByRole("button", {
      name: "Save",
    });
    expect(save).toBeDisabled();

    await user.click(screen.getByRole("button", { name: "Default task model" }));
    const panel = await screen.findByRole("dialog", { name: "Default task model" });
    // Only allowed models can be a default.
    expect(within(panel).queryByRole("button", { name: "Claude Opus 5" })).toBeNull();
    await user.click(within(panel).getByRole("button", { name: "Platform default" }));
    await user.keyboard("{Escape}");
    await flush();
    expect(save).toBeEnabled();
    await user.click(save);
    await flush();
    expect(core.sentTo("teamAdmin.updateModels")).toEqual([
      {
        workspace: "ws_team",
        allowedModels: [sonnet.choice],
        defaultTaskModel: null,
      },
    ]);
  });

  it("says why the server refused the policy, and keeps the changes", async () => {
    const { user } = await openTab(ownerPolicy(), "Permissions", (name) => {
      if (name === "teamAdmin.updateModels")
        throw Object.assign(new Error("refused"), {
          code: "default_model_not_allowed",
          status: 422,
        });
      return null;
    });
    await user.click(
      setting("team.permissions.models.scope").getByRole("button", {
        name: "All models",
      })
    );
    await user.click(
      setting("team.permissions.models.save").getByRole("button", { name: "Save" })
    );
    await flush();
    expect(
      setting("team.permissions.models.save").getByText(
        "Each default model must be one of the allowed models."
      )
    ).toBeVisible();
    expect(
      setting("team.permissions.models.scope").getByRole("button", {
        name: "All models",
      })
    ).toHaveAttribute("aria-pressed", "true");
  });

  it("shows a member that owners and admins set the models, with nothing to edit", async () => {
    const { subscribed } = await openTab(teamOverview("member"), "Permissions");
    expect(
      setting("team.permissions.models.hidden").getByText(
        "Owners and admins set which models this workspace can use."
      )
    ).toBeVisible();
    expect(hasSetting("team.permissions.models.scope")).toBe(false);
    expect(screen.queryByRole("button", { name: "Add model" })).toBeNull();
    // A member's page reads no model catalog.
    expect(subscribed.some((topic) => topic.topic === "models")).toBe(false);
    // The viewer's column is marked, and says what their role may do now.
    expect(screen.getByRole("columnheader", { name: "Member (you)" })).toBeVisible();
    const row = screen.getByRole("row", { name: /Set the model policy/ });
    expect(
      within(row)
        .getAllByRole("cell")
        .map((cell) => cell.textContent)
    ).toEqual(["Allowed", "Allowed", "Not allowed"]);
  });
});

describe("the model policy draft", () => {
  const policy = {
    allowed_models: [opus, sonnet],
    default_router_model: sonnet,
    default_task_model: opus,
  };

  it("moves a default with its allowed choice when pay-per-use changes", () => {
    const draft = togglePaid(draftOf(policy), opus, true);
    expect(draft.task?.key).toBe("catalog:claude-opus-5+paid");
    expect(policyProblems(draft)).toEqual({
      emptyList: false,
      router: false,
      task: false,
    });
    expect(policyChanges(policy, draft)).toEqual({
      allowedModels: [
        { kind: "catalog", model: "claude-opus-5", allow_paid: true },
        sonnet.choice,
      ],
      defaultTaskModel: { kind: "catalog", model: "claude-opus-5", allow_paid: true },
    });
  });

  it("starts a new list with the defaults, so they stay allowed", () => {
    const open = {
      allowed_models: [],
      default_router_model: null,
      default_task_model: gpt,
    };
    const draft = chooseScope(draftOf(open), false);
    expect(draft.allowed).toEqual([gpt]);
    expect(policyChanges(open, draft)).toEqual({ allowedModels: [gpt.choice] });
  });
});

const pool = (
  status: "active" | "exhausted" | "not_provisioned" | "no_active_window"
) => ({
  status,
  period_start: status === "not_provisioned" ? null : "2026-12-01T00:00:00Z",
  period_end: status === "not_provisioned" ? null : "2027-01-01T00:00:00Z",
  granted_credits: 500_000_000,
  used_credits: status === "exhausted" ? 500_000_000 : 120_000_000,
  remaining_credits: status === "exhausted" ? 0 : 380_000_000,
  default_member_cap_credits: 50_000_000,
});

describe("Settings › Team Workspace › Usage", () => {
  it("shows an owner the pool with its amounts in each of its states", async () => {
    await openTab(teamOverview("owner"), "Usage");
    expect(setting("team.usage.pool.used").getByText("$120 of $500")).toBeVisible();
    expect(
      setting("team.usage.pool.used").getByText("$380 left · 24% used")
    ).toBeVisible();
    expect(setting("team.usage.pool.default-cap").getByText("$50")).toBeVisible();
    expect(setting("team.usage.me.available").getByText("$37.50")).toBeVisible();
    expect(
      setting("team.usage.me.cap").getByText("Organization default")
    ).toBeVisible();
    for (const [status, label] of [
      ["exhausted", "Used up"],
      ["not_provisioned", "Not set up"],
      ["no_active_window", "No active period"],
    ] as const) {
      cleanup();
      await openTab(teamOverview("owner", { usage: { pool: pool(status) } }), "Usage");
      expect(setting("team.usage.pool.status").getByText(label)).toBeVisible();
    }
  });

  it("tells an empty company pool apart from the viewer's own limit", async () => {
    await openTab(
      teamOverview("admin", {
        usage: { exhaustion_state: "team_pool_exhausted", pool: pool("exhausted") },
      }),
      "Usage"
    );
    expect(
      setting("team.usage.alert.pool").getByText("The company pool is used up")
    ).toBeVisible();
    expect(
      setting("team.usage.alert.pool").getByRole("button", { name: "Add credits" })
    ).toBeVisible();
    expect(hasSetting("team.usage.alert.member")).toBe(false);

    cleanup();
    await openTab(
      teamOverview("member", {
        usage: {
          exhaustion_state: "member_cap_exhausted",
          me: {
            status: "active",
            cap_credits: 50_000_000,
            cap_is_custom: true,
            monthly_used_credits: 50_000_000,
            remaining_credits: 0,
            effective_remaining_credits: 0,
          },
        },
      }),
      "Usage"
    );
    expect(
      setting("team.usage.alert.member").getByText("You reached your monthly limit")
    ).toBeVisible();
    expect(hasSetting("team.usage.alert.pool")).toBe(false);
    expect(
      setting("team.usage.me.cap").getByText("Set for you by an admin")
    ).toBeVisible();
    // A member sees the pool's state, not its amounts.
    expect(hasSetting("team.usage.pool.used")).toBe(false);
    expect(screen.getByText("Owners and admins see the amounts.")).toBeVisible();
  });

  it("offers a small team's owner the managed plan", async () => {
    await openTab(
      teamOverview("owner", {
        usage: {
          billing_tier: "self_serve",
          upgrade_placeholder: true,
          pool: { status: "not_provisioned", period_start: null, period_end: null },
        },
      }),
      "Usage"
    );
    expect(setting("team.usage.plan.tier").getByText("Small team")).toBeVisible();
    expect(
      setting("team.usage.plan.tier").getByText(
        "Starts at $0 and your team sets it up itself."
      )
    ).toBeVisible();
    expect(
      setting("team.usage.plan.upgrade").getByRole("button", { name: "Upgrade" })
    ).toBeVisible();
  });
});
