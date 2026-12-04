// Dedicated Runtimes (CMFT): operator-centered model for CFT Swarms, dedicated machines, and subscription accounts.
// Every mutation runs through an audited Admin command with an operator reason and idempotency key.
// State lives in a SubscriptionRef inside the view's Scope; closing the view interrupts in-flight requests.
import { Clock, Effect, FiberHandle, SubscriptionRef } from "effect";
import {
  AdminApi,
  AdminApiError,
  type CmftCommand,
  type CmftProject,
  type CmftSandbox,
  type CmftSandboxAction,
  type CmftSubscriptionAccount,
  type CmftSubscriptionPool,
  type CmftWorkspaceDevice,
  type CmftWorkspaceList,
  type CmftWorkspaceMode,
  type CreateCmftAccountInput,
  type CreateCmftSandboxInput,
  type UpdateCmftAccountInput,
} from "./adminApi";
import { AdminBrowser } from "./adminBrowser";
import {
  commandFallbackMessage,
  makeConfirmation,
  makeFailures,
  type Confirmation,
  type ConfirmationChange,
} from "./adminModel";
import { messages } from "@comma/i18n";

export type CmftTab = "projects" | "pools";

export type CmftProjectsState =
  | { readonly status: "loading" }
  | { readonly status: "error"; readonly message: string }
  | { readonly status: "ready"; readonly projects: ReadonlyArray<CmftProject> };

export type CmftPoolsState =
  | { readonly status: "loading" }
  | { readonly status: "error"; readonly message: string }
  | {
      readonly status: "ready";
      readonly pools: ReadonlyArray<CmftSubscriptionPool>;
      readonly accounts: ReadonlyArray<CmftSubscriptionAccount>;
      readonly loadedAtMs: number;
    };

export interface CmftProjectDetailState {
  readonly projectId: string;
  readonly detail: CmftProject | undefined;
  readonly error: string | undefined;
  readonly loading: boolean;
}

/** The open Swarm's still.fail workspaces, read when its "Existing Monoid workspace" runtime is shown. */
export interface CmftWorkspacesState {
  readonly projectId: string;
  readonly list: CmftWorkspaceList | undefined;
  readonly error: string | undefined;
  readonly loading: boolean;
}

export interface CmftNotice {
  readonly message: string;
  readonly tone: "error" | "success";
}

export interface CmftState {
  readonly notice: CmftNotice | undefined;
  readonly orgFilter: string;
  readonly pools: CmftPoolsState;
  readonly projectDetail: CmftProjectDetailState | undefined;
  readonly projects: CmftProjectsState;
  readonly search: string;
  readonly tab: CmftTab;
  readonly workspaces: CmftWorkspacesState | undefined;
}

export interface CreateCmftAccountRequest {
  readonly input: CreateCmftAccountInput;
  readonly poolId?: string;
  readonly targetSwarmName?: string;
}

type Done = () => void;

export interface CmftModel {
  readonly state: SubscriptionRef.SubscriptionRef<CmftState>;
  readonly confirmation: Confirmation;
  readonly refresh: Effect.Effect<void>;
  readonly dismissNotice: Effect.Effect<void>;
  readonly selectTab: (tab: CmftTab) => Effect.Effect<void>;
  readonly setSearch: (value: string) => Effect.Effect<void>;
  readonly setOrgFilter: (orgId: string) => Effect.Effect<void>;
  readonly openProject: (projectId: string) => Effect.Effect<void>;
  readonly openProjectFromAccounts: (projectId: string) => Effect.Effect<void>;
  readonly closeProject: Effect.Effect<void>;
  readonly requestSetMode: (
    project: CmftProject,
    mode: "cloud" | "cmft",
    force: boolean
  ) => Effect.Effect<void>;
  readonly loadWorkspaces: (projectId: string) => Effect.Effect<void>;
  /** Mints a one-time connect line; `onDone` gets it (it holds a secret: keep it in view state only). */
  readonly requestConnectLine: (
    project: CmftProject,
    onDone: (command: string) => void
  ) => Effect.Effect<void>;
  readonly requestBindWorkspace: (
    project: CmftProject,
    workspace: CmftWorkspaceDevice,
    mode: CmftWorkspaceMode
  ) => Effect.Effect<void>;
  readonly requestSetWorkspaceMode: (
    project: CmftProject,
    mode: CmftWorkspaceMode
  ) => Effect.Effect<void>;
  readonly requestUnbindWorkspace: (project: CmftProject) => Effect.Effect<void>;
  readonly requestLaunchSandbox: (
    project: CmftProject,
    input: CreateCmftSandboxInput,
    onDone: Done
  ) => Effect.Effect<void>;
  readonly requestSandboxAction: (
    sandbox: CmftSandbox,
    action: CmftSandboxAction
  ) => Effect.Effect<void>;
  readonly requestDeleteSandbox: (sandbox: CmftSandbox) => Effect.Effect<void>;
  readonly requestCreatePool: (
    input: { description?: string; name: string; provider: string },
    onDone: Done
  ) => Effect.Effect<void>;
  readonly requestDeletePool: (pool: CmftSubscriptionPool) => Effect.Effect<void>;
  readonly requestCreateAccount: (
    request: CreateCmftAccountRequest,
    onDone: Done
  ) => Effect.Effect<void>;
  readonly requestSetAccountEnabled: (
    account: CmftSubscriptionAccount,
    enabled: boolean
  ) => Effect.Effect<void>;
  readonly requestAssignAccount: (
    account: CmftSubscriptionAccount,
    sandboxId: string | null,
    onDone: Done
  ) => Effect.Effect<void>;
  readonly requestRotateAccount: (
    account: CmftSubscriptionAccount,
    input: Required<Pick<UpdateCmftAccountInput, "authKind" | "credential">>,
    onDone: Done
  ) => Effect.Effect<void>;
  readonly requestRefreshAccount: (
    account: CmftSubscriptionAccount
  ) => Effect.Effect<void>;
  readonly requestDeleteAccount: (
    account: CmftSubscriptionAccount
  ) => Effect.Effect<void>;
}

export function defaultPoolNameForProvider(provider: string): string {
  switch (provider.trim().toLowerCase()) {
    case "anthropic":
      return "Anthropic Pool";
    case "openai":
      return "OpenAI Pool";
    case "gemini":
    case "google":
      return "Google Pool";
    default: {
      const clean = provider.trim();
      return clean ? `${clean} Pool` : "Default Pool";
    }
  }
}

function parseTab(raw: string | null): CmftTab {
  return raw === "pools" ? "pools" : "projects";
}

function sandboxActionLabel(action: CmftSandboxAction): string {
  switch (action) {
    case "start":
      return messages.admin_cmft_sandbox_start();
    case "stop":
      return messages.admin_cmft_sandbox_stop();
    case "restart":
      return messages.admin_cmft_sandbox_restart();
    case "sync":
      return messages.admin_cmft_sandbox_sync();
  }
}

const modeLabel = (mode: "cloud" | "cmft") => (mode === "cmft" ? "CMFT" : "Cloud");

export function workspaceScopeLabel(
  mode: CmftWorkspaceMode | null | undefined
): string {
  return mode === "workers_only"
    ? messages.admin_cmft_ws_scope_workers()
    : messages.admin_cmft_ws_scope_full();
}

/** The name an operator knows a workspace by: what it said as it connected, never its device id. */
export function workspaceDisplayName(
  name: string | null | undefined,
  workspace?: CmftWorkspaceDevice["workspace"]
): string {
  return workspace?.name?.trim() || name?.trim() || messages.admin_cmft_ws_unnamed();
}

/** What the operator reads when the server refuses a CMFT command for a reason they can act on. */
function cmftRefusal(error: unknown): string | undefined {
  if (!(error instanceof AdminApiError)) return undefined;
  switch (error.code) {
    case "no_eligible_cmft_station":
      return messages.admin_cmft_error_no_eligible_station();
    case "pool_not_empty":
      return messages.admin_cmft_error_pool_not_empty();
    case "account_unassigned":
      return messages.admin_cmft_error_account_unassigned();
    case "oauth_handover_requires_reimport":
      return messages.admin_cmft_error_oauth_handover();
    case "sandbox_not_enrolled":
      return messages.admin_cmft_error_sandbox_not_enrolled();
    case "l4es_error":
      return messages.admin_cmft_error_l4es();
    case "bft_subsystem_unavailable":
      return messages.admin_cmft_error_unavailable();
    case "workspace_not_bound":
      return messages.admin_cmft_error_workspace_not_bound();
    default:
      return undefined;
  }
}

function findMatchingPool(
  pools: ReadonlyArray<CmftSubscriptionPool>,
  provider: string,
  explicitPoolId: string | undefined
): CmftSubscriptionPool | undefined {
  if (explicitPoolId) {
    const chosen = pools.find((pool) => pool.id === explicitPoolId);
    if (chosen) return chosen;
  }
  const normalized = provider.trim().toLowerCase();
  return pools.find((pool) => pool.provider.trim().toLowerCase() === normalized);
}

function projectForSandbox(
  current: CmftState,
  sandboxId: string | null | undefined,
  projectId?: string | null
): CmftProject | undefined {
  const detail = current.projectDetail?.detail;
  if (
    detail &&
    ((projectId && detail.project_id === projectId) ||
      (sandboxId && detail.sandboxes.some((sandbox) => sandbox.id === sandboxId)))
  ) {
    return detail;
  }
  if (current.projects.status !== "ready") return undefined;
  return current.projects.projects.find(
    (project) =>
      (projectId && project.project_id === projectId) ||
      (sandboxId && project.sandboxes.some((sandbox) => sandbox.id === sandboxId))
  );
}

function deletesLastActiveCmftMachine(
  current: CmftState,
  sandbox: CmftSandbox
): boolean {
  const project = projectForSandbox(current, sandbox.id, sandbox.project_id);
  if (!project || project.execution_mode !== "cmft") return false;
  if (project.sandboxes.length <= 1) return true;
  const isOnline =
    sandbox.state.trim().toLowerCase() === "running" && sandbox.station_online;
  if (!isOnline) return false;
  const otherOnline = project.sandboxes.some(
    (candidate) =>
      candidate.id !== sandbox.id &&
      candidate.state.trim().toLowerCase() === "running" &&
      candidate.station_online
  );
  return !otherOnline;
}

function disruptsLastCmftAccount(
  current: CmftState,
  account: CmftSubscriptionAccount,
  nextSandboxId?: string | null
): boolean {
  if (!account.sandbox_id || !account.enabled) return false;
  const project = projectForSandbox(current, account.sandbox_id, account.project_id);
  if (!project || project.execution_mode !== "cmft") return false;
  const sandboxIds = new Set(project.sandboxes.map((sandbox) => sandbox.id));
  if (nextSandboxId && sandboxIds.has(nextSandboxId)) return false;
  const accounts = current.pools.status === "ready" ? current.pools.accounts : [];
  const enabledOnProject = accounts.filter(
    (candidate) =>
      candidate.enabled &&
      (candidate.project_id === project.project_id ||
        (candidate.sandbox_id !== null && sandboxIds.has(candidate.sandbox_id)))
  );
  return enabledOnProject.length <= 1;
}

interface CommandRequest<A> {
  readonly call: (command: CmftCommand) => Effect.Effect<A, unknown>;
  readonly changes?: ReadonlyArray<ConfirmationChange>;
  readonly destructive?: boolean;
  readonly done: (result: A) => Effect.Effect<void>;
  readonly explanation?: string;
  readonly keyPrefix: string;
  readonly title: string;
  readonly typed?: string;
}

export const makeCmftModel = Effect.gen(function* () {
  const api = yield* AdminApi;
  const browser = yield* AdminBrowser;
  const failures = yield* makeFailures;
  const confirmation = yield* makeConfirmation;

  const projectsFiber = yield* FiberHandle.make();
  const detailFiber = yield* FiberHandle.make();
  const poolsFiber = yield* FiberHandle.make();
  const workspacesFiber = yield* FiberHandle.make();

  const params = new URL(yield* browser.href).searchParams;
  const initialProject = params.get("project") ?? undefined;

  const state = yield* SubscriptionRef.make<CmftState>({
    notice: undefined,
    // Organizations opens CMFT narrowed to one Organization's Swarms.
    orgFilter: params.get("cmft_org") ?? "",
    pools: { status: "loading" },
    projectDetail: undefined,
    projects: { status: "loading" },
    search: "",
    tab: parseTab(params.get("cmft_tab")),
    workspaces: undefined,
  });

  const update = (change: (current: CmftState) => CmftState) =>
    SubscriptionRef.update(state, change);

  const notify = (message: string, tone: CmftNotice["tone"] = "success") =>
    update((current) => ({ ...current, notice: { message, tone } }));

  const writeParams = Effect.gen(function* () {
    const { orgFilter, projectDetail, tab } = yield* SubscriptionRef.get(state);
    yield* browser.replaceParams({
      cmft_org: orgFilter || undefined,
      cmft_tab: tab === "projects" ? undefined : tab,
      project: projectDetail?.projectId,
    });
  });

  const loadProjects = Effect.gen(function* () {
    const { projects } = yield* SubscriptionRef.get(state);
    if (projects.status !== "ready") {
      yield* update((current) => ({ ...current, projects: { status: "loading" } }));
    }
    yield* api.listCmftProjects().pipe(
      Effect.matchEffect({
        onFailure: (error) =>
          failures.read(error, messages.admin_cmft_projects_load_error()).pipe(
            Effect.flatMap((message) =>
              message
                ? update((current) => ({
                    ...current,
                    projects: { status: "error", message },
                  }))
                : Effect.void
            )
          ),
        onSuccess: (list) =>
          update((current) => ({
            ...current,
            projects: { status: "ready", projects: list },
          })),
      })
    );
  });
  const reloadProjects = FiberHandle.run(projectsFiber, loadProjects).pipe(
    Effect.asVoid
  );

  const loadProjectDetail = (projectId: string) =>
    Effect.gen(function* () {
      yield* update((current) => ({
        ...current,
        projectDetail: {
          projectId,
          detail:
            current.projectDetail?.projectId === projectId
              ? current.projectDetail.detail
              : undefined,
          error: undefined,
          loading: true,
        },
      }));
      const settleDetail = (
        change: (detail: CmftProjectDetailState) => CmftProjectDetailState
      ) =>
        update((current) =>
          current.projectDetail?.projectId === projectId
            ? { ...current, projectDetail: change(current.projectDetail) }
            : current
        );
      yield* api.getCmftProject(projectId).pipe(
        Effect.matchEffect({
          onFailure: (error) =>
            failures.read(error, messages.admin_cmft_project_load_error()).pipe(
              Effect.flatMap((message) =>
                message
                  ? settleDetail((detail) => ({
                      ...detail,
                      error: message,
                      loading: false,
                    }))
                  : Effect.void
              )
            ),
          onSuccess: (detail) =>
            settleDetail(() => ({
              projectId,
              detail,
              error: undefined,
              loading: false,
            })),
        })
      );
    });
  const reloadProjectDetail = (projectId: string) =>
    FiberHandle.run(detailFiber, loadProjectDetail(projectId)).pipe(Effect.asVoid);

  const loadPools = Effect.gen(function* () {
    const { pools } = yield* SubscriptionRef.get(state);
    if (pools.status !== "ready") {
      yield* update((current) => ({ ...current, pools: { status: "loading" } }));
    }
    yield* api.listCmftPools.pipe(
      Effect.matchEffect({
        onFailure: (error) =>
          failures.read(error, messages.admin_cmft_pools_load_error()).pipe(
            Effect.flatMap((message) =>
              message
                ? update((current) => ({
                    ...current,
                    pools: { status: "error", message },
                  }))
                : Effect.void
            )
          ),
        onSuccess: (snapshot) =>
          Effect.flatMap(Clock.currentTimeMillis, (loadedAtMs) =>
            update((current) => ({
              ...current,
              pools: {
                status: "ready",
                pools: snapshot.pools,
                accounts: snapshot.accounts,
                loadedAtMs,
              },
            }))
          ),
      })
    );
  });
  const reloadPools = FiberHandle.run(poolsFiber, loadPools).pipe(Effect.asVoid);

  const loadWorkspaces = (projectId: string) =>
    Effect.gen(function* () {
      yield* update((current) => ({
        ...current,
        workspaces: {
          projectId,
          list:
            current.workspaces?.projectId === projectId
              ? current.workspaces.list
              : undefined,
          error: undefined,
          loading: true,
        },
      }));
      const settle = (change: (ws: CmftWorkspacesState) => CmftWorkspacesState) =>
        update((current) =>
          current.workspaces?.projectId === projectId
            ? { ...current, workspaces: change(current.workspaces) }
            : current
        );
      yield* api.listCmftWorkspaces(projectId).pipe(
        Effect.matchEffect({
          onFailure: (error) =>
            failures
              .read(error, messages.admin_cmft_ws_load_error())
              .pipe(
                Effect.flatMap((message) =>
                  message
                    ? settle((ws) => ({ ...ws, error: message, loading: false }))
                    : Effect.void
                )
              ),
          onSuccess: (list) =>
            settle(() => ({ projectId, list, error: undefined, loading: false })),
        })
      );
    });
  const reloadWorkspaces = (projectId: string) =>
    FiberHandle.run(workspacesFiber, loadWorkspaces(projectId)).pipe(Effect.asVoid);

  const refresh = Effect.gen(function* () {
    yield* reloadProjects;
    yield* reloadPools;
    const { projectDetail, workspaces } = yield* SubscriptionRef.get(state);
    if (projectDetail) {
      yield* reloadProjectDetail(projectDetail.projectId);
      if (workspaces?.projectId === projectDetail.projectId) {
        yield* reloadWorkspaces(projectDetail.projectId);
      }
    }
  });

  const commandMessage = (error: unknown) => {
    const refusal = cmftRefusal(error);
    return refusal
      ? Effect.succeed(refusal)
      : failures.command(error, commandFallbackMessage());
  };

  /** Opens the review for one audited command; on success it reports, reloads, and runs `done`. */
  const command = <A>(request: CommandRequest<A>) =>
    confirmation.open({
      ...(request.changes ? { changes: request.changes } : {}),
      ...(request.destructive !== undefined
        ? { destructive: request.destructive }
        : {}),
      ...(request.explanation !== undefined
        ? { explanation: request.explanation }
        : {}),
      keyPrefix: request.keyPrefix,
      title: request.title,
      ...(request.typed !== undefined ? { typed: request.typed } : {}),
      run: (idempotencyKey, reason) =>
        request.call({ idempotencyKey, reason }).pipe(
          Effect.catch((error) => commandMessage(error).pipe(Effect.flip)),
          Effect.flatMap((result) =>
            Effect.gen(function* () {
              yield* request.done(result);
              yield* refresh;
            })
          )
        ),
    });

  // One bounded workspace read per drawer opened: the Swarm's own still.fail devices, never a fan-out.
  const openProject = (projectId: string) =>
    Effect.gen(function* () {
      yield* reloadProjectDetail(projectId);
      yield* reloadWorkspaces(projectId);
      yield* writeParams;
    });

  const openProjectFromAccounts = (projectId: string) =>
    Effect.gen(function* () {
      yield* update((current) => ({ ...current, tab: "projects" }));
      yield* openProject(projectId);
    });

  /**
   * Resolves a pool for `provider` (explicit poolId -> first matching provider pool ->
   * fresh server list check -> silently creates a default pool for that provider)
   * before creating the account.
   */
  const resolvePoolId = (
    provider: string,
    explicitPoolId: string | undefined,
    cmd: CmftCommand
  ) =>
    Effect.gen(function* () {
      const current = yield* SubscriptionRef.get(state);
      const localPools = current.pools.status === "ready" ? current.pools.pools : [];
      const localMatch = findMatchingPool(localPools, provider, explicitPoolId);
      if (localMatch) return localMatch.id;

      // Re-check latest pools from server before auto-creating to avoid duplicate pools on retry.
      const fresh = yield* api.listCmftPools;
      const loadedAtMs = yield* Clock.currentTimeMillis;
      yield* update((curr) => ({
        ...curr,
        pools: {
          status: "ready",
          pools: fresh.pools,
          accounts: fresh.accounts,
          loadedAtMs,
        },
      }));
      const freshMatch = findMatchingPool(fresh.pools, provider, explicitPoolId);
      if (freshMatch) return freshMatch.id;

      const created = yield* api.createCmftPool(
        { name: defaultPoolNameForProvider(provider), provider },
        { idempotencyKey: `${cmd.idempotencyKey}:auto-pool`, reason: cmd.reason }
      );
      return created.id;
    });

  // Initial load: projects (Swarms & machines) and pools/accounts.
  yield* reloadProjects;
  yield* reloadPools;
  if (initialProject) {
    yield* openProject(initialProject);
  }

  const model: CmftModel = {
    state,
    confirmation,
    refresh,
    dismissNotice: update((current) => ({ ...current, notice: undefined })),
    selectTab: (tab) =>
      Effect.gen(function* () {
        yield* update((current) => ({ ...current, tab }));
        yield* writeParams;
      }),
    setSearch: (search) => update((current) => ({ ...current, search })),
    setOrgFilter: (orgFilter) =>
      Effect.gen(function* () {
        yield* update((current) => ({ ...current, orgFilter }));
        yield* writeParams;
      }),
    openProject,
    openProjectFromAccounts,
    closeProject: Effect.gen(function* () {
      yield* FiberHandle.clear(detailFiber);
      yield* FiberHandle.clear(workspacesFiber);
      yield* update((current) => ({
        ...current,
        projectDetail: undefined,
        workspaces: undefined,
      }));
      yield* writeParams;
    }),
    requestSetMode: (project, mode, force) =>
      command({
        call: (cmd) =>
          api.setCmftProjectMode(
            project.project_id,
            { executionMode: mode, ...(force ? { force: true } : {}) },
            cmd
          ),
        changes: [
          {
            label: messages.admin_cmft_col_mode(),
            before: modeLabel(project.execution_mode),
            after: force
              ? `${modeLabel(mode)} (${messages.admin_cmft_forced()})`
              : modeLabel(mode),
          },
        ],
        destructive: mode === "cloud" || force,
        done: () =>
          notify(
            messages.admin_cmft_mode_switched({
              mode: modeLabel(mode),
              name: project.project_name,
            })
          ),
        explanation:
          mode === "cloud"
            ? messages.admin_cmft_confirm_rollback_desc({ name: project.project_name })
            : force
              ? messages.admin_cmft_confirm_force_desc({ name: project.project_name })
              : project.cmft_workspace?.ready
                ? messages.admin_cmft_confirm_cmft_workspace_desc({
                    name: project.project_name,
                  })
                : messages.admin_cmft_confirm_cmft_desc({ name: project.project_name }),
        keyPrefix: `cmft:mode:${project.project_id}`,
        title:
          mode === "cloud"
            ? messages.admin_cmft_confirm_rollback_title()
            : force
              ? messages.admin_cmft_confirm_force_title()
              : messages.admin_cmft_confirm_cmft_title(),
      }),
    loadWorkspaces: reloadWorkspaces,
    requestConnectLine: (project, onDone) =>
      command({
        call: (cmd) => api.createCmftWorkspaceConnectLine(project.project_id, cmd),
        done: (line) => Effect.sync(() => onDone(line)),
        explanation: messages.admin_cmft_confirm_connect_line_desc({
          name: project.project_name,
        }),
        keyPrefix: `cmft:connect-line:${project.project_id}`,
        title: messages.admin_cmft_confirm_connect_line_title(),
      }),
    requestBindWorkspace: (project, workspace, mode) => {
      const name = workspaceDisplayName(workspace.name, workspace.workspace);
      const previous = project.cmft_workspace;
      return command({
        call: (cmd) =>
          api.bindCmftWorkspace(
            project.project_id,
            { deviceId: workspace.id, mode },
            cmd
          ),
        changes: [
          {
            label: messages.admin_cmft_ws_bound_label(),
            before: previous
              ? workspaceDisplayName(previous.name)
              : messages.admin_cmft_ws_none(),
            after: name,
          },
          {
            label: messages.admin_cmft_ws_scope_label(),
            before: previous ? workspaceScopeLabel(previous.mode) : "—",
            after: workspaceScopeLabel(mode),
          },
        ],
        done: () => notify(messages.admin_cmft_ws_bound_notice({ name })),
        explanation: previous
          ? messages.admin_cmft_confirm_rebind_desc({ name: project.project_name })
          : messages.admin_cmft_confirm_bind_desc({ name: project.project_name }),
        keyPrefix: `cmft:bind-workspace:${project.project_id}`,
        title: messages.admin_cmft_confirm_bind_title(),
      });
    },
    requestSetWorkspaceMode: (project, mode) =>
      command({
        call: (cmd) => api.setCmftWorkspaceMode(project.project_id, mode, cmd),
        changes: [
          {
            label: messages.admin_cmft_ws_scope_label(),
            before: workspaceScopeLabel(project.cmft_workspace?.mode),
            after: workspaceScopeLabel(mode),
          },
        ],
        done: () =>
          notify(
            messages.admin_cmft_ws_scope_notice({
              name: project.project_name,
              scope: workspaceScopeLabel(mode),
            })
          ),
        explanation:
          mode === "workers_only"
            ? messages.admin_cmft_ws_scope_workers_desc()
            : messages.admin_cmft_ws_scope_full_desc(),
        keyPrefix: `cmft:workspace-mode:${project.project_id}`,
        title: messages.admin_cmft_confirm_ws_scope_title(),
      }),
    requestUnbindWorkspace: (project) => {
      const fallsBackToCloud =
        project.execution_mode === "cmft" && project.eligible_station_ids.length === 0;
      return command({
        call: (cmd) => api.unbindCmftWorkspace(project.project_id, cmd),
        destructive: true,
        done: () =>
          notify(
            messages.admin_cmft_ws_unbound_notice({
              name: workspaceDisplayName(project.cmft_workspace?.name),
            })
          ),
        explanation: fallsBackToCloud
          ? messages.admin_cmft_confirm_unbind_cloud_desc({
              name: project.project_name,
            })
          : messages.admin_cmft_confirm_unbind_desc({ name: project.project_name }),
        keyPrefix: `cmft:unbind-workspace:${project.project_id}`,
        title: messages.admin_cmft_confirm_unbind_title(),
      });
    },
    requestLaunchSandbox: (project, input, onDone) =>
      command({
        call: (cmd) => api.createCmftSandbox(project.project_id, input, cmd),
        done: (sandbox) =>
          Effect.gen(function* () {
            yield* notify(
              messages.admin_cmft_sandbox_launched({ name: sandbox.sandbox_name })
            );
            yield* Effect.sync(onDone);
          }),
        explanation: messages.admin_cmft_confirm_launch_desc({
          name: project.project_name,
        }),
        keyPrefix: `cmft:launch:${project.project_id}`,
        title: messages.admin_cmft_confirm_launch_title(),
      }),
    requestSandboxAction: (sandbox, action) =>
      command({
        call: (cmd) => api.controlCmftSandbox(sandbox.id, action, cmd),
        destructive: action === "stop",
        done: () =>
          notify(
            messages.admin_cmft_sandbox_action_done({
              action: sandboxActionLabel(action),
              name: sandbox.sandbox_name,
            })
          ),
        keyPrefix: `cmft:${action}:${sandbox.id}`,
        title: messages.admin_cmft_confirm_sandbox_action_title({
          action: sandboxActionLabel(action),
          name: sandbox.sandbox_name,
        }),
      }),
    requestDeleteSandbox: (sandbox) =>
      Effect.gen(function* () {
        const current = yield* SubscriptionRef.get(state);
        const disruptsCmft = deletesLastActiveCmftMachine(current, sandbox);
        yield* command({
          call: (cmd) => api.deleteCmftSandbox(sandbox.id, cmd),
          destructive: true,
          done: () =>
            notify(messages.admin_cmft_sandbox_deleted({ name: sandbox.sandbox_name })),
          explanation: disruptsCmft
            ? messages.admin_cmft_confirm_delete_sandbox_cmft_desc({
                name: sandbox.sandbox_name,
              })
            : messages.admin_cmft_confirm_delete_sandbox_desc({
                name: sandbox.sandbox_name,
              }),
          keyPrefix: `cmft:delete-sandbox:${sandbox.id}`,
          title: messages.admin_cmft_confirm_delete_sandbox_title(),
          typed: sandbox.sandbox_name,
        });
      }),
    requestCreatePool: (input, onDone) =>
      command({
        call: (cmd) => api.createCmftPool(input, cmd),
        done: (pool) =>
          Effect.gen(function* () {
            yield* notify(messages.admin_cmft_pool_created({ name: pool.name }));
            yield* Effect.sync(onDone);
          }),
        keyPrefix: "cmft:create-pool",
        title: messages.admin_cmft_new_pool(),
      }),
    requestDeletePool: (pool) =>
      command({
        call: (cmd) => api.deleteCmftPool(pool.id, cmd),
        destructive: true,
        done: () => notify(messages.admin_cmft_pool_deleted({ name: pool.name })),
        explanation: messages.admin_cmft_confirm_delete_pool_desc({ name: pool.name }),
        keyPrefix: `cmft:delete-pool:${pool.id}`,
        title: messages.admin_cmft_confirm_delete_pool_title(),
        typed: pool.name,
      }),
    requestCreateAccount: (request, onDone) =>
      command({
        call: (cmd) =>
          Effect.gen(function* () {
            const poolId = yield* resolvePoolId(
              request.input.provider,
              request.poolId,
              cmd
            );
            return yield* api
              .createCmftAccount(poolId, request.input, cmd)
              .pipe(Effect.tapError(() => reloadPools));
          }),
        done: (account) =>
          Effect.gen(function* () {
            yield* notify(
              messages.admin_cmft_account_created({ label: account.label })
            );
            yield* Effect.sync(onDone);
          }),
        explanation: request.targetSwarmName
          ? messages.admin_cmft_confirm_add_and_assign_desc({
              label: request.input.label,
              target: request.targetSwarmName,
            })
          : messages.admin_cmft_confirm_add_account_desc({
              label: request.input.label,
            }),
        keyPrefix: `cmft:add-account:${request.input.provider}`,
        title: messages.admin_cmft_add_account(),
      }),
    requestSetAccountEnabled: (account, enabled) =>
      Effect.gen(function* () {
        const current = yield* SubscriptionRef.get(state);
        const disruptsCmft = !enabled && disruptsLastCmftAccount(current, account);
        yield* command({
          call: (cmd) => api.updateCmftAccount(account.id, { enabled }, cmd),
          changes: [
            {
              label: messages.admin_cmft_col_enabled(),
              before: account.enabled
                ? messages.admin_cmft_enabled()
                : messages.admin_cmft_disabled(),
              after: enabled
                ? messages.admin_cmft_enabled()
                : messages.admin_cmft_disabled(),
            },
          ],
          destructive: !enabled,
          done: (updated) =>
            notify(messages.admin_cmft_account_updated({ label: updated.label })),
          ...(disruptsCmft
            ? {
                explanation: messages.admin_cmft_confirm_disable_cmft_desc({
                  label: account.label,
                }),
              }
            : {}),
          keyPrefix: `cmft:enabled:${account.id}`,
          title: enabled ? messages.admin_cmft_enable() : messages.admin_cmft_disable(),
        });
      }),
    requestAssignAccount: (account, sandboxId, onDone) =>
      Effect.gen(function* () {
        const current = yield* SubscriptionRef.get(state);
        const disruptsCmft = disruptsLastCmftAccount(current, account, sandboxId);
        yield* command({
          call: (cmd) => api.assignCmftAccount(account.id, sandboxId, cmd),
          ...(disruptsCmft ? { destructive: true } : {}),
          done: (updated) =>
            Effect.gen(function* () {
              yield* notify(
                sandboxId
                  ? messages.admin_cmft_account_updated({ label: updated.label })
                  : messages.admin_cmft_unassigned_notice({ label: updated.label })
              );
              yield* Effect.sync(onDone);
            }),
          explanation: disruptsCmft
            ? messages.admin_cmft_confirm_unassign_cmft_desc({ label: account.label })
            : sandboxId
              ? messages.admin_cmft_confirm_assign_desc({ label: account.label })
              : messages.admin_cmft_confirm_unassign_desc({ label: account.label }),
          keyPrefix: `cmft:assign:${account.id}`,
          title: sandboxId
            ? messages.admin_cmft_assign_title()
            : messages.admin_cmft_unassign(),
        });
      }),
    requestRotateAccount: (account, input, onDone) =>
      command({
        call: (cmd) => api.updateCmftAccount(account.id, input, cmd),
        done: (updated) =>
          Effect.gen(function* () {
            yield* notify(
              messages.admin_cmft_account_rotated({ label: updated.label })
            );
            yield* Effect.sync(onDone);
          }),
        keyPrefix: `cmft:rotate:${account.id}`,
        title: messages.admin_cmft_rotate_title(),
      }),
    requestRefreshAccount: (account) =>
      command({
        call: (cmd) => api.refreshCmftAccount(account.id, cmd),
        done: () =>
          notify(
            messages.admin_cmft_account_refresh_dispatched({ label: account.label })
          ),
        keyPrefix: `cmft:refresh:${account.id}`,
        title: messages.admin_cmft_confirm_refresh_title({ label: account.label }),
      }),
    requestDeleteAccount: (account) =>
      Effect.gen(function* () {
        const current = yield* SubscriptionRef.get(state);
        const disruptsCmft = disruptsLastCmftAccount(current, account);
        yield* command({
          call: (cmd) => api.deleteCmftAccount(account.id, cmd),
          destructive: true,
          done: () =>
            notify(messages.admin_cmft_account_deleted({ label: account.label })),
          explanation: disruptsCmft
            ? messages.admin_cmft_confirm_delete_account_cmft_desc({
                label: account.label,
              })
            : messages.admin_cmft_confirm_delete_account_desc({
                label: account.label,
              }),
          keyPrefix: `cmft:delete-account:${account.id}`,
          title: messages.admin_cmft_confirm_delete_account_title(),
          typed: account.label,
        });
      }),
  };

  return model;
});
