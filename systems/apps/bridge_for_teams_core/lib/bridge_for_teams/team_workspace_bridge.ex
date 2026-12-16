defmodule BridgeForTeams.TeamWorkspaceBridge do
  @moduledoc """
  BFT-side implementation of the `Comma.Ports.CftBridge` cross-subsystem
  contract (team-workspace-design-v3.md §4.2).

  Called by Comma (locally or via `:erpc`) for:
    * Pending binding claim, listing, acceptance (idempotent + crash-safe), and decline.
    * Account deletion notification from Comma.
    * Live Salix conversation audience evaluation
      (`SalixIM.ConversationAudience.verify_conversation_audience/2`) and member binding resolution for CFT -> Team
      Workspace task delegation & receipt verification.
    * Org-scoped active colleague listing and RBAC-enforced Team Workspace -> CFT
      Swarm discovery and message delivery (billed to `ba_teams_<org.id>`).
  """

  import Ecto.Query

  alias BillingCore.TeamWorkspacePools

  alias BridgeForTeams.{
    Agents,
    ChatIdentity,
    Memberships,
    OrgCommaAccounts,
    Orgs,
    Projects,
    Repo,
    SelfServeTeamWorkspace,
    TeamWorkspaceAdminAuth,
    TeamWorkspaceAdminGeneral,
    TeamWorkspaceAdminMembers,
    TeamWorkspaceAdminRead,
    TeamWorkspaceAdminSwarms,
    TeamWorkspaceProjection
  }

  alias BridgeForTeams.Ports.CommaTeamWorkspace
  alias BridgeForTeams.Salix.Client, as: SalixClient

  alias BridgeForTeams.Schema.{
    Agent,
    Organization,
    OrgMemberCommaBinding,
    OrgMembership,
    Project,
    ProjectMembership,
    User
  }

  alias BridgeForTeams.Workers.TeamWorkspaceSync

  # Per Comma user; about one check per keystroke pause while typing a name.
  @slug_check_burst 30
  @slug_check_rate 0.5

  @doc """
  Check whether `slug` can name a new Team Workspace organization, for a
  signed-in Comma user. Rate limited per user (Redis, fails closed).
  """
  @spec check_org_slug_availability(String.t(), term()) ::
          {:ok,
           %{
             slug: String.t(),
             available: boolean(),
             reason: nil | :invalid_format | :reserved | :taken
           }}
          | {:error, :rate_limited | :rate_limiter_unavailable | :invalid_params}
  def check_org_slug_availability(comma_user_id, slug)
      when is_binary(comma_user_id) and comma_user_id != "" do
    with {:ok, _remaining} <-
           BridgeForTeams.RateLimit.hit({:org_slug_check, comma_user_id}, 1,
             burst: @slug_check_burst,
             rate: @slug_check_rate
           ) do
      slug = BridgeForTeams.OrgSlug.normalize(slug)

      case Orgs.check_slug_availability(slug) do
        {:ok, :available} -> {:ok, %{slug: slug, available: true, reason: nil}}
        {:error, reason} -> {:ok, %{slug: slug, available: false, reason: reason}}
      end
    end
  end

  def check_org_slug_availability(_comma_user_id, _slug), do: {:error, :invalid_params}

  @doc """
  Claim all `pending_signup` (or unclaimed `pending_acceptance`) bindings whose
  normalized `comma_email` matches `verified_email`, locking `comma_user_id`
  and transitioning them to `"pending_acceptance"`.
  """
  @spec claim_pending_bindings(String.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def claim_pending_bindings(comma_user_id, verified_email)
      when is_binary(comma_user_id) and comma_user_id != "" and is_binary(verified_email) do
    case OrgMemberCommaBinding.normalize_email(verified_email) do
      nil ->
        {:ok, []}

      normalized ->
        candidates =
          from(b in OrgMemberCommaBinding,
            join: o in Organization,
            on: o.id == b.org_id,
            join: m in OrgMembership,
            on: m.org_id == b.org_id and m.user_id == b.user_id,
            left_join: inviter in User,
            on: inviter.id == b.bound_by_user_id,
            where:
              b.comma_email == ^normalized and
                b.status in ["pending_signup", "pending_acceptance"] and
                (is_nil(b.comma_user_id) or b.comma_user_id == ^comma_user_id),
            order_by: [asc: b.created_at, asc: b.id],
            select: {b, o, inviter}
          )
          |> Repo.all()

        claimed =
          Enum.reduce(candidates, [], fn {binding, org, inviter}, acc ->
            case claim_one(binding, comma_user_id, normalized) do
              {:ok, updated} -> [invitation_dto(updated, org, inviter) | acc]
              {:error, _reason} -> acc
            end
          end)
          |> Enum.reverse()

        {:ok, claimed}
    end
  end

  def claim_pending_bindings(_, _), do: {:error, :invalid_claim_params}

  @doc "List pending Team Workspace invitations awaiting this Comma user's consent or provisioning retry."
  @spec list_pending_invitations(String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_pending_invitations(comma_user_id)
      when is_binary(comma_user_id) and comma_user_id != "" do
    invitations =
      from(b in OrgMemberCommaBinding,
        join: o in Organization,
        on: o.id == b.org_id,
        join: m in OrgMembership,
        on: m.org_id == b.org_id and m.user_id == b.user_id,
        left_join: inviter in User,
        on: inviter.id == b.bound_by_user_id,
        where:
          b.comma_user_id == ^comma_user_id and b.status in ["pending_acceptance", "provisioning"],
        order_by: [asc: b.created_at, asc: b.id],
        select: {b, o, inviter}
      )
      |> Repo.all()
      |> Enum.map(fn {binding, org, inviter} -> invitation_dto(binding, org, inviter) end)

    {:ok, invitations}
  end

  def list_pending_invitations(_), do: {:error, :invalid_comma_user_id}

  @doc """
  Accept a pending Team Workspace invitation.

  Idempotent and crash-safe:
    * Allows re-entry from `"provisioning"` for the same `(comma_user_id, binding_version)`.
    * Returns the existing binding + workspace summary if already `"active"` at the same version.
    * Rolls status back from `"provisioning"` to `"pending_acceptance"` (conditioned on the same
      `binding_version`) if `provision_member_workspace/1` fails before returning a workspace.
    * Compensates with `suspend_member_cap` + `suspend_member_workspace` if a concurrent revocation
      bumped `binding_version` after `provision_member_workspace/1` already created a workspace.
  """
  @spec accept_member_binding(map()) ::
          {:ok, map()} | {:error, :stale_binding_version | term()}
  def accept_member_binding(%{
        comma_user_id: comma_user_id,
        binding_id: binding_id,
        binding_version: binding_version
      })
      when is_binary(comma_user_id) and comma_user_id != "" and is_binary(binding_id) and
             is_integer(binding_version) and binding_version >= 1 do
    now = SystemsClock.utc_now()

    case mark_provisioning(binding_id, binding_version, comma_user_id, now) do
      {:ok, {:already_active, binding, org}} ->
        {:ok,
         %{
           binding: binding_dto(binding, org),
           workspace: %{
             "id" => binding.team_workspace_id,
             "kind" => "team",
             "org_id" => org.id,
             "owner_user_id" => binding.comma_user_id,
             "billing_account_id" => binding.team_billing_account_id
           }
         }}

      {:ok, {:provisioning, binding, org}} ->
        provision_and_activate(binding, org, comma_user_id)

      {:error, reason} ->
        {:error, reason}
    end
  end

  def accept_member_binding(_), do: {:error, :invalid_accept_params}

  @doc "Decline a pending Team Workspace invitation."
  @spec decline_member_binding(map()) :: :ok | {:error, :stale_binding_version | term()}
  def decline_member_binding(%{
        comma_user_id: comma_user_id,
        binding_id: binding_id,
        binding_version: binding_version
      })
      when is_binary(comma_user_id) and comma_user_id != "" and is_binary(binding_id) and
             is_integer(binding_version) and binding_version >= 1 do
    now = SystemsClock.utc_now()

    case Repo.transaction(fn ->
           binding =
             from(b in OrgMemberCommaBinding, where: b.id == ^binding_id, lock: "FOR UPDATE")
             |> Repo.one()

           cond do
             is_nil(binding) ->
               Repo.rollback(:not_found)

             binding.comma_user_id != comma_user_id ->
               Repo.rollback(:forbidden)

             binding.binding_version != binding_version ->
               Repo.rollback(:stale_binding_version)

             binding.status != "pending_acceptance" ->
               Repo.rollback(:invalid_binding_state)

             true ->
               binding
               |> OrgMemberCommaBinding.changeset(%{
                 status: "unbound",
                 binding_version: binding.binding_version + 1,
                 revoked_at: now
               })
               |> Repo.update()
               |> case do
                 {:ok, _updated} -> :ok
                 {:error, reason} -> Repo.rollback(reason)
               end
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def decline_member_binding(_), do: {:error, :invalid_decline_params}

  @doc """
  Handle notification from Comma that a member deleted their personal Comma
  account. Verifies locked identity and exact `binding_version` (never accepts
  future versions > current), atomically bumps `binding_version`, marks the
  binding `"suspended"`, enqueues durable sync, and safely suspends the
  BillingCore member cap.
  """
  @spec notify_member_account_deleted(map()) ::
          {:ok, %{binding_version: pos_integer(), status: String.t()}}
          | {:error, :stale_binding_version | term()}
  def notify_member_account_deleted(%{
        org_id: org_id,
        bft_user_id: bft_user_id,
        comma_user_id: comma_user_id,
        workspace_id: workspace_id,
        binding_id: binding_id,
        binding_version: binding_version
      })
      when is_binary(org_id) and is_binary(bft_user_id) and is_binary(comma_user_id) and
             comma_user_id != "" and is_binary(binding_id) and
             is_integer(binding_version) and binding_version >= 1 do
    now = SystemsClock.utc_now()

    tx_result =
      Repo.transaction(fn ->
        binding =
          from(b in OrgMemberCommaBinding, where: b.id == ^binding_id, lock: "FOR UPDATE")
          |> Repo.one()

        cond do
          is_nil(binding) ->
            Repo.rollback(:not_found)

          binding.org_id != org_id or binding.user_id != bft_user_id ->
            Repo.rollback(:not_found)

          not is_binary(binding.comma_user_id) or binding.comma_user_id == "" or
              binding.comma_user_id != comma_user_id ->
            Repo.rollback(:forbidden)

          is_binary(binding.team_workspace_id) and binding.team_workspace_id != "" and
              binding.team_workspace_id != workspace_id ->
            Repo.rollback(:forbidden)

          (not is_binary(binding.team_workspace_id) or binding.team_workspace_id == "") and
              not (binding.status == "provisioning" and is_binary(workspace_id) and
                       workspace_id != "") ->
            Repo.rollback(:invalid_binding_state)

          binding.binding_version > binding_version and
              binding.status in ["suspended", "unbound"] ->
            {:already_suspended, binding}

          binding.binding_version != binding_version ->
            Repo.rollback(:stale_binding_version)

          true ->
            new_version = binding.binding_version + 1
            locked_workspace_id = binding.team_workspace_id || workspace_id
            locked_comma_user_id = binding.comma_user_id

            suspend_params = %{
              binding_id: binding.id,
              binding_version: new_version,
              revoked_from_version: binding.binding_version,
              org_id: binding.org_id,
              bft_user_id: binding.user_id,
              target_workspace_id: locked_workspace_id,
              target_comma_user_id: locked_comma_user_id,
              op: "suspend",
              idempotency_key: "bft:suspend:#{binding.id}:v#{new_version}"
            }

            with {:ok, updated} <-
                   binding
                   |> OrgMemberCommaBinding.changeset(%{
                     status: "suspended",
                     binding_version: new_version,
                     team_workspace_id: locked_workspace_id,
                     revoked_at: now
                   })
                   |> Repo.update(),
                 {:ok, outbox_row} <- TeamWorkspaceSync.enqueue_suspend(suspend_params) do
              {:suspended, updated, outbox_row, suspend_params}
            else
              {:error, reason} -> Repo.rollback(reason)
            end
        end
      end)

    case tx_result do
      {:ok, {:already_suspended, binding}} ->
        # Drain any uncommitted credit-cap outbox rows (including crash-recovery
        # `commit_at_us` probes) before returning V2 to Comma, so Comma's delete
        # worker never calls `suspend_member_cap` and overwrites `updated_at`
        # before an already-committed `O1` is detected.
        with :ok <- BridgeForTeams.TeamWorkspaceBindings.settle_pending_credit_caps(binding.id) do
          {:ok, %{binding_version: binding.binding_version, status: binding.status}}
        end

      {:ok, {:suspended, updated, outbox_row, suspend_params}} ->
        # Drain any uncommitted credit-cap outbox rows before suspending the
        # BillingCore cap or returning V2 to Comma; on transient probe failure
        # return `{:error, {:transient, reason}}` so Comma replays safely.
        with :ok <-
               BridgeForTeams.TeamWorkspaceBindings.settle_pending_credit_caps(
                 suspend_params.binding_id
               ) do
          case TeamWorkspaceSync.safe_suspend_member_cap(%{
                 org_id: suspend_params.org_id,
                 bft_user_id: suspend_params.bft_user_id,
                 workspace_id: suspend_params.target_workspace_id,
                 binding_id: suspend_params.binding_id,
                 binding_version: suspend_params.binding_version
               }) do
            :ok ->
              mark_outbox_done(outbox_row, now)
              {:ok, %{binding_version: updated.binding_version, status: "suspended"}}

            {:error, _transient} ->
              # Durable outbox row remains pending for Reconciler retry.
              {:ok, %{binding_version: updated.binding_version, status: "suspended"}}
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def notify_member_account_deleted(_), do: {:error, :invalid_account_deleted_params}

  @doc """
  Resolve an active member binding and evaluate the exact conversation's
  `audience_scope` (`:internal_only | :external_or_mixed | :unknown`) via live
  Salix connect and `SalixIM.ConversationAudience` reads.

  Fail-closed: `origin_message_ref` flags may only tighten to
  `:external_or_mixed`, never relax or bypass live Salix verification.

  The sender is the member the organization knows the chat user as
  (`BridgeForTeams.ChatIdentity`); their chat link (`comma_user_id`) must
  agree with it or the answer is `{:error, :identity_conflict}`. A chat user
  the organization does not know is taken through a privately confirmed link
  (`link_confirmed`) only, else `{:error, :link_required}`. An identity that
  cannot be read (the live connect, or `identity_unavailable`) is
  `{:error, :identity_unavailable}`.
  """
  @spec resolve_verified_member_binding(map()) ::
          {:ok, map()}
          | {:error,
             :not_cft_org
             | :not_member
             | :not_bound
             | :identity_conflict
             | :link_required
             | term()}
  def resolve_verified_member_binding(
        %{org_salix_tenant_id: tenant_id, group_id: group_id} = params
      )
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    origin_message_ref = Map.get(params, :origin_message_ref)
    origin_thread_id = Map.get(params, :origin_thread_id)
    connect_id = Map.get(params, :connect_id) || extract_connect_id(origin_message_ref)

    with {:ok, org} <- get_org_by_salix_tenant(tenant_id),
         {:ok, project} <- get_active_org_project_by_group(org.id, group_id),
         connect_info = fetch_live_connect(group_id, connect_id),
         {:ok, binding} <- resolve_sender_binding(org.id, params, connect_info),
         {:ok, _org_role} <- ensure_org_member(org.id, binding.user_id) do
      can_access_group = match?({:ok, _}, Memberships.project_role(project.id, binding.user_id))

      audience_scope =
        evaluate_audience_scope(
          org.salix_tenant_id,
          group_id,
          connect_id,
          origin_message_ref,
          origin_thread_id,
          connect_info
        )

      {:ok,
       %{
         org_id: org.id,
         bft_user_id: binding.user_id,
         comma_user_id: binding.comma_user_id,
         team_workspace_id: binding.team_workspace_id,
         binding_id: binding.id,
         binding_version: binding.binding_version,
         audience_scope: audience_scope,
         can_access_group: can_access_group
       }}
    end
  end

  def resolve_verified_member_binding(_), do: {:error, :invalid_resolve_params}

  @doc """
  The name a Comma from before calls: the same verified resolution
  (`resolve_verified_member_binding/1`). Such a Comma sends no
  `link_confirmed`, so its link counts only where it agrees with the
  organization's identity.
  """
  @spec resolve_member_binding(map()) :: {:ok, map()} | {:error, term()}
  def resolve_member_binding(params), do: resolve_verified_member_binding(params)

  @doc """
  The member a chat user of an organization's Group is, with or without a
  Team binding (`BridgeForTeams.PersonalBridge.resolve_personal_sender/1`):
  the same identity rules as `resolve_verified_member_binding/1`, except
  that a member with no Team binding is still the member. A chat user the
  organization does not know is the member whose personal link or Team
  binding names their privately confirmed link's account.
  `{:ok, %{org, project, member_user_id, identity_source, audience_scope}}`,
  `identity_source` `:organization` (its own record names the chat user) or
  `:chat_link` (only the confirmed link does, which the caller then keeps
  checking).
  """
  @spec resolve_chat_member(map()) ::
          {:ok,
           %{
             org: Organization.t(),
             project: Project.t(),
             member_user_id: Ecto.UUID.t(),
             identity_source: :organization | :chat_link,
             audience_scope: :internal_only | :external_or_mixed | :unknown
           }}
          | {:error,
             :not_cft_org
             | :not_found
             | :not_member
             | :identity_conflict
             | :link_required
             | :identity_unavailable
             | :member_inactive
             | :invalid_resolve_params}
  def resolve_chat_member(%{org_salix_tenant_id: tenant_id, group_id: group_id} = params)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    origin_message_ref = Map.get(params, :origin_message_ref)
    connect_id = Map.get(params, :connect_id) || extract_connect_id(origin_message_ref)

    with {:ok, org} <- get_org_by_salix_tenant(tenant_id),
         {:ok, project} <- get_active_org_project_by_group(org.id, group_id),
         connect_info = fetch_live_connect(group_id, connect_id),
         {:ok, provider, params} <- live_identity(params, connect_info),
         {:ok, member_user_id, identity_source} <- chat_member(org.id, provider, params) do
      {:ok,
       %{
         org: org,
         project: project,
         member_user_id: member_user_id,
         identity_source: identity_source,
         audience_scope:
           evaluate_audience_scope(
             org.salix_tenant_id,
             group_id,
             connect_id,
             origin_message_ref,
             Map.get(params, :origin_thread_id),
             connect_info
           )
       }}
    end
  end

  def resolve_chat_member(_params), do: {:error, :invalid_resolve_params}

  defp chat_member(org_id, provider, params) do
    link_user = Map.get(params, :comma_user_id)

    case ChatIdentity.member(org_id, provider, params) do
      {:ok, member_id} ->
        binding = ChatIdentity.active_binding(org_id, member_id)

        with :ok <- ChatIdentity.check_link(org_id, member_id, binding, link_user),
             do: {:ok, member_id, :organization}

      :none ->
        cond do
          not (is_binary(link_user) and link_user != "") ->
            {:error, :link_required}

          Map.get(params, :link_confirmed) != true ->
            {:error, :link_required}

          member_id = ChatIdentity.linked_member(org_id, link_user) ->
            {:ok, member_id, :chat_link}

          true ->
            {:error, :not_member}
        end

      {:error, reason} = refused when reason in [:identity_unavailable, :member_inactive] ->
        refused
    end
  end

  @doc """
  Checks a chat user's link before it is confirmed (`Comma.Ports.CftBridge`):
  when the organization knows the chat user as a member, the Comma account
  must be their own (`BridgeForTeams.ChatIdentity.check_link/4`). A refusal
  is audited. An identity that cannot be read is
  `{:error, :identity_unavailable}`.
  """
  @spec verify_provider_link(map()) ::
          {:ok, %{org_id: String.t(), member_user_id: String.t() | nil}}
          | {:error, :identity_conflict | :not_cft_org | term()}
  def verify_provider_link(
        %{
          org_salix_tenant_id: tenant_id,
          group_id: group_id,
          connect_id: connect_id,
          comma_user_id: comma_user_id
        } = params
      )
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_binary(connect_id) and is_binary(comma_user_id) and comma_user_id != "" do
    with {:ok, org} <- get_org_by_salix_tenant(tenant_id),
         {:ok, _project} <- get_active_org_project_by_group(org.id, group_id),
         {:ok, provider, params} <-
           live_identity(params, fetch_live_connect(group_id, connect_id)) do
      case ChatIdentity.member(org.id, provider, params) do
        {:ok, member_id} ->
          binding = ChatIdentity.active_binding(org.id, member_id)

          case ChatIdentity.check_link(org.id, member_id, binding, comma_user_id) do
            :ok ->
              {:ok, %{org_id: org.id, member_user_id: member_id}}

            {:error, :identity_conflict} = conflict ->
              audit_provider_link(org.id, member_id, params, "denied", "identity_conflict")
              conflict
          end

        :none ->
          {:ok, %{org_id: org.id, member_user_id: nil}}

        {:error, :member_inactive} = inactive ->
          _ = audit_provider_link(org.id, nil, params, "denied", "member_inactive")
          inactive

        {:error, :identity_unavailable} = unavailable ->
          unavailable
      end
    end
  end

  def verify_provider_link(_), do: {:error, :invalid_provider_link_params}

  @doc "Audits a chat link confirmed in an organization (after `verify_provider_link/1`)."
  @spec record_provider_link_confirmed(map()) :: :ok | {:error, term()}
  def record_provider_link_confirmed(%{org_id: org_id} = params) when is_binary(org_id) do
    case audit_provider_link(org_id, Map.get(params, :member_user_id), params, "ok", nil) do
      {:ok, _audit} -> :ok
      {:error, _reason} = error -> error
    end
  end

  def record_provider_link_confirmed(_), do: {:error, :invalid_provider_link_params}

  defp audit_provider_link(org_id, member_id, params, result, reason) do
    BridgeForTeams.Observability.record_audit(%{
      org_id: org_id,
      actor_type: if(member_id, do: "user", else: "system"),
      actor_user_id: member_id,
      action: "cft.chat_link.confirm",
      resource_type: "chat_link",
      resource_id: Map.get(params, :link_id),
      result: result,
      reason_class: reason,
      metadata: %{
        "provider" => Map.get(params, :provider),
        "delivery_mode" => Map.get(params, :delivery_mode),
        "replaced_user_id" => Map.get(params, :replaced_user_id)
      }
    })
  end

  @doc """
  Two-step receipt verification before delivering a `task_request.report` back
  to a CFT conversation.

  Re-verifies:
    1. Originating project still belongs to `org_id` and is not archived.
    2. Original sender is still an org member, still has `Memberships.project_role`,
       and still holds an active binding (matching `sender_binding_id` /
       `sender_binding_version` when supplied).
    3. Recipient is still an org member and their binding matches
       `(binding_id, binding_version)` with `status == "active"`.
    4. Live Salix evaluation of the originating conversation's `audience_scope`
       is strictly `:internal_only`.
  """
  @spec verify_receipt_delivery(map()) ::
          {:ok, %{allowed: boolean(), reason: atom() | nil}} | {:error, term()}
  def verify_receipt_delivery(
        %{
          org_id: org_id,
          sender_bft_user_id: sender_bft_user_id,
          recipient_bft_user_id: recipient_bft_user_id,
          binding_id: binding_id,
          binding_version: binding_version,
          origin_group_id: origin_group_id,
          origin_message_ref: origin_message_ref
        } = params
      )
      when is_binary(org_id) and is_binary(sender_bft_user_id) and
             is_binary(recipient_bft_user_id) and is_binary(binding_id) and
             is_integer(binding_version) and is_binary(origin_group_id) do
    origin_thread_id = Map.get(params, :origin_thread_id)
    connect_id = Map.get(params, :connect_id) || extract_connect_id(origin_message_ref)

    with {:ok, org, project} <- verify_org_and_project(org_id, origin_group_id),
         :ok <- verify_sender_access(org.id, project.id, sender_bft_user_id, params),
         :ok <-
           verify_recipient_binding(
             org.id,
             recipient_bft_user_id,
             binding_id,
             binding_version
           ),
         :ok <-
           verify_internal_audience(
             org.salix_tenant_id,
             origin_group_id,
             connect_id,
             origin_message_ref,
             origin_thread_id
           ) do
      {:ok, %{allowed: true, reason: nil}}
    else
      {:deny, reason} -> {:ok, %{allowed: false, reason: reason}}
    end
  end

  def verify_receipt_delivery(_), do: {:error, :invalid_receipt_verify_params}

  @doc "List all active Team Comma Workspace bindings in an organization."
  @spec list_active_org_bindings(Ecto.UUID.t()) :: {:ok, [map()]} | {:error, term()}
  def list_active_org_bindings(org_id) when is_binary(org_id) do
    case Ecto.UUID.cast(org_id) do
      {:ok, uuid} ->
        rows =
          from(b in OrgMemberCommaBinding,
            join: m in OrgMembership,
            on: m.org_id == b.org_id and m.user_id == b.user_id,
            join: u in User,
            on: u.id == b.user_id,
            where:
              b.org_id == ^uuid and b.status == "active" and
                not is_nil(b.comma_user_id) and not is_nil(b.team_workspace_id),
            order_by: [asc_nulls_last: u.name, asc_nulls_last: u.email, asc: u.id],
            select: {b, u}
          )
          |> Repo.all()
          |> Enum.map(fn {b, u} ->
            %{
              binding_id: b.id,
              binding_version: b.binding_version,
              org_id: b.org_id,
              bft_user_id: b.user_id,
              comma_user_id: b.comma_user_id,
              comma_email: b.comma_email,
              team_workspace_id: b.team_workspace_id,
              team_billing_account_id: b.team_billing_account_id,
              name: u.name || u.email,
              email: u.email
            }
          end)

        {:ok, rows}

      :error ->
        {:error, :invalid_org_id}
    end
  end

  def list_active_org_bindings(_), do: {:error, :invalid_org_id}

  @doc "Reads the organization's member personal IM policy (`BridgeForTeams.MemberImPolicy`)."
  @spec member_im_policy(Ecto.UUID.t()) ::
          {:ok,
           %{
             require_directory_email_match: boolean(),
             personal_im_attribution_suffix: boolean(),
             disabled_personal_im_capabilities: [String.t()]
           }}
          | {:error, :invalid_org_id | :not_found}
  def member_im_policy(org_id), do: BridgeForTeams.MemberImPolicy.for_org(org_id)

  @doc """
  List Agent Swarms (projects) in `org_id` accessible to `bft_user_id`, strictly
  enforcing active Team Workspace binding and `Memberships.project_role/2` RBAC
  in a single bounded query (zero N+1).
  """
  @spec list_accessible_swarms(Ecto.UUID.t(), Ecto.UUID.t()) :: {:ok, [map()]} | {:error, term()}
  def list_accessible_swarms(org_id, bft_user_id)
      when is_binary(org_id) and is_binary(bft_user_id) do
    with {:ok, org_uuid} <- cast_uuid(org_id, :invalid_org_id),
         {:ok, user_uuid} <- cast_uuid(bft_user_id, :invalid_user_id),
         {:ok, org_role} <- ensure_org_member(org_uuid, user_uuid),
         :ok <- require_active_org_binding(org_uuid, user_uuid) do
      swarms =
        if BridgeForTeams.SwarmGovernance.org_derived_admin?(org_uuid, org_role) do
          org_uuid
          |> Projects.list_projects(kinds: Memberships.conversable_kinds(org_role))
          |> Enum.map(&swarm_dto(&1, "admin"))
        else
          from(p in Project,
            join: m in ProjectMembership,
            on: m.project_id == p.id,
            where:
              p.org_id == ^org_uuid and m.user_id == ^user_uuid and is_nil(p.archived_at) and
                p.kind == "standard",
            order_by: [asc: p.name, asc: p.id],
            select: {p, m.role}
          )
          |> Repo.all()
          |> Enum.map(fn {project, role} -> swarm_dto(project, role) end)
        end

      {:ok, swarms}
    end
  end

  def list_accessible_swarms(_, _), do: {:error, :invalid_swarm_query}

  @doc """
  Send a message from a Team Comma Workspace to a CFT Agent Swarm, enforcing
  active Team Workspace binding, `Memberships.project_role/2` RBAC, the
  Swarm's inbound whitelist (`BridgeForTeams.InboundPrincipals.authorize_sender/2`:
  while it is on, only an org owner or an explicit grant holder, else
  `{:error, :inbound_whitelist_denied}`), and billing to `ba_teams_<org.id>`
  via `BridgeForTeams.Agents.deliver/3`.

  Normalizes `SalixAgent.deliver/3`'s `{:ok, :created | :duplicate}` response
  to a map matching the `Comma.Ports.CftBridge` contract and forwards a stable
  `source_message_id` for idempotent delivery.
  """
  @spec send_to_swarm(Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def send_to_swarm(org_id, bft_user_id, swarm_id, payload)
      when is_binary(org_id) and is_binary(bft_user_id) and is_binary(swarm_id) and
             is_map(payload) do
    with {:ok, org_uuid} <- cast_uuid(org_id, :invalid_org_id),
         {:ok, user_uuid} <- cast_uuid(bft_user_id, :invalid_user_id),
         {:ok, swarm_uuid} <- cast_uuid(swarm_id, :invalid_swarm_id),
         {:ok, source_message_id} <- require_source_message_id(payload),
         {:ok, org} <- Orgs.get_org(org_uuid),
         {:ok, _org_role} <- ensure_org_member(org.id, user_uuid),
         :ok <- require_active_org_binding(org.id, user_uuid),
         {:ok, project} <- get_active_org_project(org.id, swarm_uuid),
         {:ok, _project_role} <- require_project_access(project, user_uuid),
         :ok <- BridgeForTeams.InboundPrincipals.authorize_sender(project, user_uuid),
         {:ok, _seats_or_unmanaged} <- BillingCore.TeamsAccess.check(org.billing_account_id),
         {:ok, router} <- find_project_router(project.id) do
      delivery_payload =
        payload
        |> Map.put("org_id", org.id)
        |> Map.put("bft_user_id", user_uuid)
        |> Map.put("billing_account_id", org.billing_account_id)
        |> Map.put("source_message_id", source_message_id)

      case Agents.deliver(router, delivery_payload,
             actor_user_id: user_uuid,
             source_message_id: source_message_id
           ) do
        {:ok, status} when is_atom(status) ->
          {:ok,
           %{
             "delivered" => true,
             "status" => Atom.to_string(status),
             "swarm_id" => project.id,
             "salix_group_id" => project.salix_group_id,
             "router_agent_id" => router.salix_agent_id,
             "source_message_id" => source_message_id
           }}

        {:ok, %{} = map} ->
          {:ok,
           map
           |> Map.put_new("delivered", true)
           |> Map.put_new("swarm_id", project.id)
           |> Map.put_new("salix_group_id", project.salix_group_id)
           |> Map.put_new("router_agent_id", router.salix_agent_id)
           |> Map.put_new("source_message_id", source_message_id)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def send_to_swarm(_, _, _, _), do: {:error, :invalid_send_params}

  @doc """
  Live org authorization of a Comma principal acting through its Team
  Workspace. Delegates to `BridgeForTeams.TeamWorkspaceAdminAuth` and returns
  a plain-data context. `opts` accepts `:request_id` and `:operation`
  (the audited name of a `:manage_tenant_config` write).
  """
  @spec authorize_org_action(map(), map(), atom() | String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def authorize_org_action(principal, org_ref, capability, opts) when is_map(opts) do
    with {:ok, ctx} <-
           TeamWorkspaceAdminAuth.authorize_org_action(
             principal,
             org_ref,
             capability,
             admin_auth_opts(opts)
           ) do
      {:ok, TeamWorkspaceAdminAuth.context_dto(ctx)}
    end
  end

  def authorize_org_action(_, _, _, _), do: {:error, :invalid_principal}

  @doc "Live org context of a Comma principal without a role check (plain data)."
  @spec resolve_member_context(map(), map()) :: {:ok, map()} | {:error, term()}
  def resolve_member_context(principal, org_ref) do
    with {:ok, ctx} <- TeamWorkspaceAdminAuth.resolve_member_context(principal, org_ref) do
      {:ok, TeamWorkspaceAdminAuth.context_dto(ctx)}
    end
  end

  # ---- member writes from a Team Workspace (`TeamWorkspaceAdminMembers`) ----
  # Each authorizes `:manage_members` live and writes in one transaction.
  # `opts` accepts `:request_id`.

  @doc "Invite a person to the org and a Team Workspace in one step."
  @spec invite_team_member(map(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def invite_team_member(principal, org_ref, params, opts) when is_map(opts),
    do: TeamWorkspaceAdminMembers.invite_member(principal, org_ref, params, admin_auth_opts(opts))

  def invite_team_member(_, _, _, _), do: {:error, :invalid_params}

  @doc "Change a member's org role (owner transfer included)."
  @spec update_team_member_role(map(), map(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def update_team_member_role(principal, org_ref, bft_user_id, role, opts) when is_map(opts),
    do:
      TeamWorkspaceAdminMembers.update_member_role(
        principal,
        org_ref,
        bft_user_id,
        role,
        admin_auth_opts(opts)
      )

  def update_team_member_role(_, _, _, _, _), do: {:error, :invalid_params}

  @doc "Set a member's monthly Team Workspace credit cap."
  @spec update_team_member_cap(map(), map(), String.t(), map(), map()) ::
          {:ok, map()} | {:error, term()}
  def update_team_member_cap(principal, org_ref, bft_user_id, params, opts) when is_map(opts),
    do:
      TeamWorkspaceAdminMembers.update_member_cap(
        principal,
        org_ref,
        bft_user_id,
        params,
        admin_auth_opts(opts)
      )

  def update_team_member_cap(_, _, _, _, _), do: {:error, :invalid_params}

  @doc "Suspend a member's Team Workspace and keep their org membership."
  @spec unbind_team_member_workspace(map(), map(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def unbind_team_member_workspace(principal, org_ref, bft_user_id, opts) when is_map(opts),
    do:
      TeamWorkspaceAdminMembers.unbind_member_workspace(
        principal,
        org_ref,
        bft_user_id,
        admin_auth_opts(opts)
      )

  def unbind_team_member_workspace(_, _, _, _), do: {:error, :invalid_params}

  @doc "Remove a member from the org (their Team Workspace is suspended)."
  @spec remove_team_member(map(), map(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def remove_team_member(principal, org_ref, bft_user_id, opts) when is_map(opts),
    do:
      TeamWorkspaceAdminMembers.remove_member(
        principal,
        org_ref,
        bft_user_id,
        admin_auth_opts(opts)
      )

  def remove_team_member(_, _, _, _), do: {:error, :invalid_params}

  @doc """
  The org icon data URL, or nil when the org has none. Display data for
  Comma's Team Workspace icon endpoint, which authorizes the caller first.
  """
  @spec get_org_icon(term()) :: {:ok, String.t() | nil} | {:error, :not_found}
  def get_org_icon(org_id) when is_binary(org_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(org_id),
         {icon} <- Repo.one(from(o in Organization, where: o.id == ^uuid, select: {o.icon})) do
      {:ok, icon}
    else
      _ -> {:error, :not_found}
    end
  end

  def get_org_icon(_org_id), do: {:error, :not_found}

  @doc "Comma Admin: one page of Organizations (`BridgeForTeams.CommaAdminOrgs`)."
  defdelegate list_orgs_for_admin(params), to: BridgeForTeams.CommaAdminOrgs

  @doc "Comma Admin: one Organization with its counts (`BridgeForTeams.CommaAdminOrgs`)."
  defdelegate get_org_for_admin(org_id), to: BridgeForTeams.CommaAdminOrgs

  @doc """
  Records a member's block or unblock of a colleague (Comma Task requests to
  their Team Workspace) in the org's audit log, as `team_workspace.colleague_blocked`
  or `team_workspace.colleague_unblocked`.
  """
  @spec record_colleague_block(map()) :: :ok | {:error, term()}
  def record_colleague_block(
        %{org_id: org_id, action: action, comma_user_id: comma_user_id, workspace_id: ws} =
          params
      )
      when action in ["blocked", "unblocked"] do
    with {:ok, org_uuid} <- Ecto.UUID.cast(org_id),
         {:ok, _audit} <-
           BridgeForTeams.Observability.record_audit(%{
             org_id: org_uuid,
             actor_type: "user",
             actor_user_id: uuid_or_nil(params[:actor_bft_user_id]),
             action: "team_workspace.colleague_" <> action,
             resource_type: "org_member",
             resource_id: params[:colleague_bft_user_id],
             result: "ok",
             metadata: %{
               "source" => "comma",
               "comma_user_id" => comma_user_id,
               "workspace_id" => ws
             }
           }) do
      :ok
    else
      :error -> {:error, :invalid_params}
      {:error, _reason} = error -> error
    end
  end

  def record_colleague_block(_params), do: {:error, :invalid_params}

  defp uuid_or_nil(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  @doc "Find or create the BFT user for a registered Comma principal's verified email."
  @spec find_or_create_bft_user_for_comma_user(map()) :: {:ok, map()} | {:error, term()}
  def find_or_create_bft_user_for_comma_user(principal) do
    case TeamWorkspaceAdminAuth.find_or_create_bft_user_for_comma_user(principal) do
      {:ok, %User{} = user} -> {:ok, %{bft_user_id: user.id, email: user.email}}
      {:error, %Ecto.Changeset{}} -> {:error, :invalid_bft_user}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Create (or resume) a self-serve Organization and the caller's Team Comma
  Workspace in it. Delegates to `BridgeForTeams.SelfServeTeamWorkspace`.
  """
  @spec create_self_serve_team_workspace(map(), map()) :: {:ok, map()} | {:error, atom()}
  def create_self_serve_team_workspace(principal, params)
      when is_map(principal) and is_map(params),
      do: SelfServeTeamWorkspace.create_team_workspace(principal, params)

  def create_self_serve_team_workspace(_principal, _params), do: {:error, :invalid_params}

  @doc "Organizations whose only owner is this Comma user (blocks account deletion)."
  @spec sole_owner_orgs_for_comma_user(String.t()) :: {:ok, [map()]} | {:error, atom()}
  def sole_owner_orgs_for_comma_user(comma_user_id),
    do: SelfServeTeamWorkspace.sole_owner_orgs_for_comma_user(comma_user_id)

  @doc """
  Update the caller's org profile (`TeamWorkspaceAdminGeneral.update_org_general/4`).
  `opts` accepts `:request_id`.
  """
  @spec update_org_general(map(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def update_org_general(principal, org_ref, attrs, opts) when is_map(opts),
    do:
      TeamWorkspaceAdminGeneral.update_org_general(
        principal,
        org_ref,
        attrs,
        admin_auth_opts(opts)
      )

  def update_org_general(_, _, _, _), do: {:error, :invalid_principal}

  @doc """
  Update the caller's org model policy (`TeamWorkspaceAdminGeneral.update_org_models/4`).
  `opts` accepts `:request_id`.
  """
  @spec update_org_models(map(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def update_org_models(principal, org_ref, attrs, opts) when is_map(opts),
    do:
      TeamWorkspaceAdminGeneral.update_org_models(
        principal,
        org_ref,
        attrs,
        admin_auth_opts(opts)
      )

  def update_org_models(_, _, _, _), do: {:error, :invalid_principal}

  @doc """
  One page of the caller's org Agent Swarms with their usage
  (`TeamWorkspaceAdminSwarms.swarm_usage/4`, org `owner` only). `opts`
  accepts `:request_id`.
  """
  @spec get_team_swarm_usage(map(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def get_team_swarm_usage(principal, org_ref, params, opts) when is_map(opts),
    do: TeamWorkspaceAdminSwarms.swarm_usage(principal, org_ref, params, admin_auth_opts(opts))

  def get_team_swarm_usage(_, _, _, _), do: {:error, :invalid_principal}

  @doc """
  One swarm's models (`TeamWorkspaceAdminSwarms.swarm_models/4`, org `owner`
  only). `opts` accepts `:request_id`.
  """
  @spec get_team_swarm_models(map(), map(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def get_team_swarm_models(principal, org_ref, swarm_id, opts) when is_map(opts),
    do: TeamWorkspaceAdminSwarms.swarm_models(principal, org_ref, swarm_id, admin_auth_opts(opts))

  def get_team_swarm_models(_, _, _, _), do: {:error, :invalid_principal}

  @doc """
  Set or clear a swarm's default Task model (`params`: `swarm_id`, `model`;
  `TeamWorkspaceAdminSwarms.set_swarm_task_model/4`, org `owner` only).
  """
  @spec set_team_swarm_task_model(map(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def set_team_swarm_task_model(principal, org_ref, params, opts)
      when is_map(params) and is_map(opts),
      do:
        TeamWorkspaceAdminSwarms.set_swarm_task_model(
          principal,
          org_ref,
          params,
          admin_auth_opts(opts)
        )

  def set_team_swarm_task_model(_, _, _, _), do: {:error, :invalid_params}

  @doc """
  Set or clear the model of a swarm's Router (`params`: `swarm_id`, `model`;
  `TeamWorkspaceAdminSwarms.set_swarm_agent_model/4`, org `owner` only).
  """
  @spec set_team_swarm_agent_model(map(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def set_team_swarm_agent_model(principal, org_ref, params, opts)
      when is_map(params) and is_map(opts),
      do:
        TeamWorkspaceAdminSwarms.set_swarm_agent_model(
          principal,
          org_ref,
          params,
          admin_auth_opts(opts)
        )

  def set_team_swarm_agent_model(_, _, _, _), do: {:error, :invalid_params}

  @doc """
  Team Workspace settings overview of the caller's org (plain data). Delegates
  to `BridgeForTeams.TeamWorkspaceAdminRead.org_overview/3`, which authorizes
  `:read_org` live. `opts` accepts `:request_id`.
  """
  @spec get_team_admin_overview(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def get_team_admin_overview(principal, org_ref, opts) when is_map(opts),
    do: TeamWorkspaceAdminRead.org_overview(principal, org_ref, admin_auth_opts(opts))

  def get_team_admin_overview(_, _, _), do: {:error, :invalid_principal}

  @doc "One page of the caller's org member directory (`TeamWorkspaceAdminRead.list_org_members/4`)."
  @spec list_team_admin_members(map(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def list_team_admin_members(principal, org_ref, params, opts)
      when is_map(params) and is_map(opts),
      do:
        TeamWorkspaceAdminRead.list_org_members(principal, org_ref, params, admin_auth_opts(opts))

  def list_team_admin_members(_, _, _, _), do: {:error, :invalid_page}

  @doc "The caller's org icon bytes (`TeamWorkspaceAdminRead.org_icon/3`)."
  @spec get_team_admin_icon(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def get_team_admin_icon(principal, org_ref, opts) when is_map(opts),
    do: TeamWorkspaceAdminRead.org_icon(principal, org_ref, admin_auth_opts(opts))

  def get_team_admin_icon(_, _, _), do: {:error, :invalid_principal}

  @doc """
  The Comma principal leaves the org of its Team Workspace (self-leave).

  One transaction authorizes `:leave_org` under the org row lock, removes the
  live `OrgMembership` with a `self_leave` audit row, and suspends the
  binding (`binding_version` bump and durable `TeamWorkspaceSync` row). The
  Comma Workspace is suspended online after commit; when that fails, the
  outbox row converges it and `sync` is `"pending_sync"`. The suspended
  Workspace keeps its data, and a later re-invite reactivates it.

  The org's only owner gets `{:error, :sole_owner_must_transfer}` and nothing
  changes. `opts` accepts `:request_id`.
  """
  @spec leave_org(map(), map(), map()) ::
          {:ok,
           %{
             status: String.t(),
             org_id: String.t(),
             workspace_id: String.t(),
             binding_id: String.t(),
             binding_version: pos_integer(),
             sync: String.t()
           }}
          | {:error, term()}
  def leave_org(principal, org_ref, opts) when is_map(opts) do
    case TeamWorkspaceAdminAuth.run_org_action(
           principal,
           org_ref,
           :leave_org,
           &leave_org_in_tx/1,
           [lock_org: true] ++ admin_auth_opts(opts)
         ) do
      {:ok, {left, removal}} ->
        sync = Memberships.settle_org_member_removal(removal)
        {:ok, Map.put(left, :sync, Atom.to_string(sync))}

      {:error, :last_owner} ->
        {:error, :sole_owner_must_transfer}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def leave_org(_, _, _), do: {:error, :invalid_principal}

  defp leave_org_in_tx(ctx) do
    audit_opts =
      ctx
      |> TeamWorkspaceAdminAuth.audit_opts()
      |> Keyword.update!(:audit_metadata, &Map.put(&1, "self_leave", true))

    with {:ok, removal} <-
           Memberships.remove_org_member_in_tx(ctx.org.id, ctx.bft_user.id, audit_opts) do
      binding_version =
        case removal.cascade_sync do
          {_outbox_row, %{binding_version: version}} -> version
          nil -> ctx.binding.binding_version
        end

      {:ok,
       {%{
          status: "left",
          org_id: ctx.org.id,
          workspace_id: ctx.workspace_id,
          binding_id: ctx.binding.id,
          binding_version: binding_version
        }, removal}}
    end
  end

  defp admin_auth_opts(opts) do
    request_id =
      case Map.get(opts, :request_id) do
        id when is_binary(id) and id != "" -> [request_id: id]
        _ -> []
      end

    case Map.get(opts, :operation) do
      op when is_binary(op) and op != "" -> [{:operation, op} | request_id]
      _ -> request_id
    end
  end

  # ---- live audience_scope evaluation (fail-closed) ----

  @external_channel_types ~w(ext_shared external shared)
  @external_chat_types ~w(external mixed group_external)

  @doc false
  @spec evaluate_audience_scope(
          String.t(),
          String.t(),
          String.t() | nil,
          term(),
          String.t() | nil,
          {:ok, map()} | :error | nil
        ) :: :internal_only | :external_or_mixed | :unknown
  def evaluate_audience_scope(
        tenant_id,
        group_id,
        connect_id,
        origin_message_ref,
        origin_thread_id,
        preloaded_connect \\ nil
      ) do
    case origin_message_ref do
      %{} = ref when map_size(ref) > 0 ->
        ctx = extract_ref_context(ref)

        with :ok <- verify_ref_consistency(group_id, connect_id, ref, ctx, origin_thread_id),
             effective_connect_id
             when is_binary(effective_connect_id) and effective_connect_id != "" <-
               connect_id || fetch_any(ctx, ["connect_id"]) || fetch_any(ref, ["connect_id"]) do
          # Explicit flags in origin_message_ref may ONLY tighten to :external_or_mixed,
          # never relax or bypass live Salix verification.
          if explicitly_external_ref?(ctx, ref) do
            :external_or_mixed
          else
            connect_result =
              preloaded_connect || fetch_live_connect(group_id, effective_connect_id)

            case connect_result do
              {:ok, connect} ->
                # Only Slack / Feishu / Lark connects emit explicit `member_scope`.
                # Telegram / QQ / WeCom omit it and must NEVER default to "organization".
                connect_scope = fetch_any(connect, ["member_scope"])

                cond do
                  connect_scope == "external" ->
                    :external_or_mixed

                  connect_scope == "organization" ->
                    evaluate_live_conversation_structure(
                      tenant_id,
                      group_id,
                      effective_connect_id,
                      ctx
                    )

                  true ->
                    :unknown
                end

              _unavailable_or_missing ->
                :unknown
            end
          end
        else
          _ -> :unknown
        end

      _missing_or_unstructured ->
        :unknown
    end
  end

  # Single-hop live authoritative audience verification on the Salix node
  # (`SalixIM.ConversationAudience.verify_conversation_audience/2`). Never trusts
  # cached `ScopeFact.observed_at` or stale member lists; fails closed to
  # `:unknown` on any error or unsupported response.
  defp evaluate_live_conversation_structure(tenant_id, group_id, connect_id, ctx) do
    scope_id = fetch_any(ctx, ["channel_id", "chat_id", "conversation_id"])

    if is_binary(scope_id) and scope_id != "" do
      case SalixClient.call_optional(:verify_conversation_audience, [
             tenant_id,
             group_id,
             connect_id,
             scope_id
           ]) do
        {:ok, scope} when scope in [:internal_only, :external_or_mixed, :unknown] ->
          scope

        _error_or_unsupported ->
          :unknown
      end
    else
      :unknown
    end
  end

  defp verify_ref_consistency(group_id, connect_id, ref, ctx, origin_thread_id) do
    ref_group = fetch_any(ref, ["group_id"]) || fetch_any(ctx, ["group_id"])
    ref_connect = fetch_any(ctx, ["connect_id"]) || fetch_any(ref, ["connect_id"])

    ref_thread =
      fetch_any(ctx, ["thread_ts", "message_thread_id", "root_message_id"]) ||
        fetch_any(ref, ["thread_ts", "origin_thread_id"])

    has_origin_thread? = is_binary(origin_thread_id) and origin_thread_id != ""
    has_ref_thread? = is_binary(ref_thread) and ref_thread != ""

    cond do
      is_binary(ref_group) and ref_group != "" and ref_group != group_id ->
        :mismatch

      is_binary(connect_id) and connect_id != "" and is_binary(ref_connect) and ref_connect != "" and
          ref_connect != connect_id ->
        :mismatch

      (has_origin_thread? or has_ref_thread?) and origin_thread_id != ref_thread ->
        :mismatch

      true ->
        :ok
    end
  end

  defp fetch_live_connect(group_id, connect_id)
       when is_binary(group_id) and is_binary(connect_id) and connect_id != "" do
    case SalixClient.impl().list_group_im_connects(group_id, nil) do
      {:ok, connects} when is_list(connects) ->
        case Enum.find(connects, fn c ->
               (c["connect_id"] || c["id"] || c[:connect_id] || c[:id]) == connect_id
             end) do
          %{} = connect -> {:ok, connect}
          nil -> :error
        end

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp fetch_live_connect(_, _), do: :error

  defp extract_ref_context(ref) do
    case fetch_any(ref, ["context", "provider_context"]) do
      %{} = ctx -> ctx
      _ -> ref
    end
  end

  defp extract_connect_id(%{} = ref) do
    ctx = extract_ref_context(ref)
    fetch_any(ctx, ["connect_id"]) || fetch_any(ref, ["connect_id"])
  end

  defp extract_connect_id(_), do: nil

  defp explicitly_external_ref?(ctx, ref) do
    explicit_scope = fetch_any(ctx, ["audience_scope"]) || fetch_any(ref, ["audience_scope"])

    explicit_scope in [:external_or_mixed, "external_or_mixed"] or
      true_flag?(ctx, ref, "is_ext_shared") or
      true_flag?(ctx, ref, "is_external") or
      true_flag?(ctx, ref, "external") or
      true_flag?(ctx, ref, "shared") or
      true_flag?(ctx, ref, "has_external_participants") or
      fetch_any(ctx, ["channel_type"]) in @external_channel_types or
      fetch_any(ctx, ["chat_type"]) in @external_chat_types
  end

  defp true_flag?(ctx, ref, key) do
    fetch_any(ctx, [key]) == true or fetch_any(ref, [key]) == true
  end

  defp fetch_any(%{} = map, keys) do
    Enum.reduce_while(keys, nil, fn key, _acc ->
      case fetch_key(map, key) do
        {:ok, val} when not is_nil(val) -> {:halt, val}
        _ -> {:cont, nil}
      end
    end)
  end

  defp fetch_any(_, _), do: nil

  defp fetch_key(map, key) do
    case Map.fetch(map, key) do
      {:ok, _} = found ->
        found

      :error ->
        try do
          atom_key = String.to_existing_atom(key)
          Map.fetch(map, atom_key)
        rescue
          ArgumentError -> :error
        end
    end
  end

  # ---- internal helpers ----

  defp provision_and_activate(binding, org, comma_user_id) do
    # Settle any uncommitted credit-cap updates (including crash-recovery
    # `commit_at_us` probes) BEFORE issuing `provision_member_workspace` RPC, so
    # Comma/Billing never upsert a new generation cap and overwrite the prior
    # cap's `updated_at` before an already-committed `O1` is detected.
    with :ok <- BridgeForTeams.TeamWorkspaceBindings.settle_pending_credit_caps(binding.id),
         {:ok, pool} <- TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id) do
      provision_params =
        %{
          org_id: org.id,
          org_name: org.name,
          org_salix_tenant_id: org.salix_tenant_id,
          bft_user_id: binding.user_id,
          comma_user_id: comma_user_id,
          binding_id: binding.id,
          binding_version: binding.binding_version,
          idempotency_key: "bft:provision:#{binding.id}:v#{binding.binding_version}"
        }
        |> Map.merge(TeamWorkspaceProjection.provision_fields(org, binding.user_id))

      case CommaTeamWorkspace.impl().provision_member_workspace(provision_params) do
        {:ok, workspace} ->
          activate_provisioned_workspace(binding, org, pool, comma_user_id, workspace)

        {:error, reason} ->
          if pre_creation_refusal?(reason) do
            revert_provisioning_to_pending(binding.id, binding.binding_version)
          end

          {:error, reason}
      end
    else
      {:error, reason} ->
        if pre_creation_refusal?(reason) do
          revert_provisioning_to_pending(binding.id, binding.binding_version)
        end

        {:error, reason}
    end
  end

  defp pre_creation_refusal?(reason)
       when reason in [
              :missing_comma_user_id,
              :invalid_params,
              :forbidden,
              :not_found,
              :user_not_found,
              :org_not_found,
              :validation_error
            ],
       do: true

  defp pre_creation_refusal?({:validation_error, _}), do: true
  defp pre_creation_refusal?(_), do: false

  defp activate_provisioned_workspace(binding, org, pool, comma_user_id, workspace) do
    with :ok <- BridgeForTeams.TeamWorkspaceBindings.settle_pending_credit_caps(binding.id),
         {:ok, workspace_id, member_billing_account_id} <- extract_workspace_identity(workspace),
         {:ok, _cap} <-
           TeamWorkspacePools.upsert_member_cap(%{
             member_billing_account_id: member_billing_account_id,
             pool_billing_account_id: pool.pool_billing_account_id,
             org_id: org.id,
             bft_user_id: binding.user_id,
             comma_user_id: comma_user_id,
             workspace_id: workspace_id,
             binding_id: binding.id,
             binding_version: binding.binding_version,
             # The cap chosen at invitation, else the pool default.
             cap_credits: binding.initial_cap_credits,
             actor_user_id: binding.bound_by_user_id
           }),
         {:ok, active_binding} <-
           finalize_active_binding(
             binding.id,
             binding.binding_version,
             workspace_id,
             member_billing_account_id
           ) do
      {:ok,
       %{
         binding: binding_dto(active_binding, org),
         workspace: workspace
       }}
    else
      {:error, :stale_binding_version} ->
        # Concurrent revocation superseded this binding after Comma created workspace_id.
        # Only compensate when DB confirms a real revocation, reusing its exact revocation version.
        case extract_workspace_identity(workspace) do
          {:ok, workspace_id, _ba_id} ->
            compensate_stale_provision(binding, comma_user_id, workspace_id)

          _ ->
            :ok
        end

        {:error, :stale_binding_version}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp compensate_stale_provision(binding, comma_user_id, workspace_id) do
    case find_matching_revocation_outbox(
           binding.id,
           binding.binding_version,
           comma_user_id,
           workspace_id
         ) do
      {:ok, %{binding_version: revocation_version, billing_workspace_id: billing_ws_id}} ->
        _ =
          TeamWorkspaceSync.perform(%{
            "op" => "suspend",
            "binding_id" => binding.id,
            "binding_version" => revocation_version,
            "org_id" => binding.org_id,
            "bft_user_id" => binding.user_id,
            "billing_workspace_id" => billing_ws_id,
            "target_workspace_id" => workspace_id,
            "target_comma_user_id" => comma_user_id,
            "idempotency_key" =>
              "bft:compensate:#{binding.id}:v#{revocation_version}:#{workspace_id}"
          })

        :ok

      :none ->
        :ok
    end
  end

  # Only replay the exact durable revocation outbox row that targeted this
  # `(binding_id, comma_user_id)` generation at a version strictly above
  # `expected_version`. Prefer an exact `target_workspace_id == workspace_id`
  # match; otherwise match the earliest pre-revocation (`target_workspace_id == nil`)
  # row and preserve `billing_workspace_id: nil` so BillingCore's `(v, nil)`
  # watermark is never collided with while Comma suspends `workspace_id`.
  defp find_matching_revocation_outbox(binding_id, expected_version, comma_user_id, workspace_id) do
    rows =
      from(r in BridgeForTeams.Schema.ReconcileOutbox,
        where:
          r.aggregate == "team_workspace_binding" and r.aggregate_id == ^binding_id and
            r.op == "team_workspace_sync",
        order_by: [asc: r.created_at, asc: r.id]
      )
      |> Repo.all()

    matching =
      Enum.filter(rows, fn row ->
        payload = row.payload || %{}
        v = payload["binding_version"]
        revoked_from = payload["revoked_from_version"]
        row_comma_user_id = payload["target_comma_user_id"]
        row_workspace_id = payload["target_workspace_id"]

        workspace_matches? =
          is_nil(row_workspace_id) or row_workspace_id == "" or row_workspace_id == workspace_id

        payload["op"] == "suspend" and revoked_from == expected_version and is_integer(v) and
          v > expected_version and row_comma_user_id == comma_user_id and workspace_matches?
      end)

    chosen =
      Enum.find(matching, fn row ->
        (row.payload || %{})["target_workspace_id"] == workspace_id
      end) ||
        List.first(matching)

    case chosen do
      nil ->
        :none

      row ->
        payload = row.payload || %{}

        {:ok,
         %{
           binding_version: payload["binding_version"],
           billing_workspace_id: payload["target_workspace_id"]
         }}
    end
  end

  defp revert_provisioning_to_pending(binding_id, expected_version) do
    from(b in OrgMemberCommaBinding,
      where:
        b.id == ^binding_id and b.binding_version == ^expected_version and
          b.status == "provisioning"
    )
    |> Repo.update_all(set: [status: "pending_acceptance"])

    :ok
  end

  defp claim_one(%OrgMemberCommaBinding{} = binding, comma_user_id, normalized_email) do
    Repo.transaction(fn ->
      # The org row lock first, then the binding (`OrgCommaAccounts`).
      with {:error, reason} <-
             OrgCommaAccounts.claim(binding.org_id, binding.user_id, comma_user_id) do
        Repo.rollback(reason)
      end

      locked =
        from(b in OrgMemberCommaBinding, where: b.id == ^binding.id, lock: "FOR UPDATE")
        |> Repo.one()

      case locked do
        %OrgMemberCommaBinding{
          status: status,
          comma_user_id: current_uid,
          comma_email: ^normalized_email,
          binding_version: version
        }
        when status in ["pending_signup", "pending_acceptance"] and
               version == binding.binding_version and
               (is_nil(current_uid) or current_uid == comma_user_id) ->
          with {:ok, _org_role} <- ensure_org_member(locked.org_id, locked.user_id),
               {:ok, updated} <-
                 locked
                 |> OrgMemberCommaBinding.changeset(%{
                   comma_user_id: comma_user_id,
                   status: "pending_acceptance"
                 })
                 |> Repo.update() do
            updated
          else
            {:error, reason} -> Repo.rollback(reason)
          end

        _ ->
          Repo.rollback(:not_claimable)
      end
    end)
  end

  # The org row lock before the binding's, the order every account write
  # takes (`OrgCommaAccounts`). A binding's org never changes, so it is read
  # unlocked first.
  defp lock_binding_org(binding_id) do
    case Repo.one(from(b in OrgMemberCommaBinding, where: b.id == ^binding_id, select: b.org_id)) do
      nil ->
        Repo.rollback(:not_found)

      org_id ->
        with {:error, reason} <- OrgCommaAccounts.lock_org(org_id) do
          Repo.rollback(reason)
        end
    end
  end

  defp mark_provisioning(binding_id, binding_version, comma_user_id, now) do
    Repo.transaction(fn ->
      lock_binding_org(binding_id)

      binding =
        from(b in OrgMemberCommaBinding, where: b.id == ^binding_id, lock: "FOR UPDATE")
        |> Repo.one()

      cond do
        is_nil(binding) ->
          Repo.rollback(:not_found)

        binding.comma_user_id != comma_user_id ->
          Repo.rollback(:forbidden)

        binding.binding_version != binding_version ->
          Repo.rollback(:stale_binding_version)

        binding.status == "active" and is_binary(binding.team_workspace_id) ->
          case Repo.get(Organization, binding.org_id) do
            %Organization{} = org -> {:already_active, binding, org}
            nil -> Repo.rollback(:org_not_found)
          end

        binding.status not in ["pending_acceptance", "provisioning"] ->
          Repo.rollback(:invalid_binding_state)

        true ->
          with {:ok, _role} <- ensure_org_member(binding.org_id, binding.user_id),
               :ok <- OrgCommaAccounts.claim(binding.org_id, binding.user_id, comma_user_id),
               %Organization{} = org <- Repo.get(Organization, binding.org_id),
               :ok <- BridgeForTeams.TeamWorkspaceSeats.check_capacity(org, :activate),
               {:ok, updated} <-
                 binding
                 |> OrgMemberCommaBinding.changeset(%{
                   status: "provisioning",
                   accepted_at: binding.accepted_at || now
                 })
                 |> Repo.update() do
            {:provisioning, updated, org}
          else
            nil -> Repo.rollback(:org_not_found)
            {:error, reason} -> Repo.rollback(reason)
          end
      end
    end)
  end

  defp finalize_active_binding(binding_id, expected_version, workspace_id, billing_account_id) do
    Repo.transaction(fn ->
      lock_binding_org(binding_id)

      binding =
        from(b in OrgMemberCommaBinding, where: b.id == ^binding_id, lock: "FOR UPDATE")
        |> Repo.one()

      cond do
        is_nil(binding) ->
          Repo.rollback(:not_found)

        binding.binding_version == expected_version and binding.status == "active" and
            binding.team_workspace_id == workspace_id ->
          binding

        binding.binding_version == expected_version and
            binding.status in ["provisioning", "pending_acceptance"] ->
          binding
          |> OrgMemberCommaBinding.changeset(%{
            status: "active",
            team_workspace_id: workspace_id,
            team_billing_account_id: billing_account_id
          })
          |> Repo.update()
          |> case do
            {:ok, updated} -> updated
            {:error, reason} -> Repo.rollback(reason)
          end

        true ->
          Repo.rollback(:stale_binding_version)
      end
    end)
  end

  defp extract_workspace_identity(%{} = ws) do
    ws_id = ws["id"] || ws[:id] || ws["workspace_id"] || ws[:workspace_id]

    if is_binary(ws_id) and ws_id != "" do
      ba_id =
        ws["billing_account_id"] || ws[:billing_account_id] ||
          TeamWorkspacePools.member_billing_account_id(ws_id)

      {:ok, ws_id, ba_id}
    else
      {:error, :invalid_provisioned_workspace}
    end
  end

  defp extract_workspace_identity(_), do: {:error, :invalid_provisioned_workspace}

  defp get_org_by_salix_tenant(tenant_id) do
    case Repo.get_by(Organization, salix_tenant_id: tenant_id) do
      nil -> {:error, :not_cft_org}
      %Organization{} = org -> {:ok, org}
    end
  end

  defp get_active_org_project_by_group(org_id, group_id) do
    case Repo.one(
           from(p in Project,
             where:
               p.org_id == ^org_id and p.salix_group_id == ^group_id and is_nil(p.archived_at)
           )
         ) do
      nil -> {:error, :not_found}
      %Project{} = project -> {:ok, project}
    end
  end

  defp get_active_org_project(org_id, project_id) do
    case Repo.one(
           from(p in Project,
             where: p.org_id == ^org_id and p.id == ^project_id and is_nil(p.archived_at)
           )
         ) do
      nil -> {:error, :not_found}
      %Project{} = project -> {:ok, project}
    end
  end

  # The organization's identity of the chat user decides (`ChatIdentity`); a
  # link must agree with it, and stands alone only for a chat user the
  # organization does not know, once confirmed privately.
  defp resolve_sender_binding(org_id, params, connect_info) do
    with {:ok, provider, params} <- live_identity(params, connect_info) do
      sender_binding(org_id, provider, params)
    end
  end

  defp sender_binding(org_id, provider, params) do
    link_user = Map.get(params, :comma_user_id)

    case ChatIdentity.member(org_id, provider, params) do
      {:ok, member_id} ->
        binding = ChatIdentity.active_binding(org_id, member_id)

        with :ok <- ChatIdentity.check_link(org_id, member_id, binding, link_user) do
          if binding, do: {:ok, binding}, else: {:error, :not_bound}
        end

      :none ->
        cond do
          not (is_binary(link_user) and link_user != "") ->
            {:error, :link_required}

          Map.get(params, :link_confirmed) != true ->
            {:error, :link_required}

          binding = ChatIdentity.linked_binding(org_id, link_user) ->
            {:ok, binding}

          true ->
            {:error, :not_bound}
        end

      {:error, reason} = refused when reason in [:identity_unavailable, :member_inactive] ->
        refused
    end
  end

  # The chat user's identity facts as the live connect gives them: its
  # provider, and a Slack email only from a connect whose people are the
  # organization's. Fail closed when the connect, or what Comma read of the
  # person (`identity_unavailable`), cannot be read: an unread identity is
  # never taken for "not a member".
  defp live_identity(params, {:ok, %{} = connect}) do
    provider = fetch_any(connect, ["provider"])

    cond do
      Map.get(params, :identity_unavailable) == true ->
        {:error, :identity_unavailable}

      # A disabled or deleted connect speaks for nobody.
      not is_nil(fetch_any(connect, ["disabled_at"])) or
          not is_nil(fetch_any(connect, ["deleted_at"])) ->
        {:error, :identity_unavailable}

      not is_binary(provider) or provider == "" ->
        {:error, :identity_unavailable}

      provider == "slack" and fetch_any(connect, ["member_scope"]) == "external" ->
        {:ok, provider, Map.put(params, :verified_email, nil)}

      true ->
        {:ok, provider, params}
    end
  end

  defp live_identity(_params, _unreadable), do: {:error, :identity_unavailable}

  defp ensure_org_member(org_id, user_id) do
    case Memberships.org_role(org_id, user_id) do
      {:ok, role} -> {:ok, role}
      {:error, :not_found} -> {:error, :not_member}
    end
  end

  defp require_active_org_binding(org_id, user_id) do
    exists? =
      from(b in OrgMemberCommaBinding,
        where:
          b.org_id == ^org_id and b.user_id == ^user_id and b.status == "active" and
            not is_nil(b.team_workspace_id)
      )
      |> Repo.exists?()

    if exists?, do: :ok, else: {:error, :not_bound}
  end

  # A restricted Project the user cannot see does not exist for them, and a
  # `"privacy"` Project takes no conversation from anyone.
  defp require_project_access(%Project{} = project, user_id) do
    case Memberships.project_role(project.id, user_id) do
      {:ok, _role} when project.kind == "privacy" ->
        {:error, :not_found}

      {:ok, role} ->
        {:ok, role}

      {:error, :not_found} ->
        if Memberships.restricted_kind?(project.kind),
          do: {:error, :not_found},
          else: {:error, :forbidden}
    end
  end

  defp find_project_router(project_id) do
    router =
      from(a in Agent,
        where:
          a.project_id == ^project_id and a.role == "router" and not is_nil(a.salix_agent_id),
        order_by: [asc: a.created_at, asc: a.id],
        limit: 1
      )
      |> Repo.one()

    case router do
      nil -> {:error, :router_not_found}
      %Agent{} = agent -> {:ok, agent}
    end
  end

  defp verify_org_and_project(org_id, group_id) do
    with {:ok, org_uuid} <- cast_uuid(org_id, :invalid_org_id),
         {:ok, org} <- Orgs.get_org(org_uuid),
         {:ok, project} <- get_active_org_project_by_group(org.id, group_id) do
      {:ok, org, project}
    else
      _ -> {:deny, :project_not_found}
    end
  end

  defp verify_sender_access(org_id, project_id, sender_bft_user_id, params) do
    with {:ok, sender_uuid} <- cast_uuid(sender_bft_user_id, :invalid_user_id),
         {:ok, _org_role} <- Memberships.org_role(org_id, sender_uuid),
         {:ok, _project_role} <- Memberships.project_role(project_id, sender_uuid),
         :ok <- verify_sender_binding(org_id, sender_uuid, params) do
      :ok
    else
      {:deny, reason} -> {:deny, reason}
      _ -> {:deny, :sender_project_access_revoked}
    end
  end

  defp verify_sender_binding(org_id, sender_uuid, params) do
    sender_bid = Map.get(params, :sender_binding_id)
    sender_ver = Map.get(params, :sender_binding_version)

    with true <- is_binary(sender_bid) and is_integer(sender_ver),
         {:ok, bid_uuid} <- cast_uuid(sender_bid, :invalid_binding_id),
         %OrgMemberCommaBinding{status: "active", binding_version: ^sender_ver} <-
           Repo.get_by(OrgMemberCommaBinding,
             id: bid_uuid,
             org_id: org_id,
             user_id: sender_uuid
           ) do
      :ok
    else
      _ -> {:deny, :sender_binding_inactive_or_stale}
    end
  end

  defp require_source_message_id(payload) do
    case fetch_any(payload, ["source_message_id", "client_request_id", "idempotency_key"]) do
      id when is_binary(id) ->
        case String.trim(id) do
          "" -> {:error, :missing_source_message_id}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, :missing_source_message_id}
    end
  end

  defp verify_recipient_binding(org_id, recipient_bft_user_id, binding_id, binding_version) do
    with {:ok, recipient_uuid} <- cast_uuid(recipient_bft_user_id, :invalid_user_id),
         {:ok, binding_uuid} <- cast_uuid(binding_id, :invalid_binding_id),
         {:ok, _org_role} <- Memberships.org_role(org_id, recipient_uuid),
         %OrgMemberCommaBinding{
           status: "active",
           binding_version: ^binding_version
         } <-
           Repo.get_by(OrgMemberCommaBinding,
             id: binding_uuid,
             org_id: org_id,
             user_id: recipient_uuid
           ) do
      :ok
    else
      _ -> {:deny, :binding_inactive_or_stale}
    end
  end

  defp verify_internal_audience(
         tenant_id,
         group_id,
         connect_id,
         origin_message_ref,
         origin_thread_id
       ) do
    case evaluate_audience_scope(
           tenant_id,
           group_id,
           connect_id,
           origin_message_ref,
           origin_thread_id
         ) do
      :internal_only -> :ok
      :external_or_mixed -> {:deny, :external_audience}
      :unknown -> {:deny, :unknown_audience}
    end
  end

  defp mark_outbox_done(%{id: id}, now) when is_binary(id) do
    from(r in BridgeForTeams.Schema.ReconcileOutbox, where: r.id == ^id and r.status == "pending")
    |> Repo.update_all(set: [status: "done", processed_at: now, attempts: 1])

    :ok
  end

  defp mark_outbox_done(_, _), do: :ok

  defp swarm_dto(%Project{} = project, role) do
    %{
      swarm_id: project.id,
      name: project.name,
      slug: project.slug,
      salix_group_id: project.salix_group_id,
      role: role
    }
  end

  defp invitation_dto(%OrgMemberCommaBinding{} = b, %Organization{} = org, inviter) do
    Map.merge(
      %{
        "binding_id" => b.id,
        "binding_version" => b.binding_version,
        "org_id" => org.id,
        "org_name" => org.name,
        "comma_email" => b.comma_email,
        "invited_at" => b.bound_at || b.created_at
      },
      BridgeForTeams.TeamWorkspaceInvites.inviter_fields(inviter)
    )
  end

  defp binding_dto(%OrgMemberCommaBinding{} = b, %Organization{} = org) do
    %{
      binding_id: b.id,
      binding_version: b.binding_version,
      org_id: org.id,
      org_name: org.name,
      bft_user_id: b.user_id,
      comma_user_id: b.comma_user_id,
      comma_email: b.comma_email,
      team_workspace_id: b.team_workspace_id,
      team_billing_account_id: b.team_billing_account_id,
      status: b.status
    }
  end

  defp cast_uuid(value, err) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, err}
    end
  end
end
