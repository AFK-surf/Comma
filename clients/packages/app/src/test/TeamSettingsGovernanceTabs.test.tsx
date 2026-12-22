import { useState } from "react";
import type { TeamAdminOverview, TeamAdminValue } from "@comma/core-client";
import { flush } from "@comma/test-utils/fake-clock";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { render, screen, within } from "@comma/test-utils/render";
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
import { teamCategoryIds } from "../components/team-settings/teamSettingsPrimitives";
import { useTeamWorkspaceSettingsGroup } from "../components/team-settings/useTeamWorkspaceSettings";
import { SettingsGroups } from "./settingsHarness";
import {
  catalogOption,
  modelsValue,
  teamOverview,
  teamWorkspace,
} from "./teamGovernanceFixtures";

beforeEach(() => {
  installNativeBridgeMock({ platform: "web" });
});

afterEach(() => {
  localStorage.clear();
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
const saveButton = () => screen.getByRole("button", { name: "Save" });

function TeamGovernanceHarness() {
  const [activeCategoryId, setActiveCategoryId] = useState<string>(
    teamCategoryIds.general
  );
  const group = useTeamWorkspaceSettingsGroup({
    activeCategoryId,
    openCategory: setActiveCategoryId,
  });
  return (
    <SettingsGroups
      activeCategoryId={activeCategoryId}
      groups={group ? [group] : []}
      onActiveCategoryChange={setActiveCategoryId}
    />
  );
}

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
    calls,
  });
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
  render(core.wrap(<TeamGovernanceHarness />));
  await flush();
  const orgGroup = within(sidebar()).getByText("Organization (Acme)").parentElement;
  expect(orgGroup).not.toBeNull();
  await user.click(within(orgGroup as HTMLElement).getByRole("button", { name: tab }));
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
    // Nothing to save yet: no Save on the page.
    expect(screen.queryByRole("button", { name: "Save" })).toBeNull();
    // Each allowed model is a row of its own, marked only when pay-per-use is allowed.
    expect(
      setting("team.permissions.models.allowed.catalog:claude-opus-5").queryByText(
        "Pay-per-use"
      )
    ).toBeNull();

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

    await user.click(saveButton());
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
    // With every model allowed there is nothing to add.
    expect(screen.queryByRole("button", { name: "Add model" })).toBeNull();
    await user.click(saveButton());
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
    const save = saveButton();
    expect(save).toBeDisabled();

    await user.click(screen.getByRole("button", { name: "Default task model" }));
    const panel = await screen.findByRole("dialog", { name: "Default task model" });
    // Only allowed models can be a default.
    expect(within(panel).queryByRole("button", { name: "Claude Opus 5" })).toBeNull();
    await user.click(within(panel).getByRole("button", { name: "Comma built-in" }));
    await flush();
    // A default has no effort to choose, so the panel closes on the pick.
    expect(screen.queryByRole("dialog", { name: "Default task model" })).toBeNull();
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
    await user.click(saveButton());
    await flush();
    expect(
      setting("team.permissions.models.scope").getByText(
        "Each default model must be one of the allowed models."
      )
    ).toBeVisible();
    // The changes stay, and so does Save to try again.
    expect(saveButton()).toBeEnabled();
    expect(
      setting("team.permissions.models.scope").getByRole("button", {
        name: "All models",
      })
    ).toHaveAttribute("aria-pressed", "true");
  });

  it("shows the only owner they cannot leave, marks pay-per-use models, and says why an empty list can't be saved", async () => {
    const { user } = await openTab(
      teamOverview("owner", {
        allowedModels: [catalogOption("gpt-5.5", "GPT 5.5", { allowPaid: true })],
      }),
      "Permissions"
    );
    // The only owner's own column reads what the server allows now; the note says why.
    const leave = screen.getByRole("row", { name: /Leave the organization/ });
    expect(
      within(leave)
        .getAllByRole("cell")
        .map((cell) => cell.textContent)
    ).toEqual(["Not allowed", "Allowed", "Allowed"]);
    expect(
      screen.getByText(
        "You're the only owner. Make another member an owner before you leave."
      )
    ).toBeVisible();

    const paid = setting("team.permissions.models.allowed.catalog:gpt-5.5+paid");
    expect(paid.getByText("Pay-per-use")).toBeVisible();
    await user.click(paid.getByRole("button", { name: "Actions for GPT 5.5" }));
    await user.click(await screen.findByRole("menuitem", { name: "Remove" }));
    await flush();
    expect(
      setting("team.permissions.models.empty").getByRole("alert")
    ).toHaveTextContent("Add at least one model, or allow all models.");
    expect(saveButton()).toBeDisabled();
  });

  it("shows a member that owners and admins set the models, with nothing to edit", async () => {
    const { subscribed } = await openTab(teamOverview("member"), "Permissions");
    expect(
      setting("team.permissions.models.hidden").getByText(
        "Managed by owners and admins"
      )
    ).toBeVisible();
    expect(hasSetting("team.permissions.models.scope")).toBe(false);
    expect(screen.queryByRole("button", { name: "Add model" })).toBeNull();
    // A member's page reads no model catalog.
    expect(subscribed.some((topic) => topic.topic === "models")).toBe(false);
    // The viewer's column is marked; the table states each role as it is defined.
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

describe("Settings › Team Workspace › Usage", () => {
  it("shows the organization balance and opens the CFT billing page for an owner", async () => {
    const open = vi.spyOn(window, "open").mockImplementation(() => null);
    try {
      const baseline = teamOverview("owner");
      const { user } = await openTab(
        {
          ...baseline,
          usage: {
            ...baseline.usage,
            pool: {
              ...baseline.usage.pool!,
              remaining_credits: 642_500_000,
              expiring_credits: 142_500_000,
              prepaid_credits: 500_000_000,
            },
          },
        },
        "Usage"
      );
      expect(setting("team.usage.pool.balance").getByText("$642.50")).toBeVisible();
      expect(setting("team.usage.pool.expiring").getByText("$142.50")).toBeVisible();
      expect(setting("team.usage.pool.prepaid").getByText("$500")).toBeVisible();
      expect(setting("team.usage.me.used").getByText("$12.50 of $50")).toBeVisible();
      await user.click(screen.getByRole("button", { name: "Open CFT billing" }));
      expect(open).toHaveBeenCalledWith(
        "https://teams.example.com/login?o=acme&return_to=%2Forgs%2Facme%2Fsettings%2Fbilling",
        "_blank",
        "noopener,noreferrer"
      );
    } finally {
      open.mockRestore();
    }
  });

  it("shows an admin the balance when the server has no breakdown or console URL", async () => {
    const baseline = teamOverview("admin");
    await openTab(
      { ...baseline, general: { ...baseline.general, cft_dashboard_url: null } },
      "Usage"
    );
    expect(setting("team.usage.pool.balance").getByText("$380")).toBeVisible();
    expect(screen.queryByRole("button", { name: "Open CFT billing" })).toBeNull();
    expect(hasSetting("team.usage.pool.expiring")).toBe(false);
  });

  it("sends a self-serve owner who manages seats to the Members tab, never to the CFT console", async () => {
    const baseline = teamOverview("owner");
    const { user } = await openTab(
      {
        ...baseline,
        general: { ...baseline.general, billing_tier: "self_serve" },
        permissions: {
          ...baseline.permissions,
          capabilities: {
            ...baseline.permissions.capabilities,
            can_manage_seats: true,
          },
        },
      },
      "Usage"
    );
    expect(screen.queryByRole("button", { name: "Open CFT billing" })).toBeNull();
    await user.click(
      setting("team.usage.pool.seats").getByRole("button", { name: "Change seats" })
    );
    await flush();
    expect(hasSetting("team.usage.pool.balance")).toBe(false);
    expect(hasSetting("team.members.seats.none")).toBe(true);
  });

  it("shows a self-serve admin who may not manage seats no billing link at all", async () => {
    const baseline = teamOverview("admin");
    await openTab(
      { ...baseline, general: { ...baseline.general, billing_tier: "self_serve" } },
      "Usage"
    );
    expect(setting("team.usage.pool.balance").getByText("$380")).toBeVisible();
    expect(screen.queryByRole("button", { name: "Open CFT billing" })).toBeNull();
    expect(hasSetting("team.usage.pool.seats")).toBe(false);
  });

  it("offers no billing link when the organization's billing tier is unknown", async () => {
    const baseline = teamOverview("owner");
    await openTab(
      {
        ...baseline,
        general: { ...baseline.general, billing_tier: null },
        permissions: {
          ...baseline.permissions,
          capabilities: {
            ...baseline.permissions.capabilities,
            can_manage_seats: true,
          },
        },
      },
      "Usage"
    );
    expect(setting("team.usage.pool.balance").getByText("$380")).toBeVisible();
    expect(screen.queryByRole("button", { name: "Open CFT billing" })).toBeNull();
    expect(hasSetting("team.usage.pool.seats")).toBe(false);
  });

  it("tells the member their agents are paused when the organization pool is empty", async () => {
    const baseline = teamOverview("member");
    await openTab(
      {
        ...baseline,
        usage: { ...baseline.usage, exhaustion_state: "team_pool_exhausted" },
      },
      "Usage"
    );
    expect(
      screen.getByText(
        "Agents in this workspace are paused until an admin adds credits or the period resets. Ask an owner or admin."
      )
    ).toBeVisible();
    expect(setting("team.usage.me.used").getByText("$12.50 of $50")).toBeVisible();
    expect(screen.queryByRole("heading", { name: "Company pool" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Open CFT billing" })).toBeNull();
  });

  it("shows the billing period and says how far use went past a member's soft limit", async () => {
    const baseline = teamOverview("member");
    await openTab(
      {
        ...baseline,
        usage: {
          ...baseline.usage,
          me: { ...baseline.usage.me!, monthly_used_credits: 65_000_000 },
          exhaustion_state: "member_cap_exhausted",
        },
      },
      "Usage"
    );
    expect(
      setting("team.usage.me.period").getByText("Dec 1, 2026 – Jan 1, 2027")
    ).toBeVisible();
    // The bar stops at full; the words keep the real amount and what is past the limit.
    expect(setting("team.usage.me.used").getByText("$65 of $50")).toBeVisible();
    expect(setting("team.usage.me.over").getByText("$15")).toBeVisible();
  });

  it("shows a member only their own monthly limit and used amount", async () => {
    const baseline = teamOverview("member");
    await openTab(
      {
        ...baseline,
        // Role gating applies even if a cached payload contains the admin projection.
        usage: { ...baseline.usage, pool: teamOverview("owner").usage.pool },
      },
      "Usage"
    );
    expect(setting("team.usage.me.used").getByText("$12.50 of $50")).toBeVisible();
    expect(hasSetting("team.usage.me.over")).toBe(false);
    expect(screen.queryByRole("heading", { name: "Company pool" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Open CFT billing" })).toBeNull();
  });
});
