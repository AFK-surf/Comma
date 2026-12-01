defmodule Comma.Ports.CftBridge do
  @moduledoc """
  Narrow port from `comma_core` / `comma_web` to BridgeForTeams (CFT).

  `comma_core` has zero compile-time dependency on `bridge_for_teams_*`. The
  concrete adapter is injected via `:comma_core, :cft_bridge_mod` (local call
  in unified nodes or `:erpc` across pods). When unconfigured, every callback
  fails closed with `{:error, :bft_subsystem_unavailable}` and never raises.
  """

  @callback claim_pending_bindings(comma_user_id :: String.t(), verified_email :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @callback list_pending_invitations(comma_user_id :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @callback check_org_slug_availability(comma_user_id :: String.t(), slug :: String.t()) ::
              {:ok, %{slug: String.t(), available: boolean(), reason: atom() | nil}}
              | {:error, :rate_limited | term()}

  @callback accept_member_binding(%{
              comma_user_id: String.t(),
              binding_id: String.t(),
              binding_version: pos_integer()
            }) :: {:ok, map()} | {:error, :stale_binding_version | term()}

  @callback decline_member_binding(%{
              comma_user_id: String.t(),
              binding_id: String.t(),
              binding_version: pos_integer()
            }) :: :ok | {:error, :stale_binding_version | term()}

  @callback notify_member_account_deleted(%{
              org_id: String.t(),
              bft_user_id: String.t(),
              comma_user_id: String.t(),
              workspace_id: String.t(),
              binding_id: String.t(),
              binding_version: pos_integer()
            }) ::
              {:ok, %{binding_version: pos_integer(), status: String.t()}}
              | {:error, :stale_binding_version | term()}

  @callback resolve_member_binding(%{
              org_salix_tenant_id: String.t(),
              comma_user_id: String.t() | nil,
              connect_id: String.t() | nil,
              provider_subject_type: String.t() | nil,
              subject: String.t() | nil,
              group_id: String.t(),
              origin_message_ref: map() | String.t(),
              origin_thread_id: String.t() | nil
            }) ::
              {:ok,
               %{
                 org_id: String.t(),
                 bft_user_id: String.t(),
                 comma_user_id: String.t(),
                 team_workspace_id: String.t(),
                 binding_id: String.t(),
                 binding_version: pos_integer(),
                 audience_scope: :internal_only | :external_or_mixed | :unknown,
                 can_access_group: boolean()
               }}
              | {:error, :not_cft_org | :not_member | :not_bound | term()}

  @callback verify_receipt_delivery(%{
              org_id: String.t(),
              sender_bft_user_id: String.t(),
              sender_binding_id: String.t(),
              sender_binding_version: pos_integer(),
              recipient_bft_user_id: String.t(),
              binding_id: String.t(),
              binding_version: pos_integer(),
              origin_group_id: String.t(),
              origin_message_ref: map() | String.t(),
              origin_thread_id: String.t() | nil
            }) :: {:ok, %{allowed: boolean(), reason: atom() | nil}} | {:error, term()}

  @callback list_active_org_bindings(org_id :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @callback list_accessible_swarms(org_id :: String.t(), bft_user_id :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @callback send_to_swarm(
              org_id :: String.t(),
              bft_user_id :: String.t(),
              swarm_id :: String.t(),
              payload :: map()
            ) :: {:ok, map()} | {:error, term()}

  @typedoc """
  Comma account facts built on the Comma server from the authenticated
  account (`CommaWeb.TeamWorkspaceAdminAuth`), never from a request body.
  `source` is `"comma_client"` or `"comma_agent"`.
  """
  @type admin_principal :: %{
          comma_user_id: String.t(),
          kind: String.t(),
          email: String.t(),
          email_verified: boolean(),
          status: String.t(),
          source: String.t(),
          name: String.t() | nil
        }

  @typedoc "Target org: an org id, a Team Workspace id, or both (must agree)."
  @type org_ref :: %{optional(:org_id) => String.t(), optional(:workspace_id) => String.t()}

  @doc """
  Live CFT org authorization: active binding, live org membership, and the
  capability's minimum role. Returns a plain-data context with `audit_actor`.
  """
  @callback authorize_org_action(
              principal :: admin_principal(),
              org_ref :: org_ref(),
              capability :: atom(),
              opts :: %{optional(:request_id) => String.t()}
            ) :: {:ok, map()} | {:error, term()}

  @callback resolve_member_context(principal :: admin_principal(), org_ref :: org_ref()) ::
              {:ok, map()} | {:error, term()}

  @callback find_or_create_bft_user_for_comma_user(principal :: admin_principal()) ::
              {:ok, %{bft_user_id: String.t(), email: String.t()}} | {:error, term()}

  @doc """
  Create (or resume, by `idempotency_key`) a self-serve Organization with the
  principal as its owner and provision the principal's Team Comma Workspace in
  it. `params`: `name`, optional `slug`, and `idempotency_key`.
  """
  @callback create_self_serve_team_workspace(
              principal :: admin_principal(),
              params :: %{
                required(:name) => String.t(),
                optional(:slug) => String.t() | nil,
                required(:idempotency_key) => String.t()
              }
            ) ::
              {:ok,
               %{
                 org_id: String.t(),
                 org_name: String.t(),
                 org_slug: String.t(),
                 billing_tier: String.t(),
                 role: String.t(),
                 workspace_id: String.t()
               }}
              | {:error, atom()}

  @doc """
  Organizations in which this Comma user, through an active binding, is the
  only owner. Account deletion is refused while the list is not empty.
  """
  @callback sole_owner_orgs_for_comma_user(comma_user_id :: String.t()) ::
              {:ok, [%{org_id: String.t(), org_name: String.t(), org_slug: String.t()}]}
              | {:error, term()}

  @doc """
  Update the principal's org profile (`name`, `slug`, `icon`,
  `default_locale`). CFT authorizes `:update_org` live and writes in one
  transaction. A refused value is `{code, %{"fields" => ...}}`.
  """
  @callback update_org_general(
              principal :: admin_principal(),
              org_ref :: org_ref(),
              attrs :: map(),
              opts :: %{optional(:request_id) => String.t()}
            ) :: {:ok, map()} | {:error, term()}

  @doc """
  Update the principal's org model policy (`allowed_models`,
  `default_router_model`, `default_task_model`). CFT authorizes
  `:manage_models` live and writes in one transaction.
  """
  @callback update_org_models(
              principal :: admin_principal(),
              org_ref :: org_ref(),
              attrs :: map(),
              opts :: %{optional(:request_id) => String.t()}
            ) :: {:ok, map()} | {:error, term()}

  @doc """
  Read-only Team Workspace settings overview of the principal's org
  (`general`, `seats`, `permissions`, `security`, `usage`). CFT authorizes
  `:read_org` live and shapes the result by the live role.
  """
  @callback get_team_admin_overview(
              principal :: admin_principal(),
              org_ref :: org_ref(),
              opts :: %{optional(:request_id) => String.t()}
            ) :: {:ok, map()} | {:error, term()}

  @doc "One page of the principal's org member directory (`limit`, `offset`, `query`)."
  @callback list_team_admin_members(
              principal :: admin_principal(),
              org_ref :: org_ref(),
              params :: map(),
              opts :: %{optional(:request_id) => String.t()}
            ) :: {:ok, map()} | {:error, term()}

  @doc "The principal's org icon: `%{\"content_type\", \"data\", \"etag\"}` or `{:error, :not_found}`."
  @callback get_team_admin_icon(
              principal :: admin_principal(),
              org_ref :: org_ref(),
              opts :: %{optional(:request_id) => String.t()}
            ) :: {:ok, map()} | {:error, term()}

  @doc """
  The principal leaves the org of its Team Workspace: one CFT transaction
  authorizes `:leave_org`, removes the live org membership, and suspends the
  binding. The org's only owner gets `{:error, :sole_owner_must_transfer}`.
  """
  @callback leave_org(
              principal :: admin_principal(),
              org_ref :: org_ref(),
              opts :: %{optional(:request_id) => String.t()}
            ) ::
              {:ok,
               %{
                 status: String.t(),
                 org_id: String.t(),
                 workspace_id: String.t(),
                 binding_id: String.t(),
                 binding_version: pos_integer(),
                 sync: String.t()
               }}
              | {:error, :sole_owner_must_transfer | term()}

  @typedoc "Plain-data result of a Team Workspace member write (string keys)."
  @type member_write_result :: %{optional(String.t()) => term()}

  @doc """
  Member writes from a Team Workspace. Each is one CFT transaction that
  authorizes `:manage_members` on the live binding and role and then writes;
  role rank, last-owner, and self-target refusals come back as errors.
  `bft_user_id` names the target member.
  """
  @callback invite_team_member(admin_principal(), org_ref(), params :: map(), opts :: map()) ::
              {:ok, member_write_result()} | {:error, term()}

  @callback update_team_member_role(
              admin_principal(),
              org_ref(),
              bft_user_id :: String.t(),
              role :: String.t(),
              opts :: map()
            ) :: {:ok, member_write_result()} | {:error, term()}

  @callback update_team_member_cap(
              admin_principal(),
              org_ref(),
              bft_user_id :: String.t(),
              params :: map(),
              opts :: map()
            ) :: {:ok, member_write_result()} | {:error, term()}

  @callback unbind_team_member_workspace(
              admin_principal(),
              org_ref(),
              bft_user_id :: String.t(),
              opts :: map()
            ) :: {:ok, member_write_result()} | {:error, term()}

  @callback remove_team_member(
              admin_principal(),
              org_ref(),
              bft_user_id :: String.t(),
              opts :: map()
            ) :: {:ok, member_write_result()} | {:error, term()}

  @optional_callbacks invite_team_member: 4,
                      update_team_member_role: 5,
                      update_team_member_cap: 5,
                      unbind_team_member_workspace: 4,
                      remove_team_member: 4

  @doc """
  The org icon data URL (`Organization.icon`), or nil when the org has none.
  Read-only display data: the caller authorizes the Team Workspace first.
  """
  @callback get_org_icon(org_id :: String.t()) ::
              {:ok, String.t() | nil} | {:error, :not_found | term()}

  # Newer than the adapters some tests and older peers implement; `dispatch/2`
  # fails closed when one is missing.
  @optional_callbacks authorize_org_action: 4,
                      resolve_member_context: 2,
                      find_or_create_bft_user_for_comma_user: 1,
                      create_self_serve_team_workspace: 2,
                      sole_owner_orgs_for_comma_user: 1,
                      update_org_general: 4,
                      update_org_models: 4,
                      get_team_admin_overview: 3,
                      list_team_admin_members: 4,
                      get_team_admin_icon: 3,
                      leave_org: 3,
                      get_org_icon: 1

  @doc "Returns the configured adapter module, or `nil` when unconfigured."
  @spec impl() :: module() | nil
  def impl do
    mod =
      SystemsRuntime.get_env(:comma_core, :cft_bridge_mod) ||
        SystemsRuntime.get_env(:comma_core, :cft_bridge_adapter)

    case mod do
      m when is_atom(m) and not is_nil(m) -> m
      _ -> nil
    end
  end

  def claim_pending_bindings(comma_user_id, verified_email),
    do: dispatch(:claim_pending_bindings, [comma_user_id, verified_email])

  def list_pending_invitations(comma_user_id),
    do: dispatch(:list_pending_invitations, [comma_user_id])

  def check_org_slug_availability(comma_user_id, slug),
    do: dispatch(:check_org_slug_availability, [comma_user_id, slug])

  def accept_member_binding(params),
    do: dispatch(:accept_member_binding, [params])

  def decline_member_binding(params),
    do: dispatch(:decline_member_binding, [params])

  def notify_member_account_deleted(params),
    do: dispatch(:notify_member_account_deleted, [params])

  def resolve_member_binding(params),
    do: dispatch(:resolve_member_binding, [params])

  def verify_receipt_delivery(params),
    do: dispatch(:verify_receipt_delivery, [params])

  def list_active_org_bindings(org_id),
    do: dispatch(:list_active_org_bindings, [org_id])

  def list_accessible_swarms(org_id, bft_user_id),
    do: dispatch(:list_accessible_swarms, [org_id, bft_user_id])

  def send_to_swarm(org_id, bft_user_id, swarm_id, payload),
    do: dispatch(:send_to_swarm, [org_id, bft_user_id, swarm_id, payload])

  def authorize_org_action(principal, org_ref, capability, opts),
    do: dispatch(:authorize_org_action, [principal, org_ref, capability, opts])

  def resolve_member_context(principal, org_ref),
    do: dispatch(:resolve_member_context, [principal, org_ref])

  def find_or_create_bft_user_for_comma_user(principal),
    do: dispatch(:find_or_create_bft_user_for_comma_user, [principal])

  def create_self_serve_team_workspace(principal, params),
    do: dispatch(:create_self_serve_team_workspace, [principal, params])

  def sole_owner_orgs_for_comma_user(comma_user_id),
    do: dispatch(:sole_owner_orgs_for_comma_user, [comma_user_id])

  def update_org_general(principal, org_ref, attrs, opts),
    do: dispatch(:update_org_general, [principal, org_ref, attrs, opts])

  def update_org_models(principal, org_ref, attrs, opts),
    do: dispatch(:update_org_models, [principal, org_ref, attrs, opts])

  def get_team_admin_overview(principal, org_ref, opts),
    do: dispatch(:get_team_admin_overview, [principal, org_ref, opts])

  def list_team_admin_members(principal, org_ref, params, opts),
    do: dispatch(:list_team_admin_members, [principal, org_ref, params, opts])

  def get_team_admin_icon(principal, org_ref, opts),
    do: dispatch(:get_team_admin_icon, [principal, org_ref, opts])

  def leave_org(principal, org_ref, opts),
    do: dispatch(:leave_org, [principal, org_ref, opts])

  def invite_team_member(principal, org_ref, params, opts),
    do: dispatch(:invite_team_member, [principal, org_ref, params, opts])

  def update_team_member_role(principal, org_ref, bft_user_id, role, opts),
    do: dispatch(:update_team_member_role, [principal, org_ref, bft_user_id, role, opts])

  def update_team_member_cap(principal, org_ref, bft_user_id, params, opts),
    do: dispatch(:update_team_member_cap, [principal, org_ref, bft_user_id, params, opts])

  def unbind_team_member_workspace(principal, org_ref, bft_user_id, opts),
    do: dispatch(:unbind_team_member_workspace, [principal, org_ref, bft_user_id, opts])

  def remove_team_member(principal, org_ref, bft_user_id, opts),
    do: dispatch(:remove_team_member, [principal, org_ref, bft_user_id, opts])

  def get_org_icon(org_id),
    do: dispatch(:get_org_icon, [org_id])

  defp dispatch(fun, args) do
    case impl() do
      nil ->
        {:error, :bft_subsystem_unavailable}

      mod ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, fun, length(args)) do
          apply(mod, fun, args)
        else
          {:error, :bft_subsystem_unavailable}
        end
    end
  end
end
