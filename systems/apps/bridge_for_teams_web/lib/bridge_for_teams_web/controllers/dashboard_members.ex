defmodule BridgeForTeamsWeb.DashboardMembers do
  @moduledoc """
  Builds the Members page payloads and applies member writes for
  `DashboardAPIController`.

  Every org member may read the list. Only owners and admins may write. Only
  owners may grant or revoke the owner role, and the last owner can be neither
  demoted nor removed. A refused write by a non-admin records a denied audit
  entry, as the LiveView page did.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BillingCore.{TeamsAccess, TeamWorkspacePools}
  alias BridgeForTeams.{Accounts, Memberships, Observability, TeamWorkspaceBindings}

  @roles ~w(owner admin member)
  @admin_roles ~w(owner admin)
  @email_pattern ~r/^[^\s@]+@[^\s@]+$/

  @doc "The Members page payload: the caller's permissions, pool summary, and member list."
  def page(org, user, role) do
    now = SystemsClock.utc_now()
    memberships = Memberships.list_org_members(org.id)
    bindings_by_user = TeamWorkspaceBindings.list_org_bindings_by_user(org.id)
    snapshot = safe_org_usage_snapshot(org.id, now)
    admin? = role in @admin_roles
    member_count = length(memberships)

    bound_member_count =
      Enum.count(bindings_by_user, fn {_uid, b} ->
        b.status in ~w(pending_signup pending_acceptance provisioning active)
      end)

    seats = purchased_seats(org, now, member_count, admin?)

    pool = snapshot.pool

    team_workspace_pool =
      %{
        "exists" => pool.exists,
        "team_workspaces_enabled" => org_team_workspaces_enabled?(org.id),
        "pool_billing_account_id" => pool.pool_billing_account_id,
        "member_count" => member_count,
        "bound_member_count" => bound_member_count,
        "cft_billed_separately" => not Map.get(pool, :cft_shares_pool, false),
        "default_member_cap_credits" => pool.default_member_cap_credits,
        "credits_per_seat" => pool.credits_per_seat,
        "window_id" => pool.window_id,
        "period_start" => format_iso8601(pool.period_start),
        "period_end" => format_iso8601(pool.period_end)
      }
      |> Map.merge(seats)
      |> maybe_put_pool_credits(admin?, pool)

    %{
      "viewer" => %{
        "user_id" => user.id,
        "role" => role,
        "can_manage" => admin?,
        "can_grant_owner" => role == "owner"
      },
      "team_workspace_pool" => team_workspace_pool,
      "members" =>
        Enum.map(memberships, fn m ->
          binding = Map.get(bindings_by_user, m.user_id)
          usage = Map.get(snapshot.members_by_bft_user_id, m.user_id)
          can_view_credits? = admin? or m.user_id == user.id
          public_member(m, binding, usage, can_view_credits?)
        end)
    }
  end

  # Whether this org's members can see Team Workspaces, by the deployment-wide
  # and per-org parts of `Comma.TeamWorkspaces.Availability` (the Comma-admin
  # part is about the invitee, not the org). `runtime.exs` writes both keys
  # into `:comma_core` on every node, so this reads the app env instead of
  # depending on `comma_core` at compile time.
  defp org_team_workspaces_enabled?(org_id) do
    SystemsRuntime.get_env(:comma_core, :team_workspaces_enabled, false) == true or
      org_id in List.wrap(SystemsRuntime.get_env(:comma_core, :team_workspaces_org_ids, []))
  end

  defp purchased_seats(org, now, occupied, admin?) do
    case TeamsAccess.coverage(org.billing_account_id, now) do
      {:ok, %{self_serve: true}} ->
        case TeamsAccess.self_serve_seat_state(org.billing_account_id) do
          {:ok, state} ->
            limited? = is_integer(state.limit)

            %{
              "purchased_seats" => state.purchased,
              "occupied_seats" => occupied,
              "remaining_seats" => if(limited?, do: max(state.limit - occupied, 0)),
              "pending_target" => state.pending_target,
              "pending_operation_key" => if(admin?, do: state.pending_operation_key),
              "over_purchased_seats" => limited? and occupied > state.limit,
              "can_invite" => admin? and (not limited? or occupied < state.limit),
              "can_topup" => admin? and not limited?,
              "can_manage_seats" => admin? and limited?
            }

          {:error, _} ->
            %{
              "purchased_seats" => nil,
              "billing_unavailable" => true,
              "can_invite" => false,
              "can_topup" => false,
              "can_manage_seats" => false
            }
        end

      {:ok, %{active: true, licensed_seats: seats}} when is_integer(seats) ->
        %{"purchased_seats" => seats, "over_purchased_seats" => seats > 0 and occupied > seats}

      _ ->
        %{"purchased_seats" => 0, "over_purchased_seats" => false}
    end
  end

  @doc "Add a user (found or created by email) to the org with `role`."
  def invite(org, user, role, params) do
    email = params |> Map.get("email") |> normalize_email()
    new_role = Map.get(params, "role") || "member"

    cond do
      role not in @admin_roles ->
        record_denied(org, user, "org_member.granted", nil, %{
          "attempted_email_configured" => email != "",
          "attempted_role" => text(new_role)
        })

        forbidden(gettext("Only organization admins can invite members."))

      not Regex.match?(@email_pattern, email) ->
        {:error, 422, "invalid_email", gettext("Enter a valid email address."), %{}}

      new_role not in @roles ->
        invalid_role()

      new_role == "owner" and role != "owner" ->
        owner_required()

      true ->
        with {:ok, invitee} <- find_or_create_user(email),
             :ok <- ensure_not_member(org, invitee),
             {:ok, _membership} <-
               Memberships.put_org_member(org.id, invitee.id, new_role, audit_opts(user)) do
          :ok
        else
          {:error, {:team_seat_limit_reached, details}} ->
            {:error, 402, "team_seat_limit_reached",
             gettext("Buy more seats before inviting another member."), details}

          {:error, :teams_subscription_required} ->
            {:error, 402, "teams_subscription_required",
             gettext("Renew the Teams subscription before inviting another member."), %{}}

          {:error, 409, _code, _message, _details} = error ->
            error

          {:error, _reason} ->
            write_failed(gettext("Couldn't add %{email}.", email: email))
        end
    end
  end

  @doc "Change one member's role."
  def change_role(org, user, role, target_user_id, params) do
    new_role = Map.get(params, "role")

    with :ok <-
           authorize_write(org, user, role, "org_member.role_changed", target_user_id, %{
             "target_user_id_configured" => present?(target_user_id),
             "attempted_role" => text(new_role)
           }),
         :ok <- validate_role(new_role),
         {:ok, member_role} <- member_role(org, target_user_id),
         :ok <- authorize_owner_change(role, member_role, new_role),
         :ok <- ensure_owner_remains(org, member_role, new_role) do
      if member_role == new_role do
        :ok
      else
        case Memberships.put_org_member(org.id, target_user_id, new_role, audit_opts(user)) do
          {:ok, _membership} -> :ok
          {:error, :last_owner} -> last_owner(gettext("Can't demote the last owner."))
          {:error, _reason} -> write_failed(gettext("Couldn't update role."))
        end
      end
    end
  end

  @doc "Remove one member from the org."
  def remove(org, user, role, target_user_id) do
    with :ok <-
           authorize_write(org, user, role, "org_member.removed", target_user_id, %{
             "target_user_id_configured" => present?(target_user_id)
           }),
         {:ok, member_role} <- member_role(org, target_user_id),
         :ok <- authorize_owner_change(role, member_role, nil),
         :ok <- ensure_owner_remains(org, member_role, nil) do
      opts = Keyword.put(audit_opts(user), :return_sync_status, true)

      case Memberships.remove_org_member(org.id, target_user_id, opts) do
        {:ok, :pending_sync} -> {:ok, "pending_sync"}
        {:ok, :converged} -> {:ok, "converged"}
        :ok -> :ok
        {:error, :not_found} -> member_not_found()
        {:error, :last_owner} -> last_owner(gettext("Can't remove the last owner."))
        {:error, _reason} -> write_failed(gettext("Couldn't remove member."))
      end
    end
  end

  @doc "Bind (or rebind) an org member to a Comma email for a Team Comma Workspace."
  def bind_comma(org, user, role, target_user_id, params) do
    comma_email = params["comma_email"] || params["email"]

    with :ok <-
           authorize_write(org, user, role, "org_member.comma_bound", target_user_id, %{
             "target_user_id_configured" => present?(target_user_id)
           }),
         {:ok, _member_role} <- member_role(org, target_user_id) do
      # Never accept client-supplied comma_user_id from HTTP requests.
      case TeamWorkspaceBindings.bind_member(org, target_user_id, comma_email, audit_opts(user)) do
        {:ok, _binding, :pending_sync} ->
          {:ok, "pending_sync"}

        {:ok, _binding, _outcome} ->
          {:ok, "converged"}

        {:error, {:team_seat_limit_reached, details}} ->
          seat_limit_error(details)

        {:error, :invalid_email} ->
          {:error, 422, "invalid_email", gettext("Enter a valid email address."), %{}}

        {:error, :member_not_found} ->
          member_not_found()

        {:error, reason} when reason in [:invite_rate_limited, :rate_limiter_unavailable] ->
          invite_limit_error(reason)

        {:error, %Ecto.Changeset{}} ->
          {:error, 409, "comma_account_already_bound",
           gettext("That Comma account is already bound to another member in this organization."),
           %{}}

        {:error, _reason} ->
          write_failed(gettext("Couldn't bind Comma workspace."))
      end
    end
  end

  @doc "Unbind an org member from their Team Comma Workspace."
  def unbind_comma(org, user, role, target_user_id) do
    with :ok <-
           authorize_write(org, user, role, "org_member.comma_unbound", target_user_id, %{
             "target_user_id_configured" => present?(target_user_id)
           }),
         {:ok, _member_role} <- member_role(org, target_user_id) do
      case TeamWorkspaceBindings.unbind_member(org, target_user_id, audit_opts(user)) do
        {:ok, _binding, :pending_sync} ->
          {:ok, "pending_sync"}

        {:ok, _binding, _outcome} ->
          {:ok, "converged"}

        {:error, :not_found} ->
          {:error, 404, "binding_not_found", gettext("Binding not found."), %{}}

        {:error, _reason} ->
          write_failed(gettext("Couldn't unbind Comma workspace."))
      end
    end
  end

  @doc "Send a pending Team Comma Workspace invitation email again."
  def resend_comma_invite(org, user, role, target_user_id) do
    with :ok <-
           authorize_write(org, user, role, "org_member.comma_invite_resent", target_user_id, %{
             "target_user_id_configured" => present?(target_user_id)
           }),
         {:ok, _member_role} <- member_role(org, target_user_id) do
      case TeamWorkspaceBindings.resend_binding_invite(org, target_user_id, audit_opts(user)) do
        {:ok, _binding} ->
          :ok

        {:error, reason} ->
          invite_write_error(reason, gettext("Couldn't resend the invitation."))
      end
    end
  end

  @doc "Withdraw a pending Team Comma Workspace invitation."
  def revoke_comma_invite(org, user, role, target_user_id) do
    with :ok <-
           authorize_write(org, user, role, "org_member.comma_invite_revoked", target_user_id, %{
             "target_user_id_configured" => present?(target_user_id)
           }),
         {:ok, _member_role} <- member_role(org, target_user_id) do
      case TeamWorkspaceBindings.revoke_binding_invite(org, target_user_id, audit_opts(user)) do
        {:ok, _binding, :pending_sync} ->
          {:ok, "pending_sync"}

        {:ok, _binding, _outcome} ->
          {:ok, "converged"}

        {:error, reason} ->
          invite_write_error(reason, gettext("Couldn't withdraw the invitation."))
      end
    end
  end

  defp seat_limit_error(details),
    do:
      {:error, 402, "team_seat_limit_reached",
       gettext("Buy more seats before inviting another member."), details}

  defp invite_write_error({:team_seat_limit_reached, details}, _message),
    do: seat_limit_error(details)

  defp invite_write_error(:not_found, _message),
    do: {:error, 404, "binding_not_found", gettext("Binding not found."), %{}}

  defp invite_write_error(:not_pending, _message),
    do:
      {:error, 409, "invite_not_pending",
       gettext("This member has no pending invitation. Reload the page."), %{}}

  defp invite_write_error(:invite_cooldown, _message),
    do:
      {:error, 429, "invite_cooldown",
       gettext("The invitation was sent recently. Wait a few minutes before you resend it."), %{}}

  defp invite_write_error(reason, _message)
       when reason in [:invite_rate_limited, :rate_limiter_unavailable],
       do: invite_limit_error(reason)

  defp invite_write_error(_reason, message), do: write_failed(message)

  defp invite_limit_error(:invite_rate_limited),
    do:
      {:error, 429, "invite_rate_limited",
       gettext("Too many invitations were sent from this organization. Try again later."), %{}}

  defp invite_limit_error(:rate_limiter_unavailable),
    do:
      {:error, 503, "service_unavailable",
       gettext("Invitations can't be sent right now. Try again later."), %{}}

  @doc "Update a bound org member's monthly Team Comma Workspace credit cap."
  def update_credit_cap(org, user, role, target_user_id, params) do
    with :ok <-
           authorize_write(org, user, role, "org_member.credit_cap_updated", target_user_id, %{
             "target_user_id_configured" => present?(target_user_id)
           }),
         {:ok, _member_role} <- member_role(org, target_user_id) do
      case TeamWorkspaceBindings.update_member_credit_cap(
             org,
             target_user_id,
             params,
             audit_opts(user)
           ) do
        {:ok, _cap} ->
          :ok

        {:error, :not_found} ->
          {:error, 404, "cap_not_found",
           gettext("Member does not have an active Team Comma Workspace."), %{}}

        {:error, :invalid_cap} ->
          {:error, 422, "invalid_cap", gettext("Credit cap must be a non-negative number."), %{}}

        {:error, :member_not_found} ->
          member_not_found()

        {:error, {:transient, _reason}} ->
          {:error, 503, "service_unavailable", gettext("Couldn't update credit cap."), %{}}

        {:error, _reason} ->
          write_failed(gettext("Couldn't update credit cap."))
      end
    end
  end

  defp authorize_write(_org, _user, role, _action, _target, _metadata) when role in @admin_roles,
    do: :ok

  defp authorize_write(org, user, _role, action, target_user_id, metadata) do
    record_denied(org, user, action, uuid_or_nil(target_user_id), metadata)

    message =
      case action do
        "org_member.role_changed" ->
          gettext("Only organization admins can change roles.")

        "org_member.comma_bound" ->
          gettext("Only organization admins can bind Comma workspaces.")

        "org_member.comma_unbound" ->
          gettext("Only organization admins can unbind Comma workspaces.")

        action
        when action in ["org_member.comma_invite_resent", "org_member.comma_invite_revoked"] ->
          gettext("Only organization admins can manage Comma workspace invitations.")

        "org_member.credit_cap_updated" ->
          gettext("Only organization admins can update credit caps.")

        _removed ->
          gettext("Only organization admins can remove members.")
      end

    forbidden(message)
  end

  defp validate_role(role) when role in @roles, do: :ok
  defp validate_role(_role), do: invalid_role()

  # Granting or revoking the owner role changes who controls the org, so it
  # needs an owner; an admin may still manage admins and members.
  defp authorize_owner_change("owner", _member_role, _new_role), do: :ok

  defp authorize_owner_change(_role, member_role, new_role)
       when member_role == "owner" or new_role == "owner",
       do: owner_required()

  defp authorize_owner_change(_role, _member_role, _new_role), do: :ok

  # Early answer for the common case; `Memberships` repeats the check under
  # the org row lock, so a concurrent change cannot slip past it.
  defp ensure_owner_remains(org, "owner", new_role) when new_role != "owner" do
    if Memberships.count_org_owners(org.id) <= 1 do
      last_owner(
        if new_role,
          do: gettext("Can't demote the last owner."),
          else: gettext("Can't remove the last owner.")
      )
    else
      :ok
    end
  end

  defp ensure_owner_remains(_org, _member_role, _new_role), do: :ok

  defp last_owner(message), do: {:error, 409, "last_owner", message, %{}}

  defp member_role(org, user_id) do
    with {:ok, user_id} <- Ecto.UUID.cast(user_id),
         {:ok, role} <- Memberships.org_role(org.id, user_id) do
      {:ok, role}
    else
      _ -> member_not_found()
    end
  end

  defp ensure_not_member(org, invitee) do
    case Memberships.org_role(org.id, invitee.id) do
      {:ok, _role} ->
        {:error, 409, "already_member",
         gettext("%{email} is already a member. Change their role instead.",
           email: invitee.email
         ), %{}}

      {:error, :not_found} ->
        :ok
    end
  end

  defp find_or_create_user(email) do
    case Accounts.get_user_by_email(email) do
      {:ok, user} -> {:ok, user}
      {:error, :not_found} -> Accounts.create_user(%{"email" => email})
    end
  end

  defp public_member(membership, binding, usage, can_view_credits?) do
    user = membership.user
    identity = primary_sso_identity(user)

    %{
      "user_id" => membership.user_id,
      "name" => display_name(user, identity),
      "email" => trimmed(user.email) || (identity && trimmed(identity.email)),
      "mobile" => identity && trimmed(identity.mobile),
      "role" => membership.role,
      "joined_at" => membership.created_at,
      "sso" => not is_nil(identity),
      "sso_provider" => identity && identity.provider,
      "team_workspace" => public_team_workspace(binding, usage, can_view_credits?)
    }
  end

  defp maybe_put_pool_credits(map, true, pool) do
    Map.merge(map, %{
      "granted_credits" => pool.granted_credits,
      "used_credits" => pool.used_credits,
      "cft_used_credits" => Map.get(pool, :cft_used_credits, 0),
      "remaining_credits" => pool.remaining_credits
    })
  end

  defp maybe_put_pool_credits(map, false, _pool), do: map

  defp safe_org_usage_snapshot(org_id, now) do
    {:ok, snapshot} = TeamWorkspacePools.get_org_usage_snapshot(org_id, now)
    snapshot
  rescue
    _ -> fallback_usage_snapshot(org_id)
  catch
    _kind, _reason -> fallback_usage_snapshot(org_id)
  end

  defp fallback_usage_snapshot(org_id) do
    %{
      pool: %{
        org_id: org_id,
        exists: false,
        pool_billing_account_id: TeamWorkspacePools.pool_billing_account_id(org_id),
        org_billing_account_id: TeamWorkspacePools.org_billing_account_id(org_id),
        default_member_cap_credits: TeamWorkspacePools.default_member_cap_credits(),
        credits_per_seat: TeamWorkspacePools.default_credits_per_seat(),
        window_id: nil,
        period_start: nil,
        period_end: nil,
        granted_credits: 0,
        remaining_credits: 0,
        used_credits: 0,
        cft_used_credits: 0,
        cft_shares_pool: false
      },
      members_by_bft_user_id: %{}
    }
  end

  defp format_iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_iso8601(_), do: nil

  defp public_team_workspace(_binding, _usage, false), do: nil
  defp public_team_workspace(nil, nil, true), do: nil

  defp public_team_workspace(%{status: "unbound"} = binding, _usage, true) do
    %{
      "binding_id" => binding.id,
      "binding_version" => binding.binding_version,
      "status" => "unbound"
    }
  end

  defp public_team_workspace(%{status: status} = binding, usage, true)
       when status in ~w(pending_signup pending_acceptance provisioning) do
    same_version? = is_map(usage) and usage.binding_version == binding.binding_version

    %{
      "binding_id" => binding.id,
      "binding_version" => binding.binding_version,
      "status" => status,
      "team_workspace_id" => binding.team_workspace_id,
      "comma_email" => binding.comma_email,
      "comma_user_id" => binding.comma_user_id,
      "invited_at" => format_iso8601(binding.bound_at),
      "cap_credits" => if(same_version?, do: usage.cap_credits, else: nil),
      "cap_is_custom" => if(same_version?, do: usage.cap_is_custom, else: false),
      "used_credits" => (usage && usage.used_credits) || 0,
      "remaining_credits" => if(same_version?, do: usage.member_remaining_credits, else: nil),
      "effective_remaining_credits" =>
        if(same_version?, do: usage.effective_remaining_credits, else: nil)
    }
    |> Map.merge(BridgeForTeams.TeamWorkspaceInvites.inviter_fields(loaded_inviter(binding)))
  end

  defp public_team_workspace(binding, usage, true) do
    same_version? =
      is_nil(binding) or (is_map(usage) and usage.binding_version == binding.binding_version)

    %{
      "binding_id" => binding && binding.id,
      "binding_version" => binding && binding.binding_version,
      "status" => (binding && binding.status) || (usage && usage.status),
      "team_workspace_id" =>
        (binding && binding.team_workspace_id) ||
          if(same_version?, do: usage && usage.workspace_id, else: nil),
      "comma_email" => binding && binding.comma_email,
      "comma_user_id" =>
        (binding && binding.comma_user_id) ||
          if(same_version?, do: usage && usage.comma_user_id, else: nil),
      "cap_credits" => if(same_version?, do: usage && usage.cap_credits, else: nil),
      "cap_is_custom" =>
        if(same_version?, do: (usage && usage.cap_is_custom) || false, else: false),
      "used_credits" => (usage && usage.used_credits) || 0,
      "remaining_credits" =>
        if(same_version?, do: usage && usage.member_remaining_credits, else: nil),
      "effective_remaining_credits" =>
        if(same_version?, do: usage && usage.effective_remaining_credits, else: nil)
    }
  end

  defp loaded_inviter(%{bound_by_user: %Ecto.Association.NotLoaded{}}), do: nil
  defp loaded_inviter(%{bound_by_user: user}), do: user

  defp display_name(user, identity) do
    trimmed(user.name) || (identity && trimmed(identity.display_name)) || trimmed(user.email)
  end

  # Feishu first: phone-only Feishu users have no email, only this identity.
  defp primary_sso_identity(%{org_sso_identities: identities}) when is_list(identities) do
    identities
    |> Enum.sort_by(&if(&1.provider == "feishu", do: 0, else: 1))
    |> List.first()
  end

  defp primary_sso_identity(_user), do: nil

  defp record_denied(org, user, action, resource_id, metadata) do
    _ =
      Observability.record_write_attempt(%{
        org_id: org.id,
        actor_user_id: user.id,
        actor_label: actor_label(user),
        action: action,
        resource_type: "org_member",
        resource_id: resource_id,
        resource_label: resource_label(resource_id),
        result: "denied",
        reason: :forbidden,
        request_id: SystemsRuntime.Proc.uuid(),
        surface: "members",
        metadata: metadata
      })

    :ok
  end

  defp resource_label(nil), do: "Org member write attempt"
  defp resource_label(user_id), do: "Org member #{String.slice(user_id, 0, 8)}"

  defp audit_opts(user) do
    [
      actor_user_id: user.id,
      actor_label: actor_label(user),
      request_id: SystemsRuntime.Proc.uuid()
    ]
  end

  defp actor_label(user), do: trimmed(user.email) || trimmed(user.name) || user.id

  defp uuid_or_nil(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp normalize_email(email) when is_binary(email),
    do: email |> String.trim() |> String.downcase()

  defp normalize_email(_email), do: ""

  defp text(value) when is_binary(value), do: value
  defp text(_value), do: nil

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed(_value), do: nil

  defp present?(value), do: not is_nil(trimmed(value))

  defp forbidden(message), do: {:error, 403, "forbidden", message, %{}}

  defp owner_required,
    do:
      {:error, 403, "owner_required", gettext("Only owners can grant or remove the owner role."),
       %{}}

  defp invalid_role,
    do: {:error, 422, "invalid_role", gettext("Role must be owner, admin or member."), %{}}

  defp member_not_found, do: {:error, 404, "member_not_found", gettext("Member not found."), %{}}

  defp write_failed(message), do: {:error, 500, "write_failed", message, %{}}
end
