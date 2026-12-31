import * as Models from "./modelControlSchemas";
// The Admin API as an Effect service. Each request is made for the signed-in lease (adminSession.ts): it carries the
// lease's session headers and is stopped (failing `AdminSessionClosed`) when the lease ends. A refusal fails
// `AdminApiError` with the server's status and code; a 401, or a 409 naming the session, also goes back to the auth
// service. A success is decoded through its schema (adminSchemas.ts): a strict endpoint rejects undeclared fields, a
// lenient one drops them. Interrupting a request aborts its fetch.
import { Context, Deferred, Effect, Layer, Option, Schema } from "effect";
import {
  AdminApiError,
  AdminFetch,
  AdminNetworkError,
  AdminResponseError,
  AdminSessionClosed,
  errorCode,
  type AdminRequestError,
} from "./adminHttp";
import * as S from "./adminSchemas";
import { AdminSession as AdminSessionLease, sessionHeaders } from "./adminSession";

export {
  AdminApiError,
  AdminNetworkError,
  AdminResponseError,
  AdminSessionClosed,
  type AdminRequestError,
} from "./adminHttp";
import { messages } from "@comma/i18n";

export type AdminUser = typeof S.AdminUser.Type;
export type AdminLoginMethod = NonNullable<AdminUser["login_methods"]>[number];
export type AdminSession = typeof S.AdminSession.Type;

export interface AdminSessionFilters {
  status: "active" | "expired" | "revoked" | "all";
  clientKind:
    | "all"
    | "unknown"
    | "web"
    | "electron"
    | "android"
    | "ios"
    | "watch"
    | "api"
    | "ssh";
  sort: "last_seen_at" | "created_at";
}
export type AdminAuditEvent = typeof S.AdminAuditEvent.Type;
export type AdminLookup = typeof S.AdminLookup.Type;
export type AdminLookupResult = AdminLookup["data"][number];
export type AdminUserStats = typeof S.AdminUserStats.Type;
export type AdminOrganizationRef = typeof S.AdminOrganizationRef.Type;
export type AdminOrganization = typeof S.AdminOrganizationListItem.Type;
export type AdminOrganizationDetail = typeof S.AdminOrganizationDetail.Type;
export type AdminOrganizationPoolGrant = typeof S.AdminOrganizationPoolGrant.Type;
export type AdminOrganizationPoolVoid = typeof S.AdminOrganizationPoolVoid.Type;
export type AdminTeamWorkspacesVisibility = typeof S.AdminTeamWorkspacesVisibility.Type;
export type AdminOrganizationSandboxes = typeof S.AdminOrganizationSandboxes.Type;
export type AdminOrganizationSandbox = AdminOrganizationSandboxes["workloads"][number];
export type AdminOrganizationAlwaysOnLimit =
  typeof S.AdminOrganizationAlwaysOnLimit.Type;
export type AdminOrganizationMaxSandboxes = typeof S.AdminOrganizationMaxSandboxes.Type;
export type AdminOrganizationSandboxRelease =
  typeof S.AdminOrganizationSandboxRelease.Type;

/** The Organization's always-on seats, written only at the revision the operator read. */
export interface SetOrganizationAlwaysOnLimitInput extends AdminCommandMetadata {
  expectedRevision: number;
  limit: number;
}

/** The Organization's live sandbox limit; null puts the deployment default back. */
export interface SetOrganizationMaxSandboxesInput extends AdminCommandMetadata {
  limit: number | null;
}

/** A monthly Team Workspace pool grant: the business intent only; the server derives the credits and account. */
export interface GrantOrganizationPoolInput extends AdminCommandMetadata {
  months: number;
  seats: number;
  /** The first UTC calendar month, `YYYY-MM`. */
  startMonth: string;
}

/** What a page of the Audit log is narrowed to; each filter is optional. */
export interface AdminAuditFilters {
  readonly action?: string;
  readonly actorEmail?: string;
  readonly targetId?: string;
  readonly targetType?: string;
}
export type AdminPackageVersion = typeof S.AdminPackageVersion.Type;
export type AdminRedeemCode = typeof S.AdminRedeemCode.Type;
export type AdminRedemption = typeof S.AdminRedemption.Type;
export type AdminSupportSession = typeof S.AdminSupportSession.Type;
export type AdminWorkspaceResult = typeof S.AdminWorkspaceResult.Type;
export type AdminWorkspaceBilling = typeof S.AdminWorkspaceBilling.Type;
export type AdminWorkspaceSignalNumber = typeof S.AdminWorkspaceSignalNumber.Type;
export type AdminWorkspaceSandboxLimit = typeof S.AdminWorkspaceSandboxLimit.Type;
export type AdminWorkspaceAlwaysOn = typeof S.AdminWorkspaceAlwaysOn.Type;
export type AdminWorkspaceAlwaysOnLimit = typeof S.AdminWorkspaceAlwaysOnLimit.Type;
export type AdminWorkspaceAlwaysOnRelease = typeof S.AdminWorkspaceAlwaysOnRelease.Type;
export type AdminWorkspaceAgentRole = typeof S.AdminWorkspaceAgentRole.Type;
export type AdminWorkspaceAgentModel = typeof S.AdminWorkspaceAgentModel.Type;
export type AdminWorkspaceAgentModelChange =
  typeof S.AdminWorkspaceAgentModelChange.Type;
export type AdminWorkspacePlatformModel = typeof S.AdminWorkspacePlatformModel.Type;
export type AdminWorkspaceAgentModels = typeof S.AdminWorkspaceAgentModels.Type;
export type AdminRedemptionResult = typeof S.AdminRedemptionResult.Type;
export type AdminManualGrantResult = typeof S.AdminManualGrantResult.Type;
export type AdminOauthClient = typeof S.AdminOauthClient.Type;
export type AdminOauthClientCreation = typeof S.AdminOauthClientCreation.Type;
export type AdminOauthClientSecret = typeof S.AdminOauthClientSecret.Type;
export type AgentVmmOverview = typeof S.AgentVmmOverview.Type;
export type AgentVmmNode = typeof S.AgentVmmNode.Type;
export type AgentVmmEnvironment = typeof S.AgentVmmEnvironment.Type;
export type AgentVmmCommandResult = typeof S.AgentVmmCommandResult.Type;
export type CmftExecutionMode = typeof S.CmftExecutionMode.Type;
export type CmftSandbox = typeof S.CmftSandbox.Type;
export type CmftProject = typeof S.CmftProject.Type;
export type CmftWorkspaceMode = typeof S.CmftWorkspaceMode.Type;
export type CmftBoundWorkspace = typeof S.CmftBoundWorkspace.Type;
export type CmftWorkspaceDevice = typeof S.CmftWorkspaceDevice.Type;
export type CmftWorkspaceList = typeof S.CmftWorkspaceList.Type;
export type CmftQuotaWindow = typeof S.CmftQuotaWindow.Type;
export type CmftAccountQuota = typeof S.CmftAccountQuota.Type;
export type CmftSubscriptionAccount = typeof S.CmftSubscriptionAccountView.Type;
export type CmftSubscriptionPool = typeof S.CmftSubscriptionPoolView.Type;
export interface CmftPoolsSnapshot {
  readonly accounts: ReadonlyArray<CmftSubscriptionAccount>;
  readonly pools: ReadonlyArray<CmftSubscriptionPool>;
}
export type CmftRefreshAccountResult = typeof S.CmftRefreshAccountResult.Type;
export type CmftSandboxAction = "start" | "stop" | "restart" | "sync";
export type FreeRouterPolicy = typeof S.FreeRouterPolicy.Type;
export type GuestModePolicy = typeof S.GuestModePolicy.Type;
export type GuestModeSettings = Pick<
  GuestModePolicy,
  | "enabled"
  | "daily_creation_limit"
  | "tenant_concurrency"
  | "session_ttl_seconds"
  | "pow_difficulty"
  | "revision"
  | "im_enabled"
  | "imessage_guest_enabled"
  | "telegram_guest_enabled"
  | "im_pause_existing_when_disabled"
  | "telegram_require_entry_token"
  | "im_daily_creation_limit"
  | "im_hourly_creation_limit"
  | "im_trial_credits"
  | "telegram_trial_credits"
  | "telegram_verified_trial_credits"
  | "telegram_premium_trial_credits"
  | "imessage_daily_budget_credits"
  | "telegram_daily_budget_credits"
  | "telegram_verified_daily_budget_credits"
>;
export type AgentVmmAction =
  | "retry_agent_vmm_install"
  | "enable_agent_vmm_registration"
  | "disable_agent_vmm_registration"
  | "revoke_agent_vmm_registration"
  | "drain_compute_environment"
  | "revoke_compute_environment"
  | "create_shell_workload";
export type AdminRedeemCodeCreation =
  | { kind: "created"; record: AdminRedeemCode & { code: string } }
  | { kind: "recovered_redacted"; record: AdminRedeemCode };

export interface AdminCommandMetadata {
  confirmation: string;
  idempotencyKey: string;
  reason: string;
}

export interface CreateAdminUserInput extends AdminCommandMetadata {
  adminAccess?: "allow" | "deny";
  email: string;
  name?: string;
  status?: "active" | "disabled";
}

export interface UpdateAdminUserInput extends AdminCommandMetadata {
  reviewLoginCode?: string | null;
  name?: string;
  status?: "active" | "disabled";
}

export interface CreateSupportSessionInput extends AdminCommandMetadata {
  budget: number;
  conversationId?: string;
  expiresInSeconds: number;
  toolAllowlist?: string[];
  workspaceId?: string;
}

export interface CreateRedeemCodeInput extends AdminCommandMetadata {
  code?: string;
  expiresAt?: string;
  maxRedemptions?: number;
  packageCode: string;
  packageVersion: string;
  perAccountLimit?: number;
}

export interface ApplyRedeemCodeInput extends AdminCommandMetadata {
  billingAccountId: string;
  codeId: string;
  productOwnerId: string;
  productOwnerType: "workspace";
}

export interface IssueWorkspaceCreditsInput extends AdminCommandMetadata {
  expiresAt: string;
  packageCode: string;
  packageVersion: string;
}

export interface CreateOauthClientInput extends AdminCommandMetadata {
  confidential: boolean;
  /** A first-party AFK app: no consent page, reserved names, up to 16 redirect URIs. */
  firstParty: boolean;
  name: string;
  redirectUris: string[];
}

/** A catalog model an admin chooses for an agent. */
export interface AdminWorkspaceModelChoice {
  kind: "catalog";
  model: string;
}

export interface UpdateWorkspaceAgentModelInput extends AdminCommandMetadata {
  /** The chosen model; null follows the platform model of the role. */
  model: AdminWorkspaceModelChoice | null;
}

export interface AdminRedeemTarget {
  /** The account's email (or id without one), when the operator chose the account in the drawer. */
  accountLabel?: string;
  billingAccountId: string;
  productOwnerId: string;
  productOwnerType: "workspace";
  workspaceName?: string;
}

export interface AdminPage<T> {
  data: ReadonlyArray<T>;
  hasMore: boolean;
  nextCursor?: string;
}

/** An audited CMFT command: the operator's reason and the key its retries share. */
export interface CmftCommand {
  readonly idempotencyKey: string;
  readonly reason: string;
}

export interface CreateCmftSandboxInput {
  readonly image?: string;
  readonly size?: string;
}

export type CmftAuthKind = "oauth_token" | "api_key" | "session_json";

export interface CreateCmftAccountInput {
  readonly authKind: CmftAuthKind;
  readonly credential: string;
  readonly enabled?: boolean;
  readonly label: string;
  readonly provider: string;
  readonly sandboxId?: string;
}

export interface UpdateCmftAccountInput {
  readonly authKind?: CmftAuthKind;
  readonly credential?: string;
  readonly enabled?: boolean;
  readonly label?: string;
}

type Request<A> = Effect.Effect<A, AdminRequestError>;

export interface AdminApiShape extends HostedModelsApiShape, ModelControlApi {
  listCmftProjects(options?: { orgId?: string }): Request<ReadonlyArray<CmftProject>>;
  getCmftProject(projectId: string): Request<CmftProject>;
  setCmftProjectMode(
    projectId: string,
    input: {
      cmftConfig?: Readonly<Record<string, unknown>>;
      executionMode: CmftExecutionMode;
      force?: boolean;
    },
    command: CmftCommand
  ): Request<CmftProject>;
  createCmftSandbox(
    projectId: string,
    input: CreateCmftSandboxInput,
    command: CmftCommand
  ): Request<CmftSandbox>;
  controlCmftSandbox(
    sandboxId: string,
    action: CmftSandboxAction,
    command: CmftCommand
  ): Request<CmftSandbox>;
  deleteCmftSandbox(sandboxId: string, command: CmftCommand): Request<CmftSandbox>;
  listCmftWorkspaces(projectId: string): Request<CmftWorkspaceList>;
  /** A new one-time connect line (`comma <server> <token>`); it holds a secret, so callers keep it out of URLs and logs. */
  createCmftWorkspaceConnectLine(
    projectId: string,
    command: CmftCommand
  ): Request<string>;
  bindCmftWorkspace(
    projectId: string,
    input: { deviceId: string; mode: CmftWorkspaceMode },
    command: CmftCommand
  ): Request<CmftProject>;
  setCmftWorkspaceMode(
    projectId: string,
    mode: CmftWorkspaceMode,
    command: CmftCommand
  ): Request<CmftProject>;
  unbindCmftWorkspace(projectId: string, command: CmftCommand): Request<CmftProject>;
  readonly listCmftPools: Request<CmftPoolsSnapshot>;
  createCmftPool(
    input: { description?: string; name: string; provider: string },
    command: CmftCommand
  ): Request<CmftSubscriptionPool>;
  updateCmftPool(
    poolId: string,
    input: { description?: string; name?: string },
    command: CmftCommand
  ): Request<CmftSubscriptionPool>;
  deleteCmftPool(poolId: string, command: CmftCommand): Request<void>;
  createCmftAccount(
    poolId: string,
    input: CreateCmftAccountInput,
    command: CmftCommand
  ): Request<CmftSubscriptionAccount>;
  updateCmftAccount(
    accountId: string,
    input: UpdateCmftAccountInput,
    command: CmftCommand
  ): Request<CmftSubscriptionAccount>;
  assignCmftAccount(
    accountId: string,
    sandboxId: string | null,
    command: CmftCommand
  ): Request<CmftSubscriptionAccount>;
  refreshCmftAccount(
    accountId: string,
    command: CmftCommand
  ): Request<CmftRefreshAccountResult>;
  deleteCmftAccount(accountId: string, command: CmftCommand): Request<void>;
  readonly getFreeRouterModels: Request<FreeRouterPolicy>;
  updateFreeRouterModels(
    policy: FreeRouterPolicy,
    metadata: AdminCommandMetadata
  ): Request<FreeRouterPolicy>;
  readonly getGuestMode: Request<GuestModePolicy>;
  updateGuestMode(
    settings: GuestModeSettings,
    metadata: AdminCommandMetadata
  ): Request<GuestModePolicy>;
  createGuestTenant(
    revision: number,
    metadata: AdminCommandMetadata
  ): Request<GuestModePolicy>;
  executeAgentVmmCommand(
    tenantId: string,
    action: AgentVmmAction,
    targetId: string,
    expectedRevision: number,
    metadata: AdminCommandMetadata
  ): Request<AgentVmmCommandResult>;
  getAgentVmmNode(tenantId: string, registrationId: string): Request<AgentVmmNode>;
  getAgentVmmOverview(tenantId: string): Request<AgentVmmOverview>;
  listAgentVmmNodes(
    tenantId: string,
    options?: { cursor?: string; limit?: number }
  ): Request<AdminPage<AgentVmmNode>>;
  applyRedeemCode(input: ApplyRedeemCodeInput): Request<AdminRedemptionResult>;
  createOauthClient(input: CreateOauthClientInput): Request<AdminOauthClientCreation>;
  createRedeemCode(input: CreateRedeemCodeInput): Request<AdminRedeemCodeCreation>;
  createSupportSession(
    userId: string,
    input: CreateSupportSessionInput
  ): Request<AdminSupportSession>;
  createUser(input: CreateAdminUserInput): Request<AdminUser>;
  disableOauthClient(
    id: string,
    metadata: AdminCommandMetadata
  ): Request<AdminOauthClient>;
  disableRedeemCode(
    id: string,
    metadata: AdminCommandMetadata
  ): Request<AdminRedeemCode>;
  ensureDefaultWorkspace(
    userId: string,
    metadata: AdminCommandMetadata
  ): Request<AdminWorkspaceResult>;
  getUser(id: string): Request<AdminUser>;
  getUserWorkspaceBilling(id: string): Request<AdminWorkspaceBilling>;
  getUserWorkspaceSignalNumber(userId: string): Request<AdminWorkspaceSignalNumber>;
  /** Sets the Workspace's own Signal number; an empty `number` uses the platform number. */
  updateUserWorkspaceSignalNumber(
    userId: string,
    input: AdminCommandMetadata & { number: string }
  ): Request<AdminWorkspaceSignalNumber>;
  getUserWorkspaceSandboxLimit(userId: string): Request<AdminWorkspaceSandboxLimit>;
  /** Sets the Workspace's own coding sandbox limit; null uses the deployment default. */
  updateUserWorkspaceSandboxLimit(
    userId: string,
    input: AdminCommandMetadata & { maxSandboxes: number | null }
  ): Request<AdminWorkspaceSandboxLimit>;
  getUserWorkspaceAlwaysOn(userId: string): Request<AdminWorkspaceAlwaysOn>;
  setUserWorkspaceAlwaysOnLimit(
    userId: string,
    input: SetOrganizationAlwaysOnLimitInput
  ): Request<AdminWorkspaceAlwaysOnLimit>;
  releaseUserWorkspaceAlwaysOn(
    userId: string,
    workloadId: string,
    metadata: AdminCommandMetadata
  ): Request<AdminWorkspaceAlwaysOnRelease>;
  getUserWorkspaceAgentModels(id: string): Request<AdminWorkspaceAgentModels>;
  issueUserWorkspaceCredits(
    userId: string,
    input: IssueWorkspaceCreditsInput
  ): Request<AdminManualGrantResult>;
  updateUserWorkspaceAgentModel(
    userId: string,
    role: AdminWorkspaceAgentRole,
    input: UpdateWorkspaceAgentModelInput
  ): Request<AdminWorkspaceAgentModelChange>;
  listAuditEvents(
    options?: {
      cursor?: string;
      limit?: number;
    } & AdminAuditFilters
  ): Request<AdminPage<AdminAuditEvent>>;
  lookup(query: string): Request<AdminLookup>;
  listOrganizations(options?: {
    cursor?: string;
    limit?: number;
    query?: string;
  }): Request<AdminPage<AdminOrganization>>;
  getOrganization(orgId: string): Request<AdminOrganizationDetail>;
  grantOrganizationPool(
    orgId: string,
    input: GrantOrganizationPoolInput
  ): Request<AdminOrganizationPoolGrant>;
  voidOrganizationPoolGrant(
    orgId: string,
    grantCommandId: string,
    metadata: AdminCommandMetadata
  ): Request<AdminOrganizationPoolVoid>;
  getOrganizationSandboxes(orgId: string): Request<AdminOrganizationSandboxes>;
  setOrganizationAlwaysOnLimit(
    orgId: string,
    input: SetOrganizationAlwaysOnLimitInput
  ): Request<AdminOrganizationAlwaysOnLimit>;
  setOrganizationMaxSandboxes(
    orgId: string,
    input: SetOrganizationMaxSandboxesInput
  ): Request<AdminOrganizationMaxSandboxes>;
  releaseOrganizationAlwaysOnSandbox(
    orgId: string,
    workloadId: string,
    metadata: AdminCommandMetadata
  ): Request<AdminOrganizationSandboxRelease>;
  readonly getUserStats: Request<AdminUserStats>;
  readonly listOauthClients: Request<ReadonlyArray<AdminOauthClient>>;
  readonly listPackageVersions: Request<ReadonlyArray<AdminPackageVersion>>;
  readonly listWorkspaceCreditPackageVersions: Request<
    ReadonlyArray<AdminPackageVersion>
  >;
  listRedeemCodes(options?: {
    limit?: number;
  }): Request<ReadonlyArray<AdminRedeemCode>>;
  listRedemptions(options: {
    limit?: number;
    redeemCodeId: string;
  }): Request<ReadonlyArray<AdminRedemption>>;
  listUserSessions(
    userId: string,
    options?: { cursor?: string; limit?: number } & Partial<AdminSessionFilters>
  ): Request<AdminPage<AdminSession>>;
  listUsers(options?: {
    cursor?: string;
    email?: string;
    limit?: number;
    query?: string;
  }): Request<AdminPage<AdminUser>>;
  setAdminAccess(
    userId: string,
    decision: "allow" | "deny",
    metadata: AdminCommandMetadata
  ): Request<AdminUser>;
  revokeAllUserSessions(
    userId: string,
    metadata: AdminCommandMetadata
  ): Request<{ readonly revoked_count: number }>;
  rotateOauthClientSecret(
    id: string,
    metadata: AdminCommandMetadata
  ): Request<AdminOauthClientSecret>;
  revokeUserSession(
    userId: string,
    sessionId: string,
    metadata: AdminCommandMetadata
  ): Request<{ readonly revoked: true; readonly session_id: string }>;
  enableOauthClient(
    id: string,
    metadata: AdminCommandMetadata
  ): Request<AdminOauthClient>;
  updateUser(userId: string, input: UpdateAdminUserInput): Request<AdminUser>;
}

export class AdminApi extends Context.Service<AdminApi, AdminApiShape>()(
  "admin/AdminApi"
) {}

type Excess = "error" | "ignore";

interface Endpoint<A> {
  readonly body?: unknown;
  /** `error`: a field the schema does not declare fails the answer. `ignore`: it is dropped. */
  readonly excess: Excess;
  readonly method?: "DELETE" | "GET" | "PATCH" | "POST" | "PUT";
  readonly path: string;
  readonly schema: Schema.Decoder<A>;
}

const sessionRefusalCodes = new Set([
  "session_changed",
  "session_product_lease_unavailable",
]);

export const AdminApiLive = Layer.effect(
  AdminApi,
  Effect.gen(function* () {
    const http = yield* AdminFetch;
    const session = yield* AdminSessionLease;

    const request = <A>(endpoint: Endpoint<A>): Request<A> =>
      Effect.gen(function* () {
        const lease = yield* session.lease;
        if (!lease) {
          return yield* new AdminSessionClosed({
            message: messages.admin_no_session(),
          });
        }
        const headers: Record<string, string> = {
          accept: "application/json",
          ...sessionHeaders(lease.sessionId),
        };
        const answer = yield* http
          .send({
            ...(endpoint.body !== undefined ? { body: endpoint.body } : {}),
            headers,
            method: endpoint.method ?? "GET",
            path: endpoint.path,
          })
          .pipe(
            Effect.raceFirst(
              Deferred.await(lease.closed).pipe(
                Effect.andThen(
                  Effect.fail(
                    new AdminSessionClosed({ message: messages.admin_session_ended() })
                  )
                )
              )
            )
          );
        if (!answer.ok) {
          const code = errorCode(answer.body);
          if (answer.status === 401) {
            yield* session.refused(lease, 401);
          } else if (answer.status === 409 && code && sessionRefusalCodes.has(code)) {
            yield* session.refused(lease, 409);
          }
          return yield* new AdminApiError({
            code,
            message:
              code === "review_login_requires_admin_denial"
                ? messages.admin_review_code_denial_required()
                : code === "invalid_review_login_code"
                  ? messages.admin_review_code_invalid()
                  : code || `${answer.status} ${answer.statusText}`.trim(),
            status: answer.status,
          });
        }
        return yield* Schema.decodeUnknownEffect(endpoint.schema, {
          onExcessProperty: endpoint.excess,
        })(answer.body).pipe(
          Effect.mapError((error) => new AdminResponseError({ message: error.message }))
        );
      });

    const strict = <A>(
      path: string,
      schema: Schema.Decoder<A>,
      init: Omit<Endpoint<A>, "excess" | "path" | "schema"> = {}
    ) => request({ ...init, excess: "error", path, schema });
    const lenient = <A>(
      path: string,
      schema: Schema.Decoder<A>,
      init: Omit<Endpoint<A>, "excess" | "path" | "schema"> = {}
    ) => request({ ...init, excess: "ignore", path, schema });

    const packageVersions = (purpose?: "workspace_credit") =>
      Effect.suspend(() =>
        lenient(
          `/v1/comma/admin/billing/package-versions${queryString({ surface: "comma", purpose })}`,
          S.DataPage(S.AdminPackageVersion)
        ).pipe(Effect.map((value) => value.data))
      );

    const api: AdminApiShape = {
      listCmftProjects: (options = {}) =>
        allCmftPages(
          (offset) =>
            lenient(
              `/v1/comma/admin/cmft/projects${queryString({
                limit: cmftPageSize,
                offset,
                org_id: options.orgId,
              })}`,
              S.CmftProjectList
            ).pipe(
              Effect.map((list) => ({ hasMore: list.has_more, items: list.projects }))
            ),
          (project) => project.project_id
        ),
      getCmftProject: (projectId) =>
        lenient(`${cmftProject(projectId)}`, S.CmftProject),
      setCmftProjectMode: (projectId, input, command) =>
        lenient(`${cmftProject(projectId)}/mode`, S.CmftProject, {
          body: {
            ...cmftCommandBody(command, `cmft-set-project-mode:${projectId}`),
            ...(input.cmftConfig !== undefined
              ? { cmft_config: input.cmftConfig }
              : {}),
            execution_mode: input.executionMode,
            ...(input.force !== undefined ? { force: input.force } : {}),
          },
          method: "PUT",
        }),
      createCmftSandbox: (projectId, input, command) =>
        lenient(`${cmftProject(projectId)}/sandboxes`, S.CmftSandbox, {
          body: {
            ...cmftCommandBody(command, `cmft-create-sandbox:${projectId}`),
            ...(input.image ? { image: input.image } : {}),
            ...(input.size ? { size: input.size } : {}),
          },
          method: "POST",
        }),
      controlCmftSandbox: (sandboxId, action, command) =>
        lenient(`${cmftSandbox(sandboxId)}/${action}`, S.CmftSandbox, {
          body: cmftCommandBody(command, `cmft-${action}-sandbox:${sandboxId}`),
          method: "POST",
        }),
      deleteCmftSandbox: (sandboxId, command) =>
        lenient(cmftSandbox(sandboxId), S.CmftSandbox, {
          body: cmftCommandBody(command, `cmft-delete-sandbox:${sandboxId}`),
          method: "DELETE",
        }),
      listCmftWorkspaces: (projectId) =>
        lenient(`${cmftProject(projectId)}/workspaces`, S.CmftWorkspaceList),
      createCmftWorkspaceConnectLine: (projectId, command) =>
        lenient(
          `${cmftProject(projectId)}/workspaces/connect_line`,
          S.CmftConnectLine,
          {
            body: cmftCommandBody(
              command,
              `cmft-create-workspace-connect-line:${projectId}`
            ),
            method: "POST",
          }
        ).pipe(Effect.map((line) => line.command)),
      bindCmftWorkspace: (projectId, input, command) =>
        lenient(`${cmftProject(projectId)}/workspace`, S.CmftProject, {
          body: {
            ...cmftCommandBody(command, `cmft-bind-workspace:${projectId}`),
            device_id: input.deviceId,
            mode: input.mode,
          },
          method: "PUT",
        }),
      setCmftWorkspaceMode: (projectId, mode, command) =>
        lenient(`${cmftProject(projectId)}/workspace/mode`, S.CmftProject, {
          body: {
            ...cmftCommandBody(command, `cmft-set-workspace-mode:${projectId}`),
            mode,
          },
          method: "PUT",
        }),
      unbindCmftWorkspace: (projectId, command) =>
        lenient(`${cmftProject(projectId)}/workspace`, S.CmftProject, {
          body: cmftCommandBody(command, `cmft-unbind-workspace:${projectId}`),
          method: "DELETE",
        }),
      listCmftPools: Effect.suspend(() =>
        allCmftPages(
          (offset) =>
            lenient(
              `/v1/comma/admin/cmft/pools${queryString({ limit: cmftPageSize, offset })}`,
              S.CmftPoolList
            ).pipe(
              Effect.map((list) => ({ hasMore: list.has_more, items: list.pools }))
            ),
          (pool) => pool.id
        ).pipe(
          Effect.map((pools) => ({
            accounts: pools.flatMap((pool) => (pool.accounts ?? []).map(cmftAccount)),
            pools: pools.map(
              ({ accounts: _accounts, ...pool }): CmftSubscriptionPool => pool
            ),
          }))
        )
      ),
      createCmftPool: (input, command) =>
        lenient("/v1/comma/admin/cmft/pools", S.CmftSubscriptionPool, {
          body: {
            ...cmftCommandBody(command, "cmft-create-pool"),
            ...(input.description ? { description: input.description } : {}),
            name: input.name,
            provider: input.provider,
          },
          method: "POST",
        }),
      updateCmftPool: (poolId, input, command) =>
        lenient(cmftPool(poolId), S.CmftSubscriptionPool, {
          body: {
            ...cmftCommandBody(command, `cmft-update-pool:${poolId}`),
            ...(input.description !== undefined
              ? { description: input.description }
              : {}),
            ...(input.name !== undefined ? { name: input.name } : {}),
          },
          method: "PATCH",
        }),
      deleteCmftPool: (poolId, command) =>
        lenient(cmftPool(poolId), S.CmftOkResult, {
          body: cmftCommandBody(command, `cmft-delete-pool:${poolId}`),
          method: "DELETE",
        }).pipe(Effect.asVoid),
      createCmftAccount: (poolId, input, command) =>
        lenient(`${cmftPool(poolId)}/accounts`, S.CmftSubscriptionAccount, {
          body: {
            ...cmftCommandBody(command, `cmft-add-account:${poolId}`),
            auth_kind: input.authKind,
            credential: input.credential,
            ...(input.enabled !== undefined ? { enabled: input.enabled } : {}),
            label: input.label,
            provider: input.provider,
            ...(input.sandboxId ? { sandbox_id: input.sandboxId } : {}),
          },
          method: "POST",
        }).pipe(Effect.map(cmftAccount)),
      updateCmftAccount: (accountId, input, command) =>
        lenient(cmftAccountPath(accountId), S.CmftSubscriptionAccount, {
          body: {
            ...cmftCommandBody(command, `cmft-update-account:${accountId}`),
            ...(input.authKind !== undefined ? { auth_kind: input.authKind } : {}),
            ...(input.credential !== undefined ? { credential: input.credential } : {}),
            ...(input.enabled !== undefined ? { enabled: input.enabled } : {}),
            ...(input.label !== undefined ? { label: input.label } : {}),
          },
          method: "PATCH",
        }).pipe(Effect.map(cmftAccount)),
      assignCmftAccount: (accountId, sandboxId, command) =>
        lenient(`${cmftAccountPath(accountId)}/assign`, S.CmftSubscriptionAccount, {
          body: {
            ...cmftCommandBody(command, `cmft-assign-account:${accountId}`),
            sandbox_id: sandboxId,
          },
          method: "PUT",
        }).pipe(Effect.map(cmftAccount)),
      refreshCmftAccount: (accountId, command) =>
        lenient(`${cmftAccountPath(accountId)}/refresh`, S.CmftRefreshAccountResult, {
          body: cmftCommandBody(command, `cmft-refresh-account:${accountId}`),
          method: "POST",
        }),
      deleteCmftAccount: (accountId, command) =>
        lenient(cmftAccountPath(accountId), S.CmftOkResult, {
          body: cmftCommandBody(command, `cmft-delete-account:${accountId}`),
          method: "DELETE",
        }).pipe(Effect.asVoid),
      executeAgentVmmCommand: (
        tenantId,
        action,
        targetId,
        expectedRevision,
        metadata
      ) =>
        strict(
          `/v1/comma/admin/compute/agent-vmm/commands/${encodeURIComponent(action)}/${encodeURIComponent(targetId)}`,
          S.AgentVmmCommandResult,
          {
            body: {
              ...commandBody(metadata),
              expected_revision: expectedRevision,
              tenant_id: tenantId,
            },
            method: "POST",
          }
        ),
      getAgentVmmNode: (tenantId, registrationId) =>
        lenient(
          `/v1/comma/admin/compute/agent-vmm/nodes/${encodeURIComponent(registrationId)}${queryString({ tenant_id: tenantId })}`,
          S.AgentVmmNode
        ),
      getAgentVmmOverview: (tenantId) =>
        lenient(
          `/v1/comma/admin/compute/agent-vmm/overview${queryString({ tenant_id: tenantId })}`,
          S.AgentVmmOverview
        ),
      listAgentVmmNodes: (tenantId, options = {}) =>
        strict(
          `/v1/comma/admin/compute/agent-vmm/nodes${queryString({
            cursor: options.cursor,
            limit: options.limit,
            tenant_id: tenantId,
          })}`,
          S.AgentVmmNodePage
        ).pipe(Effect.map(page)),
      applyRedeemCode: (input) =>
        lenient("/v1/comma/admin/billing/redeem-codes/apply", S.AdminRedemptionResult, {
          body: {
            billing_account_id: input.billingAccountId,
            confirmation: input.confirmation,
            id: input.codeId,
            idempotency_key: input.idempotencyKey,
            product_owner_id: input.productOwnerId,
            product_owner_type: input.productOwnerType,
            reason: input.reason,
          },
          method: "POST",
        }),
      createOauthClient: (input) =>
        strict("/v1/comma/admin/oauth-clients", S.AdminOauthClientCreation, {
          body: {
            ...commandBody(input),
            confidential: input.confidential,
            first_party: input.firstParty,
            name: input.name,
            redirect_uris: input.redirectUris,
          },
          method: "POST",
        }),
      createRedeemCode: (input) =>
        lenient("/v1/comma/admin/billing/redeem-codes", S.AdminRedeemCode, {
          body: {
            ...(input.code ? { code: input.code } : {}),
            confirmation: input.confirmation,
            ...(input.expiresAt ? { expires_at: input.expiresAt } : {}),
            idempotency_key: input.idempotencyKey,
            ...(input.maxRedemptions !== undefined
              ? { max_redemptions: input.maxRedemptions }
              : {}),
            package_code: input.packageCode,
            package_version: input.packageVersion,
            ...(input.perAccountLimit !== undefined
              ? { per_account_limit: input.perAccountLimit }
              : {}),
            reason: input.reason,
          },
          method: "POST",
        }).pipe(
          Effect.map(
            (record): AdminRedeemCodeCreation =>
              typeof record.code === "string"
                ? { kind: "created", record: { ...record, code: record.code } }
                : { kind: "recovered_redacted", record }
          )
        ),
      createSupportSession: (userId, input) =>
        lenient(`${user(userId)}/support-sessions`, S.AdminSupportSession, {
          body: {
            budget: input.budget,
            confirmation: input.confirmation,
            ...(input.conversationId ? { conversation_id: input.conversationId } : {}),
            expires_in_seconds: input.expiresInSeconds,
            idempotency_key: input.idempotencyKey,
            reason: input.reason,
            ...(input.toolAllowlist ? { tool_allowlist: input.toolAllowlist } : {}),
            ...(input.workspaceId ? { workspace_id: input.workspaceId } : {}),
          },
          method: "POST",
        }),
      createUser: (input) =>
        lenient("/v1/comma/admin/users", S.AdminUser, {
          body: {
            ...(input.adminAccess ? { admin_access: input.adminAccess } : {}),
            confirmation: input.confirmation,
            email: input.email,
            idempotency_key: input.idempotencyKey,
            ...(input.name ? { name: input.name } : {}),
            reason: input.reason,
            ...(input.status ? { status: input.status } : {}),
          },
          method: "POST",
        }),
      disableOauthClient: (id, metadata) =>
        strict(
          `/v1/comma/admin/oauth-clients/${encodeURIComponent(id)}/disable`,
          S.AdminOauthClient,
          { body: commandBody(metadata), method: "POST" }
        ),
      disableRedeemCode: (id, metadata) =>
        lenient(
          `/v1/comma/admin/billing/redeem-codes/${encodeURIComponent(id)}/disable`,
          S.AdminRedeemCode,
          { body: commandBody(metadata), method: "POST" }
        ),
      ensureDefaultWorkspace: (userId, metadata) =>
        lenient(`${user(userId)}/workspaces`, S.AdminWorkspaceResult, {
          body: commandBody(metadata),
          method: "POST",
        }),
      getUser: (id) => lenient(user(id), S.AdminUser),
      getUserWorkspaceBilling: (id) =>
        strict(`${user(id)}/workspaces`, S.AdminWorkspaceBilling),
      getUserWorkspaceSignalNumber: (userId) =>
        lenient(
          `${user(userId)}/workspaces/signal-number`,
          S.AdminWorkspaceSignalNumber
        ),
      updateUserWorkspaceSignalNumber: (userId, input) =>
        lenient(
          `${user(userId)}/workspaces/signal-number`,
          S.AdminWorkspaceSignalNumber,
          {
            body: { ...commandBody(input), number: input.number },
            method: "PUT",
          }
        ),
      getUserWorkspaceSandboxLimit: (userId) =>
        lenient(
          `${user(userId)}/workspaces/sandbox-limit`,
          S.AdminWorkspaceSandboxLimit
        ),
      updateUserWorkspaceSandboxLimit: (userId, input) =>
        lenient(
          `${user(userId)}/workspaces/sandbox-limit`,
          S.AdminWorkspaceSandboxLimit,
          {
            body: { ...commandBody(input), max_sandboxes: input.maxSandboxes },
            method: "PUT",
          }
        ),
      getUserWorkspaceAlwaysOn: (userId) =>
        lenient(`${user(userId)}/workspaces/always-on`, S.AdminWorkspaceAlwaysOn),
      setUserWorkspaceAlwaysOnLimit: (userId, input) =>
        lenient(
          `${user(userId)}/workspaces/always-on-limit`,
          S.AdminWorkspaceAlwaysOnLimit,
          {
            body: {
              ...commandBody(input),
              expected_revision: input.expectedRevision,
              limit: input.limit,
            },
            method: "PUT",
          }
        ),
      releaseUserWorkspaceAlwaysOn: (userId, workloadId, metadata) =>
        lenient(
          `${user(userId)}/workspaces/always-on/${encodeURIComponent(workloadId)}/release`,
          S.AdminWorkspaceAlwaysOnRelease,
          { body: commandBody(metadata), method: "POST" }
        ),
      getUserWorkspaceAgentModels: (id) =>
        lenient(`${user(id)}/workspaces/agent-models`, S.AdminWorkspaceAgentModels),
      issueUserWorkspaceCredits: (userId, input) =>
        strict(`${user(userId)}/workspace-credits`, S.AdminManualGrantResult, {
          body: {
            confirmation: input.confirmation,
            expires_at: input.expiresAt,
            idempotency_key: input.idempotencyKey,
            package_code: input.packageCode,
            package_version: input.packageVersion,
            reason: input.reason,
          },
          method: "POST",
        }),
      updateUserWorkspaceAgentModel: (userId, role, input) =>
        lenient(
          `${user(userId)}/workspaces/agent-models/${role}`,
          S.AdminWorkspaceAgentModelChange,
          {
            body: { ...commandBody(input), model: input.model },
            method: "PUT",
          }
        ),
      listAuditEvents: (options = {}) =>
        strict(
          `/v1/comma/admin/audit-events${queryString({
            action: options.action,
            actor_email: options.actorEmail,
            cursor: options.cursor,
            limit: options.limit,
            target_id: options.targetId,
            target_type: options.targetType,
          })}`,
          S.AdminAuditEventPage
        ).pipe(Effect.map(page)),
      lookup: (query) =>
        lenient(`/v1/comma/admin/lookup${queryString({ q: query })}`, S.AdminLookup),
      getUserStats: Effect.suspend(() =>
        lenient("/v1/comma/admin/stats/users", S.AdminUserStats)
      ),
      listOauthClients: Effect.suspend(() =>
        strict("/v1/comma/admin/oauth-clients", S.DataPage(S.AdminOauthClient)).pipe(
          Effect.map((value) => value.data)
        )
      ),
      getFreeRouterModels: Effect.suspend(() =>
        lenient("/v1/comma/admin/billing/free-router-models", S.FreeRouterPolicy)
      ),
      updateFreeRouterModels: (policy, metadata) =>
        lenient("/v1/comma/admin/billing/free-router-models", S.FreeRouterPolicy, {
          body: { ...policy, ...commandBody(metadata) },
          method: "PUT",
        }),
      getGuestMode: Effect.suspend(() =>
        lenient("/v1/comma/admin/guest-mode", S.GuestModePolicy)
      ),
      updateGuestMode: (settings, metadata) =>
        lenient("/v1/comma/admin/guest-mode", S.GuestModePolicy, {
          body: {
            enabled: settings.enabled,
            daily_creation_limit: settings.daily_creation_limit,
            tenant_concurrency: settings.tenant_concurrency,
            session_ttl_seconds: settings.session_ttl_seconds,
            pow_difficulty: settings.pow_difficulty,
            revision: settings.revision,
            ...(settings.im_enabled !== undefined
              ? { im_enabled: settings.im_enabled }
              : {}),
            ...(settings.imessage_guest_enabled !== undefined
              ? { imessage_guest_enabled: settings.imessage_guest_enabled }
              : {}),
            ...(settings.telegram_guest_enabled !== undefined
              ? { telegram_guest_enabled: settings.telegram_guest_enabled }
              : {}),
            ...(settings.im_pause_existing_when_disabled !== undefined
              ? {
                  im_pause_existing_when_disabled:
                    settings.im_pause_existing_when_disabled,
                }
              : {}),
            ...(settings.telegram_require_entry_token !== undefined
              ? { telegram_require_entry_token: settings.telegram_require_entry_token }
              : {}),
            ...(settings.im_daily_creation_limit !== undefined
              ? { im_daily_creation_limit: settings.im_daily_creation_limit }
              : {}),
            ...(settings.im_hourly_creation_limit !== undefined
              ? { im_hourly_creation_limit: settings.im_hourly_creation_limit }
              : {}),
            ...(settings.im_trial_credits !== undefined
              ? { im_trial_credits: settings.im_trial_credits }
              : {}),
            ...(settings.telegram_trial_credits !== undefined
              ? { telegram_trial_credits: settings.telegram_trial_credits }
              : {}),
            ...(settings.telegram_verified_trial_credits !== undefined
              ? {
                  telegram_verified_trial_credits:
                    settings.telegram_verified_trial_credits,
                }
              : {}),
            ...(settings.telegram_premium_trial_credits !== undefined
              ? {
                  telegram_premium_trial_credits:
                    settings.telegram_premium_trial_credits,
                }
              : {}),
            ...(settings.imessage_daily_budget_credits !== undefined
              ? {
                  imessage_daily_budget_credits: settings.imessage_daily_budget_credits,
                }
              : {}),
            ...(settings.telegram_daily_budget_credits !== undefined
              ? {
                  telegram_daily_budget_credits: settings.telegram_daily_budget_credits,
                }
              : {}),
            ...(settings.telegram_verified_daily_budget_credits !== undefined
              ? {
                  telegram_verified_daily_budget_credits:
                    settings.telegram_verified_daily_budget_credits,
                }
              : {}),
            ...commandBody(metadata),
          },
          method: "PUT",
        }),
      createGuestTenant: (revision, metadata) =>
        lenient("/v1/comma/admin/guest-mode/tenant", S.GuestModePolicy, {
          body: { revision, ...commandBody(metadata) },
          method: "POST",
        }),
      listPackageVersions: packageVersions(),
      listWorkspaceCreditPackageVersions: packageVersions("workspace_credit"),
      listRedeemCodes: (options = {}) =>
        lenient(
          `/v1/comma/admin/billing/redeem-codes${queryString({ limit: options.limit })}`,
          S.DataPage(S.AdminRedeemCode)
        ).pipe(Effect.map((value) => value.data)),
      listRedemptions: (options) =>
        lenient(
          `/v1/comma/admin/billing/redemptions${queryString({
            redeem_code_id: options.redeemCodeId,
            limit: options.limit,
          })}`,
          S.DataPage(S.AdminRedemption)
        ).pipe(Effect.map((value) => value.data)),
      listUserSessions: (userId, options = {}) =>
        strict(
          `${user(userId)}/sessions${queryString({
            cursor: options.cursor,
            limit: options.limit,
            status: options.status,
            client_kind: options.clientKind,
            sort: options.sort,
          })}`,
          S.AdminSessionPage
        ).pipe(Effect.map(page)),
      listOrganizations: (options = {}) =>
        lenient(
          `${organizationsRoot}${queryString({
            cursor: options.cursor,
            limit: options.limit,
            q: options.query,
          })}`,
          S.AdminOrganizationPage
        ).pipe(Effect.map(page)),
      getOrganization: (orgId) =>
        lenient(organization(orgId), S.AdminOrganizationDetail),
      grantOrganizationPool: (orgId, input) =>
        lenient(`${organization(orgId)}/pool-grants`, S.AdminOrganizationPoolGrant, {
          // The server refuses any other field: it derives the credits and the billing account itself.
          body: {
            ...commandBody(input),
            months: input.months,
            seats: input.seats,
            start_month: input.startMonth,
          },
          method: "POST",
        }),
      voidOrganizationPoolGrant: (orgId, grantCommandId, metadata) =>
        lenient(
          `${organization(orgId)}/pool-grants/${encodeURIComponent(grantCommandId)}/void`,
          S.AdminOrganizationPoolVoid,
          { body: commandBody(metadata), method: "POST" }
        ),
      getOrganizationSandboxes: (orgId) =>
        lenient(`${organization(orgId)}/sandboxes`, S.AdminOrganizationSandboxes),
      setOrganizationAlwaysOnLimit: (orgId, input) =>
        lenient(
          `${organization(orgId)}/sandboxes/always-on-limit`,
          S.AdminOrganizationAlwaysOnLimit,
          {
            body: {
              ...commandBody(input),
              expected_revision: input.expectedRevision,
              limit: input.limit,
            },
            method: "PUT",
          }
        ),
      setOrganizationMaxSandboxes: (orgId, input) =>
        lenient(
          `${organization(orgId)}/sandboxes/max-sandboxes`,
          S.AdminOrganizationMaxSandboxes,
          { body: { ...commandBody(input), limit: input.limit }, method: "PUT" }
        ),
      releaseOrganizationAlwaysOnSandbox: (orgId, workloadId, metadata) =>
        lenient(
          `${organization(orgId)}/sandboxes/always-on/${encodeURIComponent(workloadId)}/release`,
          S.AdminOrganizationSandboxRelease,
          { body: commandBody(metadata), method: "POST" }
        ),
      listUsers: (options = {}) =>
        lenient(
          `/v1/comma/admin/users${queryString({
            cursor: options.cursor,
            email: options.email,
            limit: options.limit,
            query: options.query,
          })}`,
          S.AdminUserPage
        ).pipe(Effect.map(page)),
      setAdminAccess: (userId, decision, metadata) =>
        lenient(`${user(userId)}/admin-access`, S.AdminUser, {
          body: { ...commandBody(metadata), decision },
          method: "PUT",
        }),
      revokeAllUserSessions: (userId, metadata) =>
        strict(`${user(userId)}/sessions/revoke-all`, S.RevokeAllSessionsResult, {
          body: commandBody(metadata),
          method: "POST",
        }),
      rotateOauthClientSecret: (id, metadata) =>
        strict(
          `/v1/comma/admin/oauth-clients/${encodeURIComponent(id)}/rotate-secret`,
          S.AdminOauthClientSecret,
          { body: commandBody(metadata), method: "POST" }
        ),
      revokeUserSession: (userId, sessionId, metadata) =>
        strict(
          `${user(userId)}/sessions/${encodeURIComponent(sessionId)}/revoke`,
          S.RevokeSessionResult,
          { body: commandBody(metadata), method: "POST" }
        ),
      enableOauthClient: (id, metadata) =>
        strict(
          `/v1/comma/admin/oauth-clients/${encodeURIComponent(id)}/enable`,
          S.AdminOauthClient,
          { body: commandBody(metadata), method: "POST" }
        ),
      updateUser: (userId, input) =>
        lenient(user(userId), S.AdminUser, {
          body: {
            confirmation: input.confirmation,
            idempotency_key: input.idempotencyKey,
            ...(input.name !== undefined ? { name: input.name } : {}),
            ...(input.reviewLoginCode !== undefined
              ? { review_login_code: input.reviewLoginCode }
              : {}),
            reason: input.reason,
            ...(input.status ? { status: input.status } : {}),
          },
          method: "PATCH",
        }),
      ...hostedModelsApi(lenient),
      ...modelControlApi(lenient),
    };
    return api;
  })
);

export function createIdempotencyKey(prefix: string) {
  // Each command needs a key no other command has; the server only compares them.
  // @effect-diagnostics-next-line cryptoRandomUUID:off
  return `${prefix}:${crypto.randomUUID()}`;
}

/** The operator is not allowed into Admin at all (not a refusal of one command). */
export function isAdminAccessDenied(error: unknown) {
  return (
    error instanceof AdminApiError && error.status === 403 && error.code === "forbidden"
  );
}

/** The request failed for its session; the auth service handles it. */
export function isAdminSessionRejection(error: unknown) {
  return (
    error instanceof AdminSessionClosed ||
    (error instanceof AdminApiError &&
      (error.status === 401 ||
        (error.status === 409 &&
          (error.code === "session_changed" ||
            error.code === "session_product_lease_unavailable"))))
  );
}

function page<T>(value: {
  readonly data: ReadonlyArray<T>;
  readonly has_more: boolean;
  readonly next_cursor: string | null;
}): AdminPage<T> {
  return {
    data: value.data,
    hasMore: value.has_more,
    ...(value.next_cursor ? { nextCursor: value.next_cursor } : {}),
  };
}

function user(id: string) {
  return `/v1/comma/admin/users/${encodeURIComponent(id)}`;
}

const organizationsRoot = "/v1/comma/admin/organizations";
const organization = (id: string) => `${organizationsRoot}/${encodeURIComponent(id)}`;

const cmftRoot = "/v1/comma/admin/cmft";
const cmftProject = (id: string) => `${cmftRoot}/projects/${encodeURIComponent(id)}`;
const cmftSandbox = (id: string) => `${cmftRoot}/sandboxes/${encodeURIComponent(id)}`;
const cmftPool = (id: string) => `${cmftRoot}/pools/${encodeURIComponent(id)}`;
const cmftAccountPath = (id: string) =>
  `${cmftRoot}/accounts/${encodeURIComponent(id)}`;

/** The audit envelope every CMFT command carries; `confirmation` names the exact target the server expects. */
function cmftCommandBody(command: CmftCommand, confirmation: string) {
  return {
    confirmation,
    idempotency_key: command.idempotencyKey,
    reason: command.reason,
  };
}

/** The server's largest CMFT page. */
const cmftPageSize = 100;
/** Pages read before a list stops: 2,000 items, far above any one operator's Swarms or pools. */
const cmftMaxPages = 20;

/**
 * Every item of a paged CMFT list, in server order: it follows `has_more` from offset 0 and keeps the first copy of
 * an item a page boundary shift repeats. It stops at `cmftMaxPages` so a server that never ends cannot loop it.
 */
function allCmftPages<A, E>(
  readPage: (
    offset: number
  ) => Effect.Effect<
    { readonly hasMore: boolean | undefined; readonly items: ReadonlyArray<A> },
    E
  >,
  idOf: (item: A) => string
): Effect.Effect<ReadonlyArray<A>, E> {
  return Effect.suspend(() => {
    const seen = new Set<string>();
    const items: A[] = [];
    const next = (
      offset: number,
      pagesRead: number
    ): Effect.Effect<ReadonlyArray<A>, E> =>
      readPage(offset).pipe(
        Effect.flatMap((result) => {
          for (const item of result.items) {
            const id = idOf(item);
            if (!seen.has(id)) {
              seen.add(id);
              items.push(item);
            }
          }
          return result.hasMore === true &&
            result.items.length > 0 &&
            pagesRead + 1 < cmftMaxPages
            ? next(offset + result.items.length, pagesRead + 1)
            : Effect.succeed(items);
        })
      );
    return next(0, 0);
  });
}

const decodeCmftQuota = Schema.decodeUnknownOption(S.CmftAccountQuota);

/** An account with its reported quota, or none when the station has not reported one it can read. */
function cmftAccount(
  wire: typeof S.CmftSubscriptionAccount.Type
): CmftSubscriptionAccount {
  const { quota: raw, ...account } = wire;
  if (
    raw === null ||
    typeof raw !== "object" ||
    Array.isArray(raw) ||
    Object.keys(raw).length === 0
  ) {
    return account;
  }
  const quota = decodeCmftQuota(raw);
  return Option.isSome(quota) ? { ...account, quota: quota.value } : account;
}

function queryString(values: Record<string, string | number | undefined>) {
  const query = new URLSearchParams();
  for (const [key, value] of Object.entries(values)) {
    if (value !== undefined && value !== "") {
      query.set(key, String(value));
    }
  }
  const encoded = query.toString();
  return encoded ? `?${encoded}` : "";
}

function commandBody(metadata: AdminCommandMetadata) {
  return {
    confirmation: metadata.confirmation,
    idempotency_key: metadata.idempotencyKey,
    reason: metadata.reason,
  };
}

// ── Hosted model policies (CommaWeb.AdminHostedModelEndpoints) ───────────────────────────────────────────────

const HostedModelFamily = Schema.Struct({
  vendor: Schema.String,
  family: Schema.String,
});

const HostedModelPolicySchema = Schema.Union([
  Schema.Struct({ mode: Schema.Literal("unrestricted") }),
  Schema.Struct({
    mode: Schema.Literal("allowlist"),
    models: Schema.Array(Schema.String),
    families: Schema.Array(HostedModelFamily),
    default_model: Schema.String,
  }),
]);

const HostedModelRow = Schema.Struct({
  key: Schema.String,
  policy: Schema.NullOr(HostedModelPolicySchema),
  revision: Schema.NullOr(Schema.Finite),
  updated_at: Schema.optional(Schema.NullOr(Schema.String)),
  updated_by_command_id: Schema.optional(Schema.NullOr(Schema.String)),
});

const HostedModelCatalogEntry = Schema.Struct({
  id: Schema.String,
  name: Schema.NullOr(Schema.String),
  vendor: Schema.NullOr(Schema.String),
  family: Schema.NullOr(Schema.String),
  platform_served: Schema.Boolean,
});

const HostedModelsOverviewSchema = Schema.Struct({
  policies: Schema.Array(HostedModelRow),
  preset: HostedModelPolicySchema,
  catalog: Schema.Array(HostedModelCatalogEntry),
});

const HostedModelRoute = Schema.Struct({
  provider: Schema.String,
  sku: Schema.String,
  source: Schema.NullOr(Schema.String),
  priced_components: Schema.Array(Schema.String),
  missing_components: Schema.Array(Schema.String),
});

const HostedModelPreviewSchema = Schema.Struct({
  policy: HostedModelPolicySchema,
  models: Schema.Array(
    Schema.Struct({
      id: Schema.String,
      name: Schema.NullOr(Schema.String),
      vendor: Schema.NullOr(Schema.String),
      family: Schema.NullOr(Schema.String),
      listed: Schema.Boolean,
      served: Schema.Boolean,
      routes: Schema.Array(HostedModelRoute),
    })
  ),
  served: Schema.Array(Schema.String),
  errors: Schema.Array(Schema.Record(Schema.String, Schema.Unknown)),
});

const HostedModelsOrganizationSchema = Schema.Struct({
  org_id: Schema.String,
  key: Schema.String,
  override: Schema.NullOr(HostedModelRow),
  default: HostedModelRow,
  effective: Schema.Struct({
    key: Schema.optional(Schema.String),
    policy: Schema.optional(HostedModelPolicySchema),
    revision: Schema.optional(Schema.Finite),
    error: Schema.optional(Schema.String),
  }),
});

const HostedModelDeleted = Schema.Struct({
  key: Schema.String,
  deleted: Schema.Literal(true),
});

export type HostedModelPolicy = typeof HostedModelPolicySchema.Type;
export type HostedModelFamilyRef = typeof HostedModelFamily.Type;
export type HostedModelPolicyRow = typeof HostedModelRow.Type;
export type HostedModelsOverview = typeof HostedModelsOverviewSchema.Type;
export type HostedModelCatalogItem = typeof HostedModelCatalogEntry.Type;
export type HostedModelPreview = typeof HostedModelPreviewSchema.Type;
export type HostedModelsOrganization = typeof HostedModelsOrganizationSchema.Type;

/** A write of one policy row, at the revision the operator read (null for a row that does not exist). */
export interface HostedModelWrite extends AdminCommandMetadata {
  readonly expectedRevision: number | null;
  readonly policy: HostedModelPolicy;
}

export interface HostedModelsApiShape {
  readonly getHostedModels: Request<HostedModelsOverview>;
  previewHostedModels(policy: HostedModelPolicy): Request<HostedModelPreview>;
  updateHostedModels(
    key: string,
    input: HostedModelWrite
  ): Request<HostedModelPolicyRow>;
  getOrganizationHostedModels(orgId: string): Request<HostedModelsOrganization>;
  updateOrganizationHostedModels(
    orgId: string,
    input: HostedModelWrite
  ): Request<HostedModelPolicyRow>;
  deleteOrganizationHostedModels(
    orgId: string,
    expectedRevision: number,
    metadata: AdminCommandMetadata
  ): Request<{ readonly key: string; readonly deleted: true }>;
}

type LenientRequest = <A>(
  path: string,
  schema: Schema.Decoder<A>,
  init?: Omit<Endpoint<A>, "excess" | "path" | "schema">
) => Request<A>;

const hostedModelsOrgPath = (orgId: string) =>
  `/v1/comma/admin/organizations/${encodeURIComponent(orgId)}/hosted-models`;

function hostedModelsApi(lenient: LenientRequest): HostedModelsApiShape {
  const org = hostedModelsOrgPath;
  return {
    getHostedModels: Effect.suspend(() =>
      lenient("/v1/comma/admin/billing/hosted-models", HostedModelsOverviewSchema)
    ),
    previewHostedModels: (policy) =>
      lenient(
        "/v1/comma/admin/billing/hosted-models/preview",
        HostedModelPreviewSchema,
        {
          body: { policy },
          method: "POST",
        }
      ),
    updateHostedModels: (key, input) =>
      lenient("/v1/comma/admin/billing/hosted-models", HostedModelRow, {
        body: {
          ...commandBody(input),
          expected_revision: input.expectedRevision,
          key,
          policy: input.policy,
        },
        method: "PUT",
      }),
    getOrganizationHostedModels: (orgId) =>
      lenient(org(orgId), HostedModelsOrganizationSchema),
    updateOrganizationHostedModels: (orgId, input) =>
      lenient(org(orgId), HostedModelRow, {
        body: {
          ...commandBody(input),
          expected_revision: input.expectedRevision,
          policy: input.policy,
        },
        method: "PUT",
      }),
    deleteOrganizationHostedModels: (orgId, expectedRevision, metadata) =>
      lenient(org(orgId), HostedModelDeleted, {
        body: { ...commandBody(metadata), expected_revision: expectedRevision },
        method: "DELETE",
      }),
  };
}

interface ModelControlApi {
  readonly listProviderProfiles: Request<Models.Providers>;
  getProviderProfile(id: string): Request<Models.Provider>;
  readonly getModelCatalog: Request<Models.Catalog>;
  readonly getPlatformDefaults: Request<Models.PlatformDefaults>;
  readonly listPackageMultipliers: Request<typeof Models.PackageMultipliers.Type>;
  resolveModel(plan: string, model: string): Request<Models.Resolution>;
  writeModelControl(
    command: Exclude<ModelControlCommand, { kind: "purchasable" }>,
    metadata: AdminCommandMetadata
  ): Request<unknown>;
  writePackagePurchasable(
    command: Extract<ModelControlCommand, { kind: "purchasable" }>,
    metadata: AdminCommandMetadata
  ): Request<Models.PackageMultiplier>;
}

export type ModelControlCommand =
  | { kind: "provider-create"; payload: Record<string, unknown> }
  | {
      kind: "provider-update" | "provider-delete";
      id: string;
      payload: Record<string, unknown>;
    }
  | { kind: "defaults"; payload: Record<string, unknown> }
  | {
      kind: "multiplier";
      row: Models.PackageMultiplier;
      override: Record<string, string> | null;
    }
  | {
      kind: "purchasable";
      row: Models.PackageMultiplier;
      purchasable: boolean;
    };

const modelControlBase = "/v1/comma/admin";
const providerPath = (id: string) =>
  `${modelControlBase}/models/providers/${encodeURIComponent(id)}`;

function modelControlApi(request: LenientRequest): ModelControlApi {
  const providers = `${modelControlBase}/models/providers`;
  const defaults = `${modelControlBase}/models/platform-defaults`;
  const multipliers = `${modelControlBase}/billing/package-multipliers`;
  return {
    listProviderProfiles: Effect.suspend(() => request(providers, Models.Providers)),
    getProviderProfile: (id) => request(providerPath(id), Models.Provider),
    getModelCatalog: Effect.suspend(() =>
      request(`${modelControlBase}/models/catalog`, Models.Catalog)
    ),
    getPlatformDefaults: Effect.suspend(() =>
      request(defaults, Models.PlatformDefaults)
    ),
    listPackageMultipliers: Effect.suspend(() =>
      request(multipliers, Models.PackageMultipliers)
    ),
    resolveModel: (plan, model) =>
      request(`${modelControlBase}/models/preview`, Models.Resolution, {
        method: "POST",
        body: { plan_code: plan, logical_model_id: model },
      }),
    writeModelControl: (command, metadata) => {
      const envelope = commandBody(metadata);
      switch (command.kind) {
        case "provider-create":
          return request(providers, Schema.Unknown, {
            method: "POST",
            body: { ...command.payload, ...envelope },
          });
        case "provider-update":
        case "provider-delete":
          return request(providerPath(command.id), Schema.Unknown, {
            method: command.kind === "provider-update" ? "PATCH" : "DELETE",
            body: { ...command.payload, ...envelope },
          });
        case "defaults":
          return request(defaults, Schema.Unknown, {
            method: "PUT",
            body: { ...command.payload, ...envelope },
          });
        case "multiplier":
          return request(multipliers, Schema.Unknown, {
            method: "PUT",
            body: {
              ...envelope,
              package_code: command.row.package_code,
              version: command.row.version,
              expected_revision: command.row.override_revision,
              credit_multipliers_override: command.override,
            },
          });
      }
    },
    writePackagePurchasable: (command, metadata) =>
      request(`${multipliers}/purchasable`, Models.PackageMultiplier, {
        method: "PUT",
        body: {
          ...commandBody(metadata),
          package_code: command.row.package_code,
          version: command.row.version,
          purchasable: command.purchasable,
        },
      }).pipe(
        // One timer covers the request and response body. Stripe can take up to 12 seconds on the server.
        Effect.timeoutOrElse({
          duration: "20 seconds",
          orElse: () =>
            Effect.fail(
              new AdminNetworkError({
                message: messages.admin_models_sale_result_unknown(),
              })
            ),
        })
      ),
  };
}
