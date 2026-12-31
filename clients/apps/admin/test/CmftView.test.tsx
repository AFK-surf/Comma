import { CommaI18nProvider } from "@comma/i18n/react";
import { initializeCommaI18n } from "@comma/i18n";
import { AdminRuntimeProvider } from "../src/adminRuntime";
import { CmftPoolsPanel } from "../src/CmftPoolsPanel";
import { AddAccountDialog } from "../src/CmftShared";
import { render, screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { Effect } from "effect";
import { afterEach, describe, expect, it, onTestFinished, vi } from "vitest";
import type {
  AdminApiShape,
  CmftCommand,
  CmftProject,
  CmftSandbox,
  CmftSubscriptionAccount,
  CmftSubscriptionPool,
  CmftWorkspaceDevice,
  CmftWorkspaceList,
} from "../src/adminApi";
import { makeCmftModel } from "../src/CmftModel";
import { CmftView } from "../src/CmftView";
import { mountModel, ok, refuse, review, settle } from "./support";

const sandboxRunning: CmftSandbox = {
  id: "sbx_platform_1",
  org_id: "org_acme",
  project_id: "prj_platform",
  salix_group_id: "grp_platform",
  sandbox_name: "cmft-platform-e98e53e0",
  image: "ghcr.io/example/cmft:v1",
  size: "standard",
  state: "running",
  desired_state: "running",
  station_id: "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90",
  station_online: true,
  enabled_accounts_count: 1,
  eligible: true,
  profile_revision: 4,
  applied_profile_revision: 4,
  profile_sync_error: null,
  last_l4es_state: "running",
  last_error: null,
  last_synced_at: "2026-12-01T02:30:00Z",
  created_at: "2026-11-28T08:00:00Z",
  updated_at: "2026-12-01T02:30:00Z",
};

const sandboxStopped: CmftSandbox = {
  ...sandboxRunning,
  id: "sbx_platform_2",
  sandbox_name: "cmft-platform-standby",
  state: "stopped",
  desired_state: "stopped",
  station_id: "f9e8d7c6b5a4938271605f4e3d2c1b0af9e8d7c6b5a4938271605f4e3d2c1b0a",
  station_online: false,
  enabled_accounts_count: 0,
  eligible: false,
  applied_profile_revision: 2,
  profile_sync_error: "station_unreachable",
};

const projectActive: CmftProject = {
  project_id: "prj_platform",
  project_name: "Platform Swarm",
  project_slug: "platform",
  org_id: "org_acme",
  org_name: "Acme Engineering",
  org_slug: "acme",
  salix_group_id: "grp_platform",
  execution_mode: "cmft",
  cmft_config: {},
  mcp_revision: 3,
  eligible_station_ids: [sandboxRunning.station_id!],
  ready_for_cmft: true,
  sandboxes: [sandboxRunning, sandboxStopped],
};

const projectCloudEmpty: CmftProject = {
  project_id: "prj_ops",
  project_name: "Ops Swarm",
  project_slug: "ops",
  org_id: "org_beta",
  org_name: "Beta Labs",
  org_slug: "beta",
  salix_group_id: "grp_ops",
  execution_mode: "cloud",
  cmft_config: {},
  mcp_revision: 1,
  eligible_station_ids: [],
  ready_for_cmft: false,
  sandboxes: [],
};

const projectCloudWithMachine: CmftProject = {
  ...projectCloudEmpty,
  project_id: "prj_growth",
  project_name: "Growth Swarm",
  project_slug: "growth",
  org_id: "org_acme",
  org_name: "Acme Engineering",
  org_slug: "acme",
  ready_for_cmft: false,
  sandboxes: [
    {
      ...sandboxRunning,
      id: "sbx_growth_1",
      project_id: "prj_growth",
      sandbox_name: "cmft-growth-01",
      enabled_accounts_count: 0,
      eligible: false,
    },
  ],
};

const poolClaude: CmftSubscriptionPool = {
  id: "pool_claude",
  name: "Anthropic Pool",
  provider: "anthropic",
  description: "Shared Anthropic subscriptions",
  metadata: {},
  account_count: 2,
  assigned_count: 1,
  created_at: "2026-11-20T00:00:00Z",
  updated_at: "2026-12-01T00:00:00Z",
};

const poolEmptyOpenAi: CmftSubscriptionPool = {
  id: "pool_openai_empty",
  name: "OpenAI Pool",
  provider: "openai",
  description: null,
  metadata: {},
  account_count: 0,
  assigned_count: 0,
  created_at: "2026-11-20T00:00:00Z",
  updated_at: "2026-12-01T00:00:00Z",
};

const accountAssigned: CmftSubscriptionAccount = {
  id: "acct_1",
  pool_id: "pool_claude",
  sandbox_id: "sbx_platform_1",
  sandbox_name: "cmft-platform-e98e53e0",
  project_id: "prj_platform",
  station_id: sandboxRunning.station_id!,
  label: "claude-team-sub-01",
  provider: "anthropic",
  auth_kind: "oauth_token",
  credential_fingerprint: "4a9c0d1e2f3a",
  enabled: true,
  last_error: null,
  rate_limit_until_ms: null,
  last_reported_at: "2026-12-01T02:20:00Z",
  quota: {
    state: "ok",
    checkedAt: 1_764_555_600_000,
    windows: [
      { label: "5 hours", usedPercent: 22, scope: "" },
      { label: "Weekly", usedPercent: 41, scope: "" },
    ],
  },
  metadata: {},
  created_at: "2026-11-20T00:00:00Z",
  updated_at: "2026-12-01T02:20:00Z",
};

const accountAvailable: CmftSubscriptionAccount = {
  ...accountAssigned,
  id: "acct_2",
  sandbox_id: null,
  sandbox_name: null,
  project_id: null,
  station_id: null,
  label: "claude-team-sub-02",
  quota: {
    state: "ok",
    checkedAt: 1_764_555_600_000,
    windows: [{ label: "5 hours", usedPercent: 10, scope: "" }],
  },
};

const accountAttention: CmftSubscriptionAccount = {
  ...accountAssigned,
  id: "acct_3",
  pool_id: "pool_openai_empty",
  provider: "openai",
  sandbox_id: null,
  sandbox_name: null,
  project_id: null,
  station_id: null,
  label: "codex-needs-reauth",
  last_error: "refresh_token_revoked",
  quota: { state: "signed_out" },
};

const workspaceStudio: CmftWorkspaceDevice = {
  id: "dev_studio",
  name: "Design Studio",
  workspace_id: "ws_design",
  connected: true,
  connected_at: "2026-12-01T01:00:00Z",
  workspace: {
    name: "Design Studio",
    emoji: null,
    station: "studio-mac",
    station_count: 2,
  },
  cmft_v2: true,
  bound: true,
};

const workspaceLegacy: CmftWorkspaceDevice = {
  id: "dev_legacy",
  name: "Acme Lab",
  workspace_id: "ws_lab",
  connected: true,
  connected_at: "2026-11-30T01:00:00Z",
  workspace: { name: "Acme Lab", emoji: null, station: "lab-runner", station_count: 1 },
  cmft_v2: false,
  bound: false,
};

const workspaceSpare: CmftWorkspaceDevice = {
  id: "dev_spare",
  name: "Research Bench",
  workspace_id: "ws_research",
  connected: true,
  connected_at: "2026-11-29T01:00:00Z",
  workspace: null,
  cmft_v2: true,
  bound: false,
};

/** A Cloud Swarm with a ready Monoid workspace bound and no managed machine or account. */
const projectByoCloud: CmftProject = {
  ...projectCloudEmpty,
  project_id: "prj_design",
  project_name: "Design Swarm",
  project_slug: "design",
  org_id: "org_acme",
  org_name: "Acme Engineering",
  ready_for_cmft: true,
  cmft_workspace: {
    device_id: "dev_studio",
    mode: "full",
    connected: true,
    cmft_v2: true,
    session_scoped_mcp: true,
    name: "Design Studio",
    ready: true,
  },
};

const projectByoActive: CmftProject = {
  ...projectByoCloud,
  execution_mode: "cmft",
  cmft_workspace: { ...projectByoCloud.cmft_workspace!, mode: "workers_only" },
};

const workspaceList = (project: CmftProject): CmftWorkspaceList => ({
  project_id: project.project_id,
  bound: project.cmft_workspace ?? null,
  workspaces: [workspaceStudio, workspaceLegacy, workspaceSpare],
});

afterEach(() => window.history.replaceState(null, "", "/"));

const command = expect.objectContaining({
  idempotencyKey: expect.any(String),
  reason: expect.any(String),
}) as CmftCommand;

function createCmftApi(overrides: Partial<AdminApiShape> = {}) {
  const byId = new Map<string, CmftProject>([
    [projectActive.project_id, projectActive],
    [projectCloudEmpty.project_id, projectCloudEmpty],
    [projectCloudWithMachine.project_id, projectCloudWithMachine],
  ]);

  return {
    listCmftProjects: vi.fn(() =>
      ok([projectActive, projectCloudEmpty, projectCloudWithMachine])
    ),
    getCmftProject: vi.fn((projectId: string) =>
      ok(byId.get(projectId) ?? projectActive)
    ),
    setCmftProjectMode: vi.fn(() => ok(projectActive)),
    createCmftSandbox: vi.fn(() => ok(sandboxRunning)),
    controlCmftSandbox: vi.fn(() => ok(sandboxRunning)),
    deleteCmftSandbox: vi.fn(() => ok(sandboxStopped)),
    listCmftPools: ok({
      accounts: [accountAssigned, accountAvailable],
      pools: [poolClaude, poolEmptyOpenAi],
    }),
    createCmftPool: vi.fn(() => ok(poolClaude)),
    deleteCmftPool: vi.fn(() => ok(undefined)),
    createCmftAccount: vi.fn(() => ok(accountAvailable)),
    updateCmftAccount: vi.fn(() => ok({ ...accountAssigned, enabled: false })),
    assignCmftAccount: vi.fn(() => ok(accountAvailable)),
    refreshCmftAccount: vi.fn((accountId: string) =>
      ok({
        account_id: accountId,
        station_id: sandboxRunning.station_id!,
        requested: true,
      })
    ),
    deleteCmftAccount: vi.fn(() => ok(undefined)),
    listCmftWorkspaces: vi.fn((projectId: string) =>
      ok({ project_id: projectId, bound: null, workspaces: [] })
    ),
    ...overrides,
  };
}

async function mountCmft(api: Partial<AdminApiShape>) {
  const view = mountModel(makeCmftModel, { api });
  view.render(<CmftView model={view.model} />);
  await settle();
  return view;
}

describe("CmftView", () => {
  it("translates inventory filters without clearing a search", async () => {
    onTestFinished(() => {
      initializeCommaI18n(["en"]);
    });
    const { runtime, model } = mountModel(makeCmftModel, { api: createCmftApi() });
    await runtime.runPromise(model.refresh);
    const panel = (
      <AdminRuntimeProvider runtime={runtime}>
        <CmftPoolsPanel model={model} />
      </AdminRuntimeProvider>
    );
    const view = render(<CommaI18nProvider locale="en">{panel}</CommaI18nProvider>);
    await settle();
    expect(screen.getByTestId("cmft-pools-panel")).toHaveTextContent("All providers");
    await userEvent
      .setup({ delay: null })
      .type(screen.getByLabelText("Search accounts"), "Anthropic");
    view.rerender(<CommaI18nProvider locale="zh-CN">{panel}</CommaI18nProvider>);
    expect(screen.getByTestId("cmft-pools-panel")).toHaveTextContent("全部提供商");
    expect(screen.getByLabelText("搜索账号")).toHaveValue("Anthropic");
  });

  it("keeps the provider and translates the unassigned choice in the open account dialog", async () => {
    onTestFinished(() => {
      initializeCommaI18n(["en"]);
    });
    const { runtime, model } = mountModel(makeCmftModel, { api: createCmftApi() });
    const dialog = (
      <AdminRuntimeProvider runtime={runtime}>
        <AddAccountDialog
          isOpen
          model={model}
          onClose={() => {}}
          pools={[]}
          swarmOptions={[]}
        />
      </AdminRuntimeProvider>
    );
    const view = render(<CommaI18nProvider locale="en">{dialog}</CommaI18nProvider>);
    await settle();
    expect(screen.getByRole("dialog")).toHaveTextContent(
      "Leave unassigned (inventory)"
    );
    view.rerender(<CommaI18nProvider locale="zh-CN">{dialog}</CommaI18nProvider>);
    expect(screen.getByRole("dialog")).toHaveTextContent("暂不分配（放入空闲库存）");
    expect(screen.getByRole("dialog")).toHaveTextContent("Anthropic");
  });

  it("renders human-readable Swarms table, KPI strip, and opens the CMFT active drawer", async () => {
    window.history.replaceState(null, "", "/?section=cmft");
    const api = createCmftApi();
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    expect(screen.getByRole("heading", { name: "Dedicated Runtimes" })).toBeVisible();
    expect(screen.getByRole("tab", { name: /Swarms/ })).toHaveAttribute(
      "aria-selected",
      "true"
    );
    expect(screen.getByRole("tab", { name: /Accounts/ })).toHaveTextContent("2");

    const table = screen.getByRole("table", { name: "Swarms" });
    expect(within(table).getByText("Platform Swarm")).toBeVisible();
    expect(within(table).getByText("Ops Swarm")).toBeVisible();
    expect(within(table).getByText("claude-team-sub-01")).toBeVisible();
    expect(within(table).getByText("78%")).toBeVisible();
    expect(within(table).getByText("Not created")).toBeVisible();

    // Filter by search
    await user.type(screen.getByRole("searchbox", { name: "Search Swarms" }), "Ops");
    expect(within(table).queryByText("Platform Swarm")).toBeNull();
    expect(within(table).getByText("Ops Swarm")).toBeVisible();
    await user.clear(screen.getByRole("searchbox", { name: "Search Swarms" }));

    // Click row to open CMFT active drawer
    await user.click(within(table).getByText("Platform Swarm"));
    await settle();
    expect(api.getCmftProject).toHaveBeenCalledWith("prj_platform");

    const drawer = screen.getByRole("dialog", { name: "Platform Swarm" });
    expect(within(drawer).getByText("Running on CMFT")).toBeVisible();
    expect(
      within(drawer).getByRole("button", { name: "Roll back to Cloud" })
    ).toBeVisible();
    // Technical IDs are collapsed by default and hidden from the drawer top
    expect(within(drawer).queryByText("Project ID")).toBeNull();
    expect(within(drawer).queryByText(sandboxRunning.station_id!)).toBeNull();

    // Expand technical details
    await user.click(
      within(drawer).getByRole("button", { name: "Technical details & advanced" })
    );
    expect(within(drawer).getByText("Project ID")).toBeVisible();
    expect(within(drawer).getByText("prj_platform")).toBeVisible();
    expect(within(drawer).getByText(sandboxRunning.station_id!)).toBeVisible();

    // Roll back to Cloud from active card
    await user.click(
      within(drawer).getByRole("button", { name: "Roll back to Cloud" })
    );
    await settle();
    await review(user, "Roll back Swarm to Cloud", "Maintenance window");
    expect(api.setCmftProjectMode).toHaveBeenCalledWith(
      "prj_platform",
      { executionMode: "cloud" },
      expect.objectContaining({ reason: "Maintenance window" })
    );
  });

  it("supports the 3-step guided setup in-place: create machine, assign existing, add & auto-create pool, and force switch in advanced", async () => {
    window.history.replaceState(null, "", "/?section=cmft&project=prj_ops");
    const api = createCmftApi({
      listCmftPools: ok({ accounts: [], pools: [] }),
    });
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    const drawer = screen.getByRole("dialog", { name: "Ops Swarm" });
    expect(
      within(drawer).getByText("Switch to Dedicated Runtime (CMFT)")
    ).toBeVisible();
    expect(
      within(drawer).getByRole("button", { name: "Switch to CMFT" })
    ).toBeDisabled();
    // Force checkbox is NOT in the main setup card
    expect(
      within(drawer).queryByRole("checkbox", {
        name: /bypass readiness checks/i,
      })
    ).toBeNull();

    // Step 1: Create machine directly from drawer
    await user.click(within(drawer).getByRole("button", { name: "Create machine" }));
    await settle();
    await review(user, "Create dedicated machine", "Initial machine provisioning");
    expect(api.createCmftSandbox).toHaveBeenCalledWith(
      "prj_ops",
      { size: "standard" },
      command
    );

    // Expanding Technical details & advanced exposes Force switch escape hatch
    await user.click(
      within(drawer).getByRole("button", { name: "Technical details & advanced" })
    );
    const forceBtn = within(drawer).getByRole("button", {
      name: "Force switch to CMFT",
    });
    expect(forceBtn).toBeDisabled();
    await user.click(
      within(drawer).getByRole("checkbox", {
        name: /bypass readiness checks/i,
      })
    );
    expect(forceBtn).toBeEnabled();
    await user.click(forceBtn);
    await settle();
    await review(user, "Force switch Swarm to CMFT", "Failover drill");
    expect(api.setCmftProjectMode).toHaveBeenCalledWith(
      "prj_ops",
      { executionMode: "cmft", force: true },
      expect.objectContaining({ reason: "Failover drill" })
    );
  });

  it("assigns an existing account or auto-creates a default pool when adding an account inside the Swarm drawer", async () => {
    window.history.replaceState(null, "", "/?section=cmft&project=prj_growth");
    const createdPool: CmftSubscriptionPool = {
      ...poolClaude,
      id: "pool_auto_anthropic",
      name: "Anthropic Pool",
      provider: "anthropic",
    };
    const createCmftPool = vi.fn(() => ok(createdPool));
    const createCmftAccount = vi.fn(() => ok(accountAvailable));
    const assignCmftAccount = vi.fn(() => ok(accountAvailable));

    const api = createCmftApi({
      assignCmftAccount,
      createCmftAccount,
      createCmftPool,
      listCmftPools: ok({
        accounts: [accountAvailable],
        // No Anthropic pool exists yet -> frontend must silently auto-create one on Add & assign
        pools: [],
      }),
    });
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    const drawer = screen.getByRole("dialog", { name: "Growth Swarm" });

    // Path A: Assign existing account in-place
    await user.click(within(drawer).getByRole("button", { name: "Assign existing" }));
    const picker = screen.getByRole("dialog", { name: "Assign existing account" });
    expect(within(picker).getByText("claude-team-sub-02")).toBeVisible();
    await user.click(within(picker).getByText("claude-team-sub-02"));
    await settle();
    await review(user, "Assign to Swarm", "Assign spare seat");
    expect(assignCmftAccount).toHaveBeenCalledWith("acct_2", "sbx_growth_1", command);

    // Path B: Add & assign auto-creates default Anthropic Pool transparently
    await user.click(within(drawer).getByRole("button", { name: "Add & assign" }));
    const addDialog = screen.getByRole("dialog", { name: "Add account" });
    expect(
      within(addDialog).getByText(/Automatically creates "Anthropic Pool"/)
    ).toBeVisible();
    await user.type(
      within(addDialog).getByRole("textbox", { name: "Account name" }),
      "claude-growth-01"
    );
    await user.type(
      within(addDialog).getByLabelText(/OAuth token/),
      "oauth-secret-token"
    );
    await user.click(within(addDialog).getByRole("button", { name: "Add & assign" }));
    await settle();
    await review(user, "Add account", "Provision dedicated seat");

    expect(createCmftPool).toHaveBeenCalledWith(
      { name: "Anthropic Pool", provider: "anthropic" },
      expect.objectContaining({ reason: "Provision dedicated seat" })
    );
    expect(createCmftAccount).toHaveBeenCalledWith(
      "pool_auto_anthropic",
      {
        authKind: "oauth_token",
        credential: "oauth-secret-token",
        enabled: true,
        label: "claude-growth-01",
        provider: "anthropic",
        sandboxId: "sbx_growth_1",
      },
      expect.objectContaining({ reason: "Provision dedicated seat" })
    );
  });

  it("controls machines via compact Restart and overflow menu including typed Delete confirmation", async () => {
    window.history.replaceState(null, "", "/?section=cmft&project=prj_platform");
    const api = createCmftApi();
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    const drawer = screen.getByRole("dialog", { name: "Platform Swarm" });
    await user.click(within(drawer).getByRole("button", { name: "Restart" }));
    await settle();
    await review(user, "Restart: cmft-platform-e98e53e0", "Apply updates");
    expect(api.controlCmftSandbox).toHaveBeenCalledWith(
      "sbx_platform_1",
      "restart",
      command
    );

    // Open overflow menu on second (stopped) machine: only Delete machine is shown (no Restart/Sync)
    const moreButtons = within(drawer).getAllByRole("button", {
      name: "More actions",
    });
    await user.click(moreButtons[1]!);
    expect(screen.queryByRole("menuitem", { name: "Restart" })).toBeNull();
    expect(screen.queryByRole("menuitem", { name: "Sync config" })).toBeNull();
    await user.click(screen.getByRole("menuitem", { name: "Delete machine" }));
    await settle();
    await review(
      user,
      "Delete dedicated machine",
      "Retire standby",
      "cmft-platform-standby"
    );
    expect(api.deleteCmftSandbox).toHaveBeenCalledWith("sbx_platform_2", command);
  });

  it("reuses an auto-created pool when retrying createCmftAccount after an initial failure", async () => {
    window.history.replaceState(null, "", "/?section=cmft&project=prj_growth");
    const createdPool: CmftSubscriptionPool = {
      ...poolClaude,
      id: "pool_auto_retry",
      name: "Anthropic Pool",
      provider: "anthropic",
    };
    let serverPools: CmftSubscriptionPool[] = [];
    const createCmftPool = vi.fn(() => {
      serverPools = [createdPool];
      return ok(createdPool);
    });
    let accountAttempts = 0;
    const createCmftAccount = vi.fn(() => {
      accountAttempts += 1;
      if (accountAttempts === 1) {
        return refuse(422, "invalid_credential", "Token rejected");
      }
      return ok(accountAvailable);
    });

    const api = createCmftApi({
      createCmftAccount,
      createCmftPool,
      listCmftPools: Effect.suspend(() => ok({ accounts: [], pools: serverPools })),
    });
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    const drawer = screen.getByRole("dialog", { name: "Growth Swarm" });
    await user.click(within(drawer).getByRole("button", { name: "Add & assign" }));
    const addDialog = screen.getByRole("dialog", { name: "Add account" });
    expect(
      within(addDialog).getByText(/Automatically creates "Anthropic Pool"/)
    ).toBeVisible();
    await user.type(
      within(addDialog).getByRole("textbox", { name: "Account name" }),
      "claude-retry-01"
    );
    await user.type(
      within(addDialog).getByLabelText(/OAuth token/),
      "bad-token-then-good"
    );
    await user.click(within(addDialog).getByRole("button", { name: "Add & assign" }));
    await settle();

    // First attempt fails after auto-creating pool; reloadPools updates UI and clears auto-pool hint.
    await review(user, "Add account", "First attempt");
    expect(screen.getByText("Token rejected")).toBeVisible();
    expect(createCmftPool).toHaveBeenCalledTimes(1);
    expect(createCmftAccount).toHaveBeenCalledTimes(1);

    // Retry the same confirmation -> reuses server pool without calling createCmftPool a second time.
    const confirmDialog = screen.getByRole("dialog", { name: "Add account" });
    await user.click(within(confirmDialog).getByRole("button", { name: "Confirm" }));
    await settle();

    expect(createCmftPool).toHaveBeenCalledTimes(1);
    expect(createCmftAccount).toHaveBeenCalledTimes(2);
    expect(createCmftAccount).toHaveBeenNthCalledWith(
      2,
      "pool_auto_retry",
      expect.objectContaining({ label: "claude-retry-01" }),
      command
    );
  });

  it("handles handed-off OAuth accounts as needs-attention, blocks cross-sandbox assignment, and maps 409 oauth_handover_requires_reimport", async () => {
    window.history.replaceState(null, "", "/?section=cmft&cmft_tab=pools");
    const handedOffAccount: CmftSubscriptionAccount = {
      ...accountAvailable,
      id: "acct_handed_off",
      label: "claude-handed-off-01",
      sandbox_id: null,
      sandbox_name: null,
      project_id: null,
      station_id: null,
      handed_off_sandbox_id: "sbx_platform_1",
      quota: {
        state: "ok",
        checkedAt: 1_764_555_600_000,
        windows: [{ label: "5 hours", usedPercent: 12, scope: "" }],
      },
    };
    const api = createCmftApi({
      assignCmftAccount: vi.fn(() =>
        refuse(409, "oauth_handover_requires_reimport", "conflict")
      ),
      listCmftPools: ok({
        accounts: [accountAssigned, accountAvailable, handedOffAccount],
        pools: [poolClaude],
      }),
    });
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    // KPI "Available accounts" counts only healthy unassigned accountAvailable (1), excluding handedOffAccount.
    const kpi = screen.getByLabelText("Runtime overview");
    const availableKpi = within(kpi).getByText("Available accounts").closest("div")!;
    expect(within(availableKpi).getByText("1")).toBeVisible();

    // Default Accounts table puts handedOffAccount first with Re-import required and inline Rotate button.
    const rows = screen.getAllByRole("row");
    const firstDataRow = rows[1]!;
    expect(within(firstDataRow).getByText("claude-handed-off-01")).toBeVisible();
    expect(within(firstDataRow).getByText("Re-import required")).toBeVisible();
    expect(within(firstDataRow).getByRole("button", { name: "Rotate" })).toBeVisible();
    expect(within(firstDataRow).queryByRole("button", { name: "Assign" })).toBeNull();

    // Switch to Swarms -> open Growth Swarm (sbx_growth_1) -> Assign existing disables handedOffAccount.
    await user.click(screen.getByRole("tab", { name: /Swarms/ }));
    await settle();
    await user.click(screen.getByText("Growth Swarm"));
    await settle();
    const drawer = screen.getByRole("dialog", { name: "Growth Swarm" });
    await user.click(within(drawer).getByRole("button", { name: "Assign existing" }));
    const picker = screen.getByRole("dialog", { name: "Assign existing account" });
    const handedOffBtn = within(picker)
      .getByText("claude-handed-off-01")
      .closest("button")!;
    expect(handedOffBtn).toBeDisabled();
    expect(within(handedOffBtn).getByText("Rotate first")).toBeVisible();

    // Clicking the healthy available account triggers assignCmftAccount -> 409 oauth_handover_requires_reimport maps to human copy.
    await user.click(within(picker).getByText("claude-team-sub-02"));
    await settle();
    await review(user, "Assign to Swarm", "Attempt assignment");
    expect(
      screen.getByText(
        "This OAuth account was previously used on another machine. Rotate its credential before assigning it to a different Swarm."
      )
    ).toBeVisible();
  });

  it("shows degraded CMFT alert card when ready_for_cmft is false and warns before disrupting active CMFT resources", async () => {
    const projectDegraded: CmftProject = {
      ...projectActive,
      project_id: "prj_degraded",
      project_name: "Degraded Swarm",
      ready_for_cmft: false,
      sandboxes: [
        {
          ...sandboxRunning,
          id: "sbx_degraded_only",
          project_id: "prj_degraded",
          sandbox_name: "cmft-degraded-01",
          state: "stopped",
          station_online: false,
          eligible: false,
        },
      ],
    };
    const soleAccount: CmftSubscriptionAccount = {
      ...accountAssigned,
      id: "acct_sole",
      sandbox_id: "sbx_degraded_only",
      project_id: "prj_degraded",
      label: "claude-sole-01",
    };
    const api = createCmftApi({
      getCmftProject: vi.fn((id: string) =>
        ok(id === "prj_degraded" ? projectDegraded : projectActive)
      ),
      listCmftPools: ok({ accounts: [soleAccount], pools: [poolClaude] }),
      listCmftProjects: vi.fn(() => ok([projectDegraded, projectActive])),
    });
    window.history.replaceState(null, "", "/?section=cmft&project=prj_degraded");
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    const drawer = screen.getByRole("dialog", { name: "Degraded Swarm" });
    const statusCard = within(drawer).getByTestId("cmft-active-card");
    expect(statusCard).toHaveAttribute("data-degraded", "true");
    expect(within(statusCard).getByText("CMFT needs attention")).toBeVisible();
    expect(
      within(statusCard).getByText(
        "The dedicated machine is offline. Start or restart it, or roll back to Cloud."
      )
    ).toBeVisible();
    expect(
      within(statusCard).getByRole("button", { name: "Roll back to Cloud" })
    ).toBeVisible();

    // Deleting the sole machine of an active CMFT Swarm warns about traffic interruption.
    const moreButtons = within(drawer).getAllByRole("button", { name: "More actions" });
    await user.click(moreButtons[0]!);
    await user.click(screen.getByRole("menuitem", { name: "Delete machine" }));
    await settle();
    expect(
      screen.getByText(/will interrupt active CMFT traffic for this Swarm/i)
    ).toBeVisible();
    await user.click(screen.getByRole("button", { name: "Cancel" }));
    await settle();

    // Unassigning the last enabled account of an active CMFT Swarm warns about traffic interruption.
    await user.click(moreButtons[1]!);
    await user.click(screen.getByRole("menuitem", { name: "Unassign" }));
    await settle();
    expect(
      screen.getByText(
        /removes the last enabled account and will interrupt active CMFT/i
      )
    ).toBeVisible();
  });

  it("resets drawer local state when switching Swarms, picks most urgent account in Swarms table, checks step2 health, and handles deleting/provisioning machine states", async () => {
    const unhealthyAssigned: CmftSubscriptionAccount = {
      ...accountAssigned,
      id: "acct_unhealthy_assigned",
      sandbox_id: "sbx_growth_1",
      project_id: "prj_growth",
      label: "claude-growth-signed-out",
      quota: { state: "signed_out" },
    };
    const lowQuotaAssigned: CmftSubscriptionAccount = {
      ...accountAssigned,
      id: "acct_low_quota",
      sandbox_id: "sbx_platform_1",
      project_id: "prj_platform",
      label: "claude-platform-critical",
      quota: {
        state: "ok",
        checkedAt: 1_764_555_600_000,
        windows: [{ label: "5 hours", usedPercent: 95, scope: "" }],
      },
    };
    const projectStates: CmftProject = {
      ...projectCloudWithMachine,
      sandboxes: [
        {
          ...sandboxRunning,
          id: "sbx_growth_1",
          project_id: "prj_growth",
          sandbox_name: "cmft-growth-deleting",
          state: "deleting",
          station_online: false,
        },
        {
          ...sandboxRunning,
          id: "sbx_growth_2",
          project_id: "prj_growth",
          sandbox_name: "cmft-growth-booting",
          state: "provisioning",
          station_online: false,
        },
      ],
    };

    const api = createCmftApi({
      getCmftProject: vi.fn((id: string) =>
        ok(id === "prj_growth" ? projectStates : projectActive)
      ),
      listCmftPools: ok({
        accounts: [accountAssigned, lowQuotaAssigned, unhealthyAssigned],
        pools: [poolClaude],
      }),
      listCmftProjects: vi.fn(() => ok([projectActive, projectStates])),
    });
    window.history.replaceState(null, "", "/?section=cmft");
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    // Swarms table picks the most urgent / lowest-remaining-quota account (claude-platform-critical, 5% left)
    const table = screen.getByRole("table", { name: "Swarms" });
    expect(within(table).getByText("claude-platform-critical")).toBeVisible();
    expect(within(table).getByText("5%")).toBeVisible();

    // Open Growth Swarm -> verify deleting/provisioning states & step2Done=false when assigned account is signed_out
    await user.click(within(table).getByText("Growth Swarm"));
    await settle();
    const drawer1 = screen.getByRole("dialog", { name: "Growth Swarm" });
    expect(within(drawer1).getByText("Deleting")).toBeVisible();
    const restartButtons = within(drawer1).getAllByRole("button", { name: "Restart" });
    expect(restartButtons[0]).toBeDisabled(); // deleting
    expect(restartButtons[1]).toBeDisabled(); // provisioning
    const step2Item = within(drawer1).getByText("Subscription account").closest("li")!;
    expect(step2Item).toHaveAttribute("data-done", "false");

    // Expand technical details on Growth Swarm, then switch directly to Platform Swarm -> technical details reset to collapsed
    await user.click(
      within(drawer1).getByRole("button", { name: "Technical details & advanced" })
    );
    expect(within(drawer1).getByText("Project ID")).toBeVisible();

    await user.click(within(table).getByText("Platform Swarm"));
    await settle();
    const drawer2 = screen.getByRole("dialog", { name: "Platform Swarm" });
    expect(within(drawer2).queryByText("Project ID")).toBeNull();
  });

  it("shows the Accounts inventory sorted by priority, aligns quota columns, shows Rotate for attention rows, links directly to Swarm drawers, and keeps pool deletion inside Manage pools", async () => {
    window.history.replaceState(null, "", "/?section=cmft&cmft_tab=pools");
    const accountWeeklyOnly: CmftSubscriptionAccount = {
      ...accountAvailable,
      id: "acct_weekly_only",
      label: "claude-team-sub-weekly",
      quota: {
        state: "ok",
        checkedAt: 1_764_555_600_000,
        windows: [{ label: "Weekly", usedPercent: 30, scope: "" }],
      },
    };
    const api = createCmftApi({
      listCmftPools: ok({
        accounts: [
          accountAssigned,
          accountAvailable,
          accountWeeklyOnly,
          accountAttention,
        ],
        pools: [poolClaude, poolEmptyOpenAi],
      }),
    });
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    // No floating Delete pool button on the main toolbar
    expect(screen.queryByRole("button", { name: "Delete pool" })).toBeNull();

    // Priority order: needs attention -> available -> assigned healthy
    const rowHeaders = screen
      .getAllByRole("rowheader")
      .map((cell) => cell.getAttribute("aria-label"));
    expect(rowHeaders).toEqual([
      "codex-needs-reauth",
      "claude-team-sub-weekly",
      "claude-team-sub-02",
      "claude-team-sub-01",
    ]);

    // Unassigned signed-out row shows inline Rotate button; healthy unassigned row shows Assign.
    const rows = screen.getAllByRole("row");
    expect(within(rows[1]!).getByRole("button", { name: "Rotate" })).toBeVisible();
    expect(within(rows[2]!).getByRole("button", { name: "Assign" })).toBeVisible();
    // Quota column alignment renders a dashed absent-slot placeholder for the missing leading 5h chip.
    expect(rows[2]!.querySelector(".cmft-q-absent")).not.toBeNull();

    // Manage pools dialog allows deleting an empty pool
    const toolbarMore = screen.getAllByRole("button", { name: "More actions" })[0]!;
    await user.click(toolbarMore);
    await user.click(screen.getByRole("menuitem", { name: "Manage pools" }));
    const poolsDialog = screen.getByRole("dialog", { name: "Manage pools" });
    const deleteButtons = within(poolsDialog).getAllByRole("button", {
      name: "Delete pool",
    });
    expect(deleteButtons[0]).toBeDisabled(); // Anthropic Pool has accounts
    expect(deleteButtons[1]).toBeEnabled(); // OpenAI Pool is empty
    await user.click(deleteButtons[1]!);
    await settle();
    await review(user, "Delete pool", "Remove unused pool", "OpenAI Pool");
    expect(api.deleteCmftPool).toHaveBeenCalledWith("pool_openai_empty", command);
    await user.click(within(poolsDialog).getByRole("button", { name: "Close" }));

    // Clicking assigned Swarm name navigates to Swarms tab and opens that Swarm drawer
    await user.click(screen.getByRole("button", { name: /Platform Swarm/ }));
    await settle();
    expect(screen.getByRole("tab", { name: /Swarms/ })).toHaveAttribute(
      "aria-selected",
      "true"
    );
    expect(screen.getByRole("dialog", { name: "Platform Swarm" })).toBeVisible();
  });

  it("shows a bound Monoid workspace as the Swarm's runtime and lets setup reach CMFT without a managed pool", async () => {
    window.history.replaceState(null, "", "/?section=cmft");
    const listCmftWorkspaces = vi.fn(() => ok(workspaceList(projectByoCloud)));
    const api = createCmftApi({
      getCmftProject: vi.fn(() => ok(projectByoCloud)),
      listCmftPools: ok({ accounts: [], pools: [] }),
      listCmftProjects: vi.fn(() => ok([projectByoCloud, projectActive])),
      listCmftWorkspaces,
      setCmftProjectMode: vi.fn(() => ok(projectByoActive)),
    });
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    // The Runtime column names the workspace, its state, and its scope; the managed row keeps its machine status.
    const table = screen.getByRole("table", { name: "Swarms" });
    const byoRow = within(table).getByText("Design Swarm").closest("tr")!;
    expect(within(byoRow).getByText("Design Studio")).toBeVisible();
    expect(within(byoRow).getByText("Ready")).toBeVisible();
    expect(within(byoRow).getByText("Full: Router + Workers")).toBeVisible();
    const managedRow = within(table).getByText("Platform Swarm").closest("tr")!;
    expect(within(managedRow).getByText("Managed machine")).toBeVisible();

    await user.click(within(table).getByText("Design Swarm"));
    await settle();
    expect(listCmftWorkspaces).toHaveBeenCalledWith("prj_design");
    const drawer = screen.getByRole("dialog", { name: "Design Swarm" });

    // Step 1 opens on the bound workspace.
    expect(
      within(drawer).getByRole("tab", { name: "Existing Monoid workspace" })
    ).toHaveAttribute("aria-selected", "true");
    const bound = within(drawer).getByTestId("cmft-bound-workspace");
    expect(within(bound).getByText("Design Studio")).toBeVisible();
    expect(within(bound).getByText("CMFT v2, session isolation")).toBeVisible();
    // The list offers the other workspaces to bind; the bound one is not repeated.
    const list = within(drawer).getByRole("list", { name: "Connected workspaces" });
    expect(within(list).queryByText("Design Studio")).toBeNull();
    expect(within(list).getByText("Needs upgrade")).toBeVisible();

    // Step 2 is satisfied by the workspace's own accounts.
    const step2 = within(drawer).getByText("Subscription account").closest("li")!;
    expect(step2).toHaveAttribute("data-done", "true");
    expect(
      within(step2).getByText(/runs with its own accounts and models/)
    ).toBeVisible();

    // Step 3 is ready and says the work goes to the workspace.
    const summary = within(drawer).getByTestId("cmft-runtime-summary");
    expect(within(summary).getByText("Design Studio")).toBeVisible();
    expect(
      within(drawer).getByText(
        "The bound Monoid workspace is online with CMFT v2 and ready for traffic."
      )
    ).toBeVisible();
    await user.click(within(drawer).getByRole("button", { name: "Switch to CMFT" }));
    await settle();
    expect(
      screen.getByText(
        "New work in Design Swarm will run on its bound Monoid workspace."
      )
    ).toBeVisible();
    await review(user, "Switch Swarm to CMFT", "Run on studio workspace");
    expect(api.setCmftProjectMode).toHaveBeenCalledWith(
      "prj_design",
      { executionMode: "cmft" },
      expect.objectContaining({ reason: "Run on studio workspace" })
    );

    // The managed-machine flow stays one tab away.
    await user.click(within(drawer).getByRole("tab", { name: "Managed machine" }));
    expect(
      within(drawer).getByRole("button", { name: "Create machine" })
    ).toBeVisible();
  });

  it("binds a connected workspace in the chosen scope and hands out a one-time connect command", async () => {
    window.history.replaceState(null, "", "/?section=cmft&project=prj_ops");
    const bindCmftWorkspace = vi.fn(() => ok(projectByoCloud));
    const createCmftWorkspaceConnectLine = vi.fn(() =>
      ok("comma https://salix.example cmt_example_token")
    );
    const api = createCmftApi({
      bindCmftWorkspace,
      createCmftWorkspaceConnectLine,
      listCmftWorkspaces: vi.fn(() =>
        ok({ ...workspaceList(projectCloudEmpty), workspaces: [workspaceSpare] })
      ),
    });
    const view = await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    const drawer = screen.getByRole("dialog", { name: "Ops Swarm" });
    await user.click(
      within(drawer).getByRole("tab", { name: "Existing Monoid workspace" })
    );
    const panel = within(drawer).getByTestId("cmft-workspace-panel");
    expect(within(panel).getByText("Research Bench")).toBeVisible();

    await user.click(within(panel).getByRole("radio", { name: "Workers only" }));
    await user.click(within(panel).getByRole("button", { name: "Bind" }));
    await settle();
    await review(user, "Bind Monoid workspace", "Use the research bench");
    expect(bindCmftWorkspace).toHaveBeenCalledWith(
      "prj_ops",
      { deviceId: "dev_spare", mode: "workers_only" },
      expect.objectContaining({ reason: "Use the research bench" })
    );

    await user.click(within(panel).getByRole("button", { name: "Generate command" }));
    await settle();
    await review(user, "Generate connect command", "Connect a new workspace");
    expect(createCmftWorkspaceConnectLine).toHaveBeenCalledWith("prj_ops", command);
    expect(
      within(panel).getByText("comma https://salix.example cmt_example_token")
    ).toBeVisible();
    // The secret line never reaches the URL.
    expect(window.location.href).not.toContain("cmt_example_token");
    await user.click(within(panel).getByRole("button", { name: "Copy command" }));
    await settle();
    expect(view.browser.copied).toEqual([
      "comma https://salix.example cmt_example_token",
    ]);
  });

  it("switches a CMFT workspace between full and Workers only, and warns that unbinding returns to Cloud", async () => {
    window.history.replaceState(null, "", "/?section=cmft&project=prj_design");
    const setCmftWorkspaceMode = vi.fn(() => ok(projectByoActive));
    const unbindCmftWorkspace = vi.fn(() =>
      ok({
        ...projectByoActive,
        execution_mode: "cloud" as const,
        cmft_workspace: null,
      })
    );
    const api = createCmftApi({
      getCmftProject: vi.fn(() => ok(projectByoActive)),
      listCmftPools: ok({ accounts: [], pools: [] }),
      listCmftProjects: vi.fn(() => ok([projectByoActive])),
      listCmftWorkspaces: vi.fn(() => ok(workspaceList(projectByoActive))),
      setCmftWorkspaceMode,
      unbindCmftWorkspace,
    });
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    const drawer = screen.getByRole("dialog", { name: "Design Swarm" });
    const card = within(drawer).getByTestId("cmft-active-card");
    expect(card).toHaveAttribute("data-degraded", "false");
    expect(
      within(card).getByText(/Traffic runs on this Swarm's bound Monoid workspace/)
    ).toBeVisible();
    expect(within(card).getByRole("radio", { name: "Workers only" })).toBeChecked();
    await user.click(
      within(card).getByRole("radio", { name: "Full: Router + Workers" })
    );
    await settle();
    await review(user, "Change workspace scope", "Move the Router too");
    expect(setCmftWorkspaceMode).toHaveBeenCalledWith(
      "prj_design",
      "full",
      expect.objectContaining({ reason: "Move the Router too" })
    );

    await user.click(within(drawer).getByRole("button", { name: "Unbind" }));
    await settle();
    expect(
      screen.getByText(
        /No managed machine is available, so Design Swarm returns to Cloud/
      )
    ).toBeVisible();
    await review(user, "Unbind Monoid workspace", "Return the studio");
    expect(unbindCmftWorkspace).toHaveBeenCalledWith(
      "prj_design",
      expect.objectContaining({ reason: "Return the studio" })
    );
  });

  it("keeps the workspace list and shows the error when a refresh fails, then clears it on the next success", async () => {
    window.history.replaceState(null, "", "/?section=cmft&project=prj_design");
    let reads = 0;
    const listCmftWorkspaces = vi.fn(() => {
      reads += 1;
      return reads === 2
        ? refuse(503, "bft_subsystem_unavailable", "Workspaces unavailable")
        : ok(workspaceList(projectByoCloud));
    });
    const api = createCmftApi({
      getCmftProject: vi.fn(() => ok(projectByoCloud)),
      listCmftProjects: vi.fn(() => ok([projectByoCloud])),
      listCmftWorkspaces,
    });
    await mountCmft(api);
    const user = userEvent.setup({ delay: null });

    const panel = within(
      screen.getByRole("dialog", { name: "Design Swarm" })
    ).getByTestId("cmft-workspace-panel");
    expect(within(panel).getByText("Acme Lab")).toBeVisible();
    expect(within(panel).queryByRole("alert")).toBeNull();

    await user.click(within(panel).getByRole("button", { name: "Refresh workspaces" }));
    await settle();
    expect(within(panel).getByRole("alert")).toHaveTextContent(
      "Workspaces unavailable"
    );
    expect(within(panel).getByText("Acme Lab")).toBeVisible();

    await user.click(within(panel).getByRole("button", { name: "Refresh workspaces" }));
    await settle();
    expect(within(panel).queryByRole("alert")).toBeNull();
    expect(listCmftWorkspaces).toHaveBeenCalledTimes(3);
  });

  it("explains an offline bound workspace instead of asking for a machine or an account", async () => {
    const offline: CmftProject = {
      ...projectByoCloud,
      ready_for_cmft: false,
      cmft_workspace: {
        ...projectByoCloud.cmft_workspace!,
        connected: false,
        ready: false,
      },
    };
    window.history.replaceState(null, "", "/?section=cmft&project=prj_design");
    const api = createCmftApi({
      getCmftProject: vi.fn(() => ok(offline)),
      listCmftProjects: vi.fn(() => ok([offline])),
      listCmftWorkspaces: vi.fn(() => ok(workspaceList(offline))),
    });
    await mountCmft(api);

    const drawer = screen.getByRole("dialog", { name: "Design Swarm" });
    expect(
      within(drawer).getByRole("button", { name: "Switch to CMFT" })
    ).toBeDisabled();
    expect(
      within(drawer).getByText(
        "The bound Monoid workspace is offline. Reconnect it before switching."
      )
    ).toBeVisible();
    expect(
      within(drawer).queryByText(/Create a dedicated machine in Step 1/)
    ).toBeNull();
    const step2 = within(drawer).getByText("Subscription account").closest("li")!;
    expect(step2).toHaveAttribute("data-done", "false");
  });

  it("shows an error state when Swarms fail to load", async () => {
    const api = createCmftApi({
      listCmftProjects: vi.fn(() =>
        refuse(503, "bft_subsystem_unavailable", "CFT down")
      ),
    });
    await mountCmft(api);

    expect(screen.getByText("Could not load Swarms")).toBeVisible();
    expect(screen.getByText("CFT down")).toBeVisible();
  });
});
