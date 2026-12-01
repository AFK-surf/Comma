defmodule BridgeForTeams.TeamWorkspaceAdminMembers do
  @moduledoc """
  Member writes that an org owner or admin makes from a Team Comma Workspace
  (`comma_client` app requests, `comma_agent` tool calls).

  Every write runs in one `TeamWorkspaceAdminAuth.run_org_action/5`
  transaction with capability `:manage_members` and `lock_org: true`: the org
  row lock first, then the live binding and membership of the caller under
  `FOR SHARE`, then the write. A demotion, removal, or binding revocation of
  the caller that commits first refuses the write. Every audit row carries
  `TeamWorkspaceAdminAuth.audit_opts/1` (`source`, `comma_user_id`,
  `workspace_id`, `binding_id`). Online work (Comma workspace suspension,
  billing cap changes) runs only after the transaction commits; its durable
  outbox row converges it when it fails (`"sync" => "pending_sync"`).

  Role rank, the same for every write:

    * An owner may act on any member and grant any role, owner included
      (owner transfer: make another member owner, then leave).
    * An admin may act only on members whose role is `"member"` and may
      grant only `"member"`. Otherwise `:owner_required`.
    * The org's last owner can be neither demoted nor removed (`:last_owner`).
    * The caller cannot remove or unbind itself (`:cannot_target_self`); it
      leaves through `TeamWorkspaceBridge.leave_org/3`.

  A refusal by role rank records a `denied` audit row, as an insufficient
  role does. Results are plain string-keyed maps, safe over `:erpc`.
  """

  import Ecto.Query

  alias BridgeForTeams.{
    Memberships,
    Observability,
    RateLimit,
    Repo,
    TeamWorkspaceAdminAuth,
    TeamWorkspaceBindings
  }

  alias BridgeForTeams.Schema.{OrgMemberCommaBinding, OrgMembership, User}

  @roles ~w(owner admin member)
  @live_statuses ~w(pending_signup pending_acceptance provisioning active)
  @pending_statuses ~w(pending_signup pending_acceptance)
  @email_pattern ~r/^[^\s@]+@[^\s@]+$/
  @max_email_length 320
  @max_cap_credits 9_223_372_036_854_775_807
  @default_invite_limit [burst: 30, per_seconds: 3_600]

  @doc """
  Add a person to the org by email and invite them to a Team Workspace in one
  step.

  `params`: `"email"` (required), `"role"` (`"member"` by default, or
  `"admin"`, which only an owner grants; never `"owner"`), `"comma_email"`
  (the Comma account to invite, `"email"` by default), and `"cap_credits"`
  (an optional monthly cap, applied when the workspace activates).

  The BFT user is found or created by email. A new member takes a seat
  (`Memberships.put_org_member/4`); the binding then enters
  `pending_signup` (`TeamWorkspaceBindings.bind_member/4`). An existing
  member with no live binding is invited again. A repeat of the same invite
  answers `"outcome" => "unchanged"`; a different role or a different live
  binding is `:already_member` or `:already_bound`.

  Each caller has a Redis token bucket per org (`:team_workspace_admin_invite_limit`,
  `burst` invites refilled over `per_seconds`). Over it, `:rate_limited`;
  Redis down, `:rate_limiter_unavailable` (fail closed).
  """
  @spec invite_member(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def invite_member(principal, org_ref, params, opts \\ [])

  def invite_member(principal, org_ref, %{} = params, opts) do
    run(principal, org_ref, opts, &invite_in_tx(&1, params))
  end

  def invite_member(_principal, _org_ref, _params, _opts), do: {:error, :invalid_params}

  @doc """
  Change a member's org role. Only an owner grants or removes `"admin"` or
  `"owner"`. Making another member `"owner"` is the owner transfer. The last
  owner cannot be demoted (`:last_owner`). The same role is a no-op.
  """
  @spec update_member_role(map(), map(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_member_role(principal, org_ref, target_user_id, role, opts \\ []) do
    run(principal, org_ref, opts, &update_role_in_tx(&1, target_user_id, role))
  end

  @doc """
  Set a member's monthly Team Workspace credit cap: `%{"cap_credits" => n}`
  or `%{"reset_to_default" => true}`.

  An active binding updates the billing cap through the durable FIFO of
  `TeamWorkspaceBindings` (settled after commit). A pending invitation keeps
  the cap on the binding until the workspace activates. A binding that is
  provisioning is `:binding_provisioning`; no live binding is
  `:binding_not_found`.
  """
  @spec update_member_cap(map(), map(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_member_cap(principal, org_ref, target_user_id, params, opts \\ [])

  def update_member_cap(principal, org_ref, target_user_id, %{} = params, opts) do
    run(principal, org_ref, opts, &update_cap_in_tx(&1, target_user_id, params))
  end

  def update_member_cap(_principal, _org_ref, _target_user_id, _params, _opts),
    do: {:error, :invalid_cap}

  @doc """
  Suspend a member's Team Workspace and keep their org membership: the
  binding becomes `"unbound"` with `binding_version + 1` and a durable
  suspend row. A binding that is already `"unbound"` or `"suspended"` is a
  no-op; no binding is `:binding_not_found`.
  """
  @spec unbind_member_workspace(map(), map(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def unbind_member_workspace(principal, org_ref, target_user_id, opts \\ []) do
    run(principal, org_ref, opts, &unbind_in_tx(&1, target_user_id))
  end

  @doc """
  Remove a member from the org. Their binding is suspended in the same
  transaction and their station credentials are revoked
  (`Memberships.remove_org_member_in_tx/3`); the workspace data stays for a
  later invite.
  """
  @spec remove_member(map(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def remove_member(principal, org_ref, target_user_id, opts \\ []) do
    run(principal, org_ref, opts, &remove_in_tx(&1, target_user_id))
  end

  # ---- transaction frame ----

  # `fun` returns `{:ok, {result, post_commit}}` or `{:error, reason}`.
  # `post_commit` runs after the commit and adds `"sync"` to `result`.
  defp run(principal, org_ref, opts, fun) do
    opts = Keyword.take(opts, [:request_id]) ++ [lock_org: true]

    case TeamWorkspaceAdminAuth.run_org_action(principal, org_ref, :manage_members, fun, opts) do
      {:ok, {result, post_commit}} ->
        after_commit(result, post_commit)

      {:error, {:rank_denied, ctx, action, target_user_id, reason}} ->
        record_rank_denied(ctx, action, target_user_id, reason)
        {:error, reason}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:error, changeset_reason(changeset)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp after_commit(result, nil), do: {:ok, result}

  defp after_commit(result, {:removal, removal}) do
    sync = Memberships.settle_org_member_removal(removal)
    {:ok, Map.put(result, "sync", Atom.to_string(sync))}
  end

  defp after_commit(result, {:suspend, suspend}) do
    sync =
      case TeamWorkspaceBindings.settle_cascade_suspend(suspend) do
        {:pending_sync, _reason} -> "pending_sync"
        _converged -> "converged"
      end

    {:ok, Map.put(result, "sync", sync)}
  end

  defp after_commit(result, {:cap, %{binding_id: binding_id, op_id: op_id}}) do
    case TeamWorkspaceBindings.settle_credit_cap_aggregate(binding_id, op_id) do
      {:ok, cap} ->
        {:ok,
         result
         |> put_in(["member", "team_workspace", "cap_credits"], cap.cap_credits)
         |> put_in(["member", "team_workspace", "cap_is_custom"], cap.cap_is_custom)
         |> Map.put("sync", "converged")}

      # The committed outbox row applies it later.
      {:error, {:transient, _reason}} ->
        {:ok, Map.put(result, "sync", "pending_sync")}

      # The row settled as failed, e.g. the binding was revoked first.
      {:error, reason} ->
        {:error, reason}
    end
  end

  # ---- invite ----

  defp invite_in_tx(ctx, params) do
    with {:ok, email} <- parse_email(Map.get(params, "email")),
         {:ok, comma_email} <- parse_email(Map.get(params, "comma_email") || email),
         {:ok, role} <- parse_invite_role(Map.get(params, "role")),
         {:ok, cap} <- parse_initial_cap(Map.get(params, "cap_credits")),
         :ok <- authorize_grant(ctx, "org_member.granted", nil, role),
         :ok <- hit_invite_limit(ctx),
         {:ok, user} <- find_or_create_user(email) do
      case Repo.get_by(OrgMembership, org_id: ctx.org.id, user_id: user.id) do
        nil ->
          invite_new_member(ctx, user, role, comma_email, cap)

        %OrgMembership{} = membership ->
          reinvite_member(
            ctx,
            user,
            membership,
            Map.has_key?(params, "role"),
            role,
            comma_email,
            cap
          )
      end
    end
  end

  defp invite_new_member(ctx, user, role, comma_email, cap) do
    with {:ok, membership} <-
           Memberships.put_org_member(ctx.org.id, user.id, role, audit_opts(ctx)),
         {:ok, binding} <- bind(ctx, user, comma_email, cap) do
      {:ok, {invite_result(user, membership.role, binding, "invited"), nil}}
    end
  end

  defp reinvite_member(ctx, user, membership, role_given?, role, comma_email, cap) do
    binding = Repo.get_by(OrgMemberCommaBinding, org_id: ctx.org.id, user_id: user.id)

    with :ok <- authorize_target(ctx, "org_member.comma_bound", user.id, membership.role) do
      cond do
        role_given? and role != membership.role ->
          {:error, :already_member}

        is_nil(binding) or binding.status not in @live_statuses ->
          with {:ok, binding} <- bind(ctx, user, comma_email, cap) do
            {:ok, {invite_result(user, membership.role, binding, "invited"), nil}}
          end

        binding.comma_email == comma_email and
            (is_nil(cap) or cap == binding.initial_cap_credits) ->
          {:ok, {invite_result(user, membership.role, binding, "unchanged"), nil}}

        true ->
          {:error, :already_bound}
      end
    end
  end

  # Only a new, unbound, or suspended binding reaches here, so `bind_member/4`
  # writes a fresh pending binding and needs no post-commit suspension.
  defp bind(ctx, user, comma_email, cap) do
    opts = Keyword.put(audit_opts(ctx), :initial_cap_credits, cap)

    case TeamWorkspaceBindings.bind_member(ctx.org, user.id, comma_email, opts) do
      {:ok, binding, _outcome} -> {:ok, binding}
      {:error, reason} -> {:error, reason}
    end
  end

  defp invite_result(user, role, binding, outcome) do
    %{"outcome" => outcome, "member" => member_dto(user, role, binding)}
  end

  defp hit_invite_limit(ctx) do
    limit =
      Keyword.merge(
        @default_invite_limit,
        SystemsRuntime.get_env(:bridge_for_teams_core, :team_workspace_admin_invite_limit, [])
      )

    burst = Keyword.fetch!(limit, :burst)
    rate = burst / Keyword.fetch!(limit, :per_seconds)

    case RateLimit.hit({:team_ws_admin_invite, ctx.org.id, ctx.bft_user.id}, 1,
           burst: burst,
           rate: rate,
           policy: :team_workspace_admin_invite
         ) do
      {:ok, _remaining} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp find_or_create_user(email) do
    case Repo.get_by(User, email: email) do
      %User{} = user ->
        require_active(user)

      nil ->
        # `ON CONFLICT DO NOTHING` keeps the transaction usable when a
        # concurrent request creates the same email first.
        %User{}
        |> User.changeset(%{email: email})
        |> Repo.insert(on_conflict: :nothing, conflict_target: :email)

        case Repo.get_by(User, email: email) do
          %User{} = user -> require_active(user)
          nil -> {:error, :invalid_email}
        end
    end
  end

  defp require_active(%User{status: "active"} = user), do: {:ok, user}
  defp require_active(%User{}), do: {:error, :member_inactive}

  # ---- role ----

  defp update_role_in_tx(ctx, target_user_id, role) do
    with {:ok, role} <- parse_role(role),
         {:ok, membership} <- fetch_target(ctx, target_user_id),
         :ok <-
           authorize_target(ctx, "org_member.role_changed", membership.user_id, membership.role),
         :ok <- authorize_grant(ctx, "org_member.role_changed", membership.user_id, role) do
      updated =
        if membership.role == role do
          {:ok, membership}
        else
          Memberships.put_org_member(ctx.org.id, membership.user_id, role, audit_opts(ctx))
        end

      with {:ok, updated} <- updated do
        {:ok, {%{"member" => target_dto(ctx, updated)}, nil}}
      end
    end
  end

  # ---- cap ----

  defp update_cap_in_tx(ctx, target_user_id, params) do
    with {:ok, cap_params} <- parse_cap_params(params),
         {:ok, membership} <- fetch_target(ctx, target_user_id),
         :ok <-
           authorize_target(
             ctx,
             "org_member.credit_cap_updated",
             membership.user_id,
             membership.role
           ) do
      binding =
        from(b in OrgMemberCommaBinding,
          where: b.org_id == ^ctx.org.id and b.user_id == ^membership.user_id,
          lock: "FOR UPDATE"
        )
        |> Repo.one()

      case binding do
        %OrgMemberCommaBinding{status: "active"} ->
          with {:ok, ids} <-
                 TeamWorkspaceBindings.enqueue_member_credit_cap(
                   ctx.org,
                   membership.user_id,
                   cap_params,
                   audit_opts(ctx)
                 ) do
            {:ok, {%{"member" => target_dto(ctx, membership, binding)}, {:cap, ids}}}
          end

        %OrgMemberCommaBinding{status: status} = pending when status in @pending_statuses ->
          set_initial_cap(ctx, membership, pending, Map.get(cap_params, :cap_credits))

        %OrgMemberCommaBinding{status: "provisioning"} ->
          {:error, :binding_provisioning}

        _none ->
          {:error, :binding_not_found}
      end
    end
  end

  defp set_initial_cap(ctx, membership, binding, cap) do
    with {:ok, updated} <-
           binding
           |> OrgMemberCommaBinding.changeset(%{initial_cap_credits: cap})
           |> Repo.update(),
         {:ok, _audit} <-
           TeamWorkspaceAdminAuth.record_audit(ctx, %{
             action: "org_member.credit_cap_updated",
             resource_type: "org_member",
             resource_id: membership.user_id,
             resource_label: "Org member #{String.slice(membership.user_id, 0, 8)}",
             metadata: %{
               "target_user_id" => membership.user_id,
               "target_binding_id" => updated.id,
               "binding_version" => updated.binding_version,
               "initial_cap_credits" => cap,
               "reset_to_default" => is_nil(cap)
             }
           }) do
      result = %{"member" => target_dto(ctx, membership, updated), "sync" => "converged"}
      {:ok, {result, nil}}
    end
  end

  # ---- unbind / remove ----

  defp unbind_in_tx(ctx, target_user_id) do
    with {:ok, membership} <- fetch_target(ctx, target_user_id),
         :ok <- not_self(ctx, membership),
         :ok <-
           authorize_target(ctx, "org_member.comma_unbound", membership.user_id, membership.role) do
      case Repo.get_by(OrgMemberCommaBinding, org_id: ctx.org.id, user_id: membership.user_id) do
        nil ->
          {:error, :binding_not_found}

        %OrgMemberCommaBinding{status: status} = binding when status in ~w(unbound suspended) ->
          {:ok, {%{"member" => target_dto(ctx, membership, binding), "sync" => "converged"}, nil}}

        %OrgMemberCommaBinding{} ->
          case TeamWorkspaceBindings.unbind_member_in_tx(
                 ctx.org,
                 membership.user_id,
                 audit_opts(ctx)
               ) do
            {:ok, {binding, outbox_row, payload}} ->
              result = %{"member" => target_dto(ctx, membership, binding)}
              {:ok, {result, {:suspend, {outbox_row, payload}}}}

            {:error, :not_found} ->
              {:error, :binding_not_found}

            {:error, reason} ->
              {:error, reason}
          end
      end
    end
  end

  defp remove_in_tx(ctx, target_user_id) do
    with {:ok, membership} <- fetch_target(ctx, target_user_id),
         :ok <- not_self(ctx, membership),
         :ok <- authorize_target(ctx, "org_member.removed", membership.user_id, membership.role),
         {:ok, removal} <-
           Memberships.remove_org_member_in_tx(ctx.org.id, membership.user_id, audit_opts(ctx)) do
      {:ok,
       {%{"removed" => %{"bft_user_id" => membership.user_id, "role" => membership.role}},
        {:removal, removal}}}
    else
      {:error, :not_found} -> {:error, :member_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  # ---- rank ----

  # An owner acts on anyone; an admin only on plain members.
  defp authorize_target(%{role: "owner"}, _action, _target, _target_role), do: :ok
  defp authorize_target(_ctx, _action, _target, "member"), do: :ok

  defp authorize_target(ctx, action, target_user_id, _target_role),
    do: {:error, {:rank_denied, ctx, action, target_user_id, :owner_required}}

  # An owner grants any role; an admin only "member".
  defp authorize_grant(%{role: "owner"}, _action, _target, _role), do: :ok
  defp authorize_grant(_ctx, _action, _target, "member"), do: :ok

  defp authorize_grant(ctx, action, target_user_id, _role),
    do: {:error, {:rank_denied, ctx, action, target_user_id, :owner_required}}

  defp not_self(ctx, %OrgMembership{user_id: user_id}) do
    if user_id == ctx.bft_user.id, do: {:error, :cannot_target_self}, else: :ok
  end

  defp record_rank_denied(ctx, action, target_user_id, reason) do
    _ =
      Observability.record_write_attempt(%{
        org_id: ctx.org.id,
        actor_user_id: ctx.audit_actor.actor_user_id,
        actor_label: ctx.audit_actor.actor_label,
        action: action,
        resource_type: "org_member",
        resource_id: target_user_id,
        resource_label:
          if(target_user_id,
            do: "Org member #{String.slice(target_user_id, 0, 8)}",
            else: "Org member write attempt"
          ),
        result: "denied",
        reason: reason,
        request_id: ctx.audit_actor.request_id,
        metadata:
          Map.merge(TeamWorkspaceAdminAuth.audit_metadata(ctx), %{
            "role" => ctx.role,
            "required_role" => "owner"
          })
      })

    :ok
  end

  # ---- reads & DTOs ----

  defp fetch_target(ctx, target_user_id) do
    with {:ok, user_id} <- cast_uuid(target_user_id),
         %OrgMembership{} = membership <-
           Repo.get_by(OrgMembership, org_id: ctx.org.id, user_id: user_id) do
      {:ok, membership}
    else
      _ -> {:error, :member_not_found}
    end
  end

  defp target_dto(ctx, membership, binding \\ :load) do
    user = Repo.get!(User, membership.user_id)

    binding =
      if binding == :load,
        do: Repo.get_by(OrgMemberCommaBinding, org_id: ctx.org.id, user_id: membership.user_id),
        else: binding

    member_dto(user, membership.role, binding)
  end

  defp member_dto(%User{} = user, role, binding) do
    %{
      "bft_user_id" => user.id,
      "email" => user.email,
      "name" => user.name,
      "role" => role,
      "team_workspace" => binding_dto(binding)
    }
  end

  defp binding_dto(nil), do: nil

  defp binding_dto(%OrgMemberCommaBinding{} = b) do
    %{
      "binding_id" => b.id,
      "binding_version" => b.binding_version,
      "status" => b.status,
      "comma_email" => b.comma_email,
      "team_workspace_id" => b.team_workspace_id,
      "initial_cap_credits" => b.initial_cap_credits
    }
  end

  # ---- params ----

  defp parse_email(email) when is_binary(email) do
    normalized = OrgMemberCommaBinding.normalize_email(email)

    if is_binary(normalized) and byte_size(normalized) <= @max_email_length and
         Regex.match?(@email_pattern, normalized),
       do: {:ok, normalized},
       else: {:error, :invalid_email}
  end

  defp parse_email(_email), do: {:error, :invalid_email}

  defp parse_invite_role(nil), do: {:ok, "member"}
  defp parse_invite_role(role) when role in ~w(member admin), do: {:ok, role}
  defp parse_invite_role(_role), do: {:error, :invalid_role}

  defp parse_role(role) when role in @roles, do: {:ok, role}
  defp parse_role(_role), do: {:error, :invalid_role}

  defp parse_initial_cap(nil), do: {:ok, nil}
  defp parse_initial_cap(cap) when is_integer(cap) and cap in 0..@max_cap_credits, do: {:ok, cap}
  defp parse_initial_cap(_cap), do: {:error, :invalid_cap}

  defp parse_cap_params(%{"reset_to_default" => true}), do: {:ok, %{reset_to_default: true}}

  defp parse_cap_params(%{"cap_credits" => cap}) do
    case parse_initial_cap(cap) do
      {:ok, cap} when is_integer(cap) -> {:ok, %{cap_credits: cap}}
      _ -> {:error, :invalid_cap}
    end
  end

  defp parse_cap_params(_params), do: {:error, :invalid_cap}

  defp cast_uuid(value) when is_binary(value), do: Ecto.UUID.cast(value)
  defp cast_uuid(_value), do: :error

  defp audit_opts(ctx), do: TeamWorkspaceAdminAuth.audit_opts(ctx)

  defp changeset_reason(%Ecto.Changeset{errors: errors}) do
    if Keyword.has_key?(errors, :comma_email) or Keyword.has_key?(errors, :comma_user_id),
      do: :comma_account_already_bound,
      else: :invalid_params
  end
end
