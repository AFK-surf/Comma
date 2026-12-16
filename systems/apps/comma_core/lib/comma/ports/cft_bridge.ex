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

  @typedoc """
  What Comma knows of a chat user, from a server-sealed principal and live
  provider reads: `provider_subject_type` (Feishu/Lark), `verified_email` (a
  Slack full member's email from `users.info`, `SalixIM.ProviderAccounts.app_member/2`)
  and `comma_user_id`, the Comma User their `Comma.ProviderUserLinks` link
  names, with `link_confirmed`: whether that link was confirmed through a
  privately sent link. BridgeForTeams resolves the organization member from
  the first two alone and takes the link only where it agrees with them.
  `identity_unavailable: true` says Comma could not read what the chat app
  says of the person: an organization then refuses
  (`{:error, :identity_unavailable}`), as it does when the connect cannot be
  read.
  """
  @type chat_identity :: %{
          optional(:provider) => String.t() | nil,
          optional(:provider_subject_type) => String.t() | nil,
          optional(:verified_email) => String.t() | nil,
          optional(:comma_user_id) => String.t() | nil,
          optional(:link_confirmed) => boolean(),
          optional(:identity_unavailable) => boolean()
        }

  # `{:error, :identity_conflict}`: the link names an account that is not the
  # organization member's own. `{:error, :link_required}`: no organization
  # identity and no privately confirmed link. A name of its own (not
  # `resolve_member_binding`), so a BridgeForTeams from before, which took the
  # link as the identity, has no such function: the call fails closed with
  # `{:error, :bft_subsystem_unavailable}` while releases are mixed.
  @callback resolve_verified_member_binding(%{
              org_salix_tenant_id: String.t(),
              comma_user_id: String.t() | nil,
              link_confirmed: boolean(),
              verified_email: String.t() | nil,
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
              | {:error,
                 :not_cft_org
                 | :not_member
                 | :not_bound
                 | :identity_conflict
                 | :link_required
                 | term()}

  @doc """
  Before a chat user's link to `comma_user_id` is confirmed
  (`org_salix_tenant_id`, `group_id`, `connect_id`, `subject` and the
  `t:chat_identity/0` facts): when they are an organization member, the
  account must be their own (their active Team binding's), and with no such
  binding it must not be another member's.
  `{:ok, %{org_id, member_user_id}}`, `{:error, :identity_conflict}`, or
  `{:error, :not_cft_org}` when the Group is not an organization's.
  """
  @callback verify_provider_link(map()) ::
              {:ok, %{org_id: String.t(), member_user_id: String.t() | nil}}
              | {:error, :identity_conflict | :not_cft_org | term()}

  @doc "Audits a confirmed chat link in the organization (`org_id`, `link_id`, ...)."
  @callback record_provider_link_confirmed(map()) :: :ok | {:error, term()}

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

  @doc """
  One page (`limit`, `offset`) of the principal's org Agent Swarms with their
  usage. CFT authorizes the org `owner` live; a `privacy` swarm carries token
  usage only.
  """
  @callback get_team_swarm_usage(
              principal :: admin_principal(),
              org_ref :: org_ref(),
              params :: map(),
              opts :: %{optional(:request_id) => String.t()}
            ) :: {:ok, map()} | {:error, term()}

  @doc "One swarm's default Task model, Router model and offered choices (org `owner` only)."
  @callback get_team_swarm_models(
              principal :: admin_principal(),
              org_ref :: org_ref(),
              swarm_id :: String.t(),
              opts :: %{optional(:request_id) => String.t()}
            ) :: {:ok, map()} | {:error, term()}

  @doc "Set or clear a swarm's default Task model (`swarm_id`, `model`; org `owner` only)."
  @callback set_team_swarm_task_model(
              principal :: admin_principal(),
              org_ref :: org_ref(),
              params :: map(),
              opts :: %{optional(:request_id) => String.t()}
            ) :: {:ok, map()} | {:error, term()}

  @doc "Set or clear the model of a swarm's Router (`swarm_id`, `model`; org `owner` only)."
  @callback set_team_swarm_agent_model(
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

  @callback checkout_team_seats(admin_principal(), org_ref(), map(), String.t()) ::
              {:ok, map()} | {:error, term()}
  @callback change_team_seats(admin_principal(), org_ref(), map()) ::
              {:ok, map()} | {:error, term()}
  @callback team_seat_portal(admin_principal(), org_ref(), String.t()) ::
              {:ok, map()} | {:error, term()}

  @optional_callbacks checkout_team_seats: 4, change_team_seats: 3, team_seat_portal: 3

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

  @doc """
  Records in the org's audit log that a member blocked or unblocked a
  colleague from sending Task requests to their Team Workspace
  (`Comma.TaskRequests.block_colleague/4`). `action` is `"blocked"` or
  `"unblocked"`.
  """
  @callback record_colleague_block(%{
              org_id: String.t(),
              actor_bft_user_id: String.t() | nil,
              colleague_bft_user_id: String.t() | nil,
              action: String.t(),
              comma_user_id: String.t(),
              workspace_id: String.t()
            }) :: :ok | {:error, term()}

  @optional_callbacks record_colleague_block: 1

  @doc """
  A member's personal Comma link (`BridgeForTeams.PersonalBridge`). Comma
  passes the Comma account of the signed-in, registered session, never a
  request body's. Step 1 seals a request for `comma_user_id`, `comma_email`
  and a PKCE S256 `code_challenge`; the person approves it in the CFT
  dashboard; step 3 completes it with the approved `grant` and the
  `code_verifier`. A BridgeForTeams without these functions answers
  `{:error, :bft_subsystem_unavailable}`.
  """
  @callback start_personal_link(%{
              comma_user_id: String.t(),
              comma_email: String.t(),
              code_challenge: String.t()
            }) :: {:ok, %{request: String.t(), expires_in: pos_integer()}} | {:error, term()}

  @callback complete_personal_link(%{
              comma_user_id: String.t(),
              grant: String.t(),
              code_verifier: String.t()
            }) :: {:ok, map()} | {:error, term()}

  @doc "The Comma account ends its personal link to the organization `org_id`."
  @callback unlink_personal_link(%{comma_user_id: String.t(), org_id: String.t()}) ::
              {:ok, map()} | {:error, :not_found | term()}

  @doc "The organizations where the Comma account is a member's personal link."
  @callback list_personal_links(comma_user_id :: String.t()) :: {:ok, [map()]} | {:error, term()}

  @doc "A deleted Comma account's personal links end in every organization."
  @callback erase_personal_links(comma_user_id :: String.t()) ::
              {:ok, %{cleared: non_neg_integer()}} | {:error, term()}

  @doc """
  Who asks in an organization's Group for work in their own personal Comma
  (the `resolve_verified_member_binding/1` params; no Team binding needed):
  `personal_member_context/2` with `project_id`, `swarm_name`, the live
  `project_role` (or `nil`) and `audience_scope`.
  """
  @callback resolve_personal_sender(map()) :: {:ok, map()} | {:error, term()}

  @doc "A member's live context: switches, role, personal link and Team binding."
  @callback personal_member_context(org_id :: String.t(), bft_user_id :: String.t()) ::
              {:ok, map()} | {:error, term()}

  @doc """
  Whether a request's `(org_id, membership_id, personal_link_version,
  comma_user_id)` snapshot still holds: `{:ok, context}` or
  `{:error, :stale_personal_link}`.
  """
  @callback verify_personal_recipient(map()) :: {:ok, map()} | {:error, term()}

  @doc """
  One page of the active members of `org_id` who have a personal link
  (`comma_user_id`, `bft_user_id`, `membership_id`, `personal_link_version`
  and the organization's `name` of the member), after the cursor `next` of
  the page before (`nil` first): `{:ok, %{members: [...], next: cursor | nil}}`.
  """
  @callback list_org_personal_link_members(org_id :: String.t(), cursor :: String.t() | nil) ::
              {:ok, %{members: [map()], next: String.t() | nil}} | {:error, term()}

  @callback personal_project_role(
              org_id :: String.t(),
              project_id :: String.t(),
              bft_user_id :: String.t()
            ) :: {:ok, String.t()} | {:error, term()}

  @doc "Live audience of an organization conversation; only `:internal_only` allows handoff."
  @callback personal_conversation_audience(org_id :: String.t(), params :: map()) ::
              :internal_only | :external_or_mixed | :unknown | {:error, term()}

  @doc """
  The organizations and active Agent Swarms the Comma account may send work
  to, each with its `sources` (`"personal_link"`, `"team_binding"`).
  """
  @callback list_personal_dispatch_targets(comma_user_id :: String.t()) ::
              {:ok, [map()]} | {:error, term()}

  @doc """
  Comma Admin operations: one page of Organizations, newest first.
  `params`: `q` (an exact Organization id, billing account id, Salix Tenant
  id, or slug, or a case-insensitive prefix of the slug or name), `cursor`,
  `limit` (default 25, at most 50), and `include_counts` (default true).
  Each Organization carries `id`, `slug`, `name`, `status`,
  `salix_tenant_id`, `billing_account_id`, `inserted_at`, `updated_at`, and,
  unless `include_counts: false`, `counts` (`members`, `active_bindings`,
  `pending_bindings`). Read-only; the caller authorizes the operator.
  """
  @callback list_orgs_for_admin(params :: map()) ::
              {:ok, %{orgs: [map()], next_cursor: String.t() | nil}}
              | {:error, :invalid_cursor | :invalid_filter | term()}

  @doc """
  Comma Admin operations: one Organization as in `list_orgs_for_admin/1`,
  with `counts.swarms` (active Agent Swarms) and `cft_console_url` (nil when
  unconfigured).
  """
  @callback get_org_for_admin(org_id :: String.t()) ::
              {:ok, map()} | {:error, :not_found | term()}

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
                      get_team_swarm_usage: 4,
                      get_team_swarm_models: 4,
                      set_team_swarm_task_model: 4,
                      set_team_swarm_agent_model: 4,
                      leave_org: 3,
                      get_org_icon: 1,
                      verify_provider_link: 1,
                      record_provider_link_confirmed: 1,
                      start_personal_link: 1,
                      complete_personal_link: 1,
                      unlink_personal_link: 1,
                      list_personal_links: 1,
                      erase_personal_links: 1,
                      resolve_personal_sender: 1,
                      personal_member_context: 2,
                      verify_personal_recipient: 1,
                      list_org_personal_link_members: 2,
                      personal_project_role: 3,
                      personal_conversation_audience: 2,
                      list_personal_dispatch_targets: 1,
                      list_orgs_for_admin: 1,
                      get_org_for_admin: 1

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

  def resolve_verified_member_binding(params),
    do: dispatch(:resolve_verified_member_binding, [params])

  def verify_receipt_delivery(params),
    do: dispatch(:verify_receipt_delivery, [params])

  def verify_provider_link(params),
    do: dispatch(:verify_provider_link, [params])

  def record_provider_link_confirmed(params),
    do: dispatch(:record_provider_link_confirmed, [params])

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

  def get_team_swarm_usage(principal, org_ref, params, opts),
    do: dispatch(:get_team_swarm_usage, [principal, org_ref, params, opts])

  def get_team_swarm_models(principal, org_ref, swarm_id, opts),
    do: dispatch(:get_team_swarm_models, [principal, org_ref, swarm_id, opts])

  def set_team_swarm_task_model(principal, org_ref, params, opts),
    do: dispatch(:set_team_swarm_task_model, [principal, org_ref, params, opts])

  def set_team_swarm_agent_model(principal, org_ref, params, opts),
    do: dispatch(:set_team_swarm_agent_model, [principal, org_ref, params, opts])

  def leave_org(principal, org_ref, opts),
    do: dispatch(:leave_org, [principal, org_ref, opts])

  def checkout_team_seats(principal, org_ref, params, return_url),
    do: dispatch(:checkout_team_seats, [principal, org_ref, params, return_url])

  def change_team_seats(principal, org_ref, params),
    do: dispatch(:change_team_seats, [principal, org_ref, params])

  def team_seat_portal(principal, org_ref, return_url),
    do: dispatch(:team_seat_portal, [principal, org_ref, return_url])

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

  def record_colleague_block(params), do: dispatch(:record_colleague_block, [params])

  def start_personal_link(params), do: dispatch(:start_personal_link, [params])

  def complete_personal_link(params), do: dispatch(:complete_personal_link, [params])

  def unlink_personal_link(params), do: dispatch(:unlink_personal_link, [params])

  def list_personal_links(comma_user_id), do: dispatch(:list_personal_links, [comma_user_id])

  def erase_personal_links(comma_user_id), do: dispatch(:erase_personal_links, [comma_user_id])

  def resolve_personal_sender(params), do: dispatch(:resolve_personal_sender, [params])

  def personal_member_context(org_id, bft_user_id),
    do: dispatch(:personal_member_context, [org_id, bft_user_id])

  def verify_personal_recipient(params), do: dispatch(:verify_personal_recipient, [params])

  def list_org_personal_link_members(org_id, cursor),
    do: dispatch(:list_org_personal_link_members, [org_id, cursor])

  def personal_project_role(org_id, project_id, bft_user_id),
    do: dispatch(:personal_project_role, [org_id, project_id, bft_user_id])

  def personal_conversation_audience(org_id, params),
    do: dispatch(:personal_conversation_audience, [org_id, params])

  def list_personal_dispatch_targets(comma_user_id),
    do: dispatch(:list_personal_dispatch_targets, [comma_user_id])

  def list_orgs_for_admin(params), do: dispatch(:list_orgs_for_admin, [params])

  def get_org_for_admin(org_id), do: dispatch(:get_org_for_admin, [org_id])

  @callback verify_swarm_task_request(map(), :dispatch | :report) ::
              {:ok, map()} | {:error, term()}
  @callback dispatch_swarm_task_request(map()) :: {:ok, map()} | {:error, term()}
  @callback lookup_swarm_task_request(map()) :: {:ok, map()} | {:error, term()}
  @callback member_im_policy(org_id :: String.t()) ::
              {:ok,
               %{
                 :require_directory_email_match => boolean(),
                 :personal_im_attribution_suffix => boolean(),
                 :disabled_personal_im_capabilities => [String.t()],
                 optional(:standing_memory_enabled) => boolean()
               }}
              | {:error, term()}
  @optional_callbacks verify_swarm_task_request: 2,
                      dispatch_swarm_task_request: 1,
                      lookup_swarm_task_request: 1,
                      member_im_policy: 1

  @default_member_im_policy %{
    require_directory_email_match: false,
    personal_im_attribution_suffix: false,
    disabled_personal_im_capabilities: [],
    standing_memory_enabled: true
  }

  def verify_swarm_task_request(request, purpose),
    do: dispatch(:verify_swarm_task_request, [request, purpose])

  def dispatch_swarm_task_request(request), do: dispatch(:dispatch_swarm_task_request, [request])

  def lookup_swarm_task_request(request), do: dispatch(:lookup_swarm_task_request, [request])

  def member_im_policy(org_id) when is_binary(org_id) and org_id != "" do
    case dispatch(:member_im_policy, [org_id]) do
      {:ok, %{} = policy} ->
        disabled =
          policy
          |> Map.get(:disabled_personal_im_capabilities, [])
          |> List.wrap()
          |> Enum.filter(&is_binary/1)
          |> Enum.uniq()
          |> Enum.sort()

        {:ok,
         %{
           require_directory_email_match: policy[:require_directory_email_match] == true,
           personal_im_attribution_suffix: policy[:personal_im_attribution_suffix] == true,
           disabled_personal_im_capabilities: disabled,
           standing_memory_enabled: Map.get(policy, :standing_memory_enabled, true) != false
         }}

      {:error, _reason} = error ->
        error
    end
  end

  def member_im_policy(_org_id), do: {:ok, @default_member_im_policy}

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
