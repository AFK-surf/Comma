defmodule Comma.AccountDeletion do
  @moduledoc """
  A registered User deletes their own Comma account.

  The User asks for a code (`request_code/2`), which is mailed to the account
  email, and confirms with it (`schedule/2`). Confirming refuses while a
  subscription of an owned Workspace still renews (the User cancels renewal
  in the Stripe portal first; a subscription that no longer renews ends by
  itself) or while the User is the only owner of a Comma for Teams
  Organization (asking for the code refuses both too), signs the account out
  everywhere and sets `deletion_scheduled_at`
  seven days ahead. Signing in again before then takes the deletion back
  (`cancel/2`, called by `Comma.Accounts.Sessions`).

  When the seven days are over, the hourly sweep
  (`Comma.Workers.AccountDeletionSweep`, `delete_due/1`) deletes the account
  in one transaction, which cannot be undone:

    * revokes every Auth Session and the account's station credentials;
    * marks the owned Workspaces `deleted` and deletes their Mini Apps;
    * removes the account's identities, links, shares and per-user state;
    * keeps the User row without personal data: a placeholder email, no name,
      avatar or locale, status `deleted`, and a keyed hash of the old email
      (`deleted_email_hash`) so a new account with it gets no registration
      credits;
    * queues an `account_deletion` operation
      (`Comma.Workers.AccountDeletion`) that stops the Workspaces' outside
      effects in Salix and cleans up the avatar objects.

  Salix Conversation and file content of the Workspaces stays in their Tenant,
  where no one can reach it any more.
  """

  import Ecto.Query

  require Logger

  alias Comma.Accounts.{Repository, Sessions, User, UserAvatar}

  alias Comma.Data.{
    TaskCollaborator,
    TaskRequest,
    TaskRequestGrant,
    TeamBindingWatermark,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.{AuthChallenges, Collaborations, Operations, Repo, TaskRequests, TeamWorkspaces}
  alias Comma.Ports.CftBridge
  alias Ecto.Multi

  @operation_type "account_deletion"
  @owner_type "user"
  @placeholder_domain "deleted.comma.invalid"
  @renewing_statuses ~w(active trialing past_due unpaid paused)
  @grace_seconds 7 * 24 * 60 * 60
  @sweep_batch 100

  # Rows that exist only for the account, by table and the column naming it.
  # Auth Sessions and Workspace memberships stay: revoked sessions fence old
  # credentials, and memberships name the Groups that station revocations reach.
  # Personal-domain rows deleted on account deletion. Company-domain rows
  # (`kind == "team"` workspaces, org-scoped grants/requests/collaborations)
  # are preserved and suspended separately in `delete_locked/3`.
  @owned_rows [
    {"comma_user_identities", :user_id},
    {"comma_telegram_dm_links", :owner_user_id},
    {"comma_telegram_dm_claim_codes", :owner_user_id},
    {"comma_telegram_oidc_attempts", :owner_user_id},
    {"comma_imessage_dm_links", :owner_user_id},
    {"comma_imessage_dm_claim_codes", :owner_user_id},
    {"comma_im_guest_claims", :consumed_by_user_id},
    {"comma_im_guest_peers", :converted_user_id},
    {"comma_line_dm_links", :owner_user_id},
    {"comma_line_dm_claim_codes", :owner_user_id},
    {"comma_linear_install_attempts", :owner_user_id},
    {"comma_linear_members", :user_id},
    {"comma_recommendation_profiles", :user_id},
    {"comma_member_source_consents", :user_id},
    {"comma_provider_user_links", :user_id},
    {"comma_task_panel_dismissals", :user_id},
    {"comma_assistant_chat_bindings", :user_id},
    {"comma_admin_access_overrides", :user_id},
    {"comma_personal_meeting_settings", :user_id}
  ]

  def operation_type, do: @operation_type

  @doc """
  Mails the signed-in User the code that confirms deletion. Refuses with
  `{:error, :sole_owner_must_transfer, orgs}` while the User is the only owner
  of a Comma for Teams Organization (see `no_sole_owned_org/1`).
  """
  def request_code(user_id, attrs) when is_binary(user_id) and is_map(attrs) do
    with {:ok, user} <- deletable_user(user_id),
         :ok <- no_renewing_subscription(user_id),
         :ok <- no_sole_owned_org(user_id) do
      AuthChallenges.request_account_deletion(user, attrs)
    end
  end

  @doc """
  Confirms deletion with the mailed code: signs the account out everywhere and
  deletes it after seven days unless the User signs in again before then.
  """
  def schedule(user_id, attrs) when is_binary(user_id) and is_map(attrs) do
    with {:ok, _user} <- deletable_user(user_id),
         :ok <- no_renewing_subscription(user_id),
         :ok <- no_sole_owned_org(user_id),
         :ok <- AuthChallenges.verify_account_deletion(user_id, attrs) do
      since = SystemsClock.system_time(:second)
      scheduled_at = DateTime.add(SystemsClock.timestamp(:utc_datetime_usec), @grace_seconds)

      case Repo.transaction(fn -> schedule_locked(user_id, scheduled_at) end) do
        {:ok, {scheduled_at, revocations}} ->
          Comma.Stations.Revocations.publish(revocations)
          Comma.Stations.Revocations.publish_since(user_id, since)
          {:ok, scheduled_at}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "Takes back a deletion that has not happened yet; a no-op without one."
  def cancel(user_id, opts \\ []) when is_binary(user_id) do
    repo = Keyword.get(opts, :repo, Repo)

    from(u in User,
      where: u.id == ^user_id and u.status == "active" and not is_nil(u.deletion_scheduled_at)
    )
    |> repo.update_all(
      set: [deletion_scheduled_at: nil, updated_at: SystemsClock.timestamp(:utc_datetime_usec)]
    )

    :ok
  end

  @doc "Deletes up to #{@sweep_batch} accounts whose deletion time has come."
  def delete_due(now \\ SystemsClock.timestamp(:utc_datetime_usec)) do
    from(u in User,
      where: u.status == "active" and u.deletion_scheduled_at <= ^now,
      order_by: [asc: u.deletion_scheduled_at, asc: u.id],
      limit: @sweep_batch,
      select: u.id
    )
    |> Repo.all()
    |> Enum.each(fn user_id ->
      case delete(user_id, now) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("account deletion failed user_id=#{user_id} reason=#{inspect(reason)}")
      end
    end)
  end

  defp delete(user_id, now) do
    with {:ok, hash} <- email_hash_for(user_id) do
      since = SystemsClock.system_time(:second)

      case Repo.transaction(fn -> delete_locked(user_id, hash, now) end) do
        {:ok, {avatar_ids, guest_collaborator_ids, notices}} ->
          Comma.Stations.Revocations.publish_since(user_id, since)
          Enum.each(guest_collaborator_ids, &Comma.CollaborationGuests.broadcast_revoked/1)
          Enum.each(notices.org_ids, &TeamWorkspaces.colleagues_changed/1)
          Enum.each(notices.incoming_ws_ids, &TaskRequests.broadcast_incoming_changed/1)

          Enum.each(notices.sent_notices, fn {uid, org_id} ->
            TaskRequests.broadcast_sent_changed(uid, org_id)
          end)

          Enum.each(notices.collab_user_ids, &Collaborations.broadcast_changed/1)
          Enum.each(avatar_ids, &enqueue_avatar_cleanup/1)
          Comma.Analytics.identify(user_id)
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "Whether an account with this email was deleted before."
  def deleted_email?(email) when is_binary(email) do
    case email_hash(email) do
      {:ok, hash} ->
        Repo.exists?(from(u in User, where: u.deleted_email_hash == ^hash))

      {:error, _reason} ->
        false
    end
  end

  defp deletable_user(user_id) do
    case Repository.get_user(user_id) do
      {:ok, %User{kind: "registered", status: "active"} = user} -> {:ok, user}
      {:ok, %User{}} -> {:error, :forbidden}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  defp email_hash_for(user_id) do
    {:ok, user} = Repository.get_user(user_id)

    case email_hash(user.email) do
      {:ok, hash} -> {:ok, hash}
      {:error, _reason} -> {:error, :auth_unavailable}
    end
  end

  # Keyed with the auth secret under its own purpose, so the stored hash does
  # not let a database reader test guessed emails.
  @doc false
  def email_hash(email) do
    case SystemsRuntime.get_env(:comma_core, :auth, []) |> get_in([:secret]) do
      secret when is_binary(secret) and secret != "" ->
        {:ok, :crypto.mac(:hmac, :sha256, secret, "comma-deleted-account-email-v1:" <> email)}

      _ ->
        {:error, :auth_not_configured}
    end
  end

  @doc false
  def no_renewing_subscription(user_id) do
    accounts =
      Repo.all(
        from(w in Workspace,
          where: w.owner_user_id == ^user_id and w.kind != "team" and w.status != "deleted",
          select: w.billing_owner_id
        )
      )

    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        SELECT 1
        FROM billing_subscriptions
        WHERE billing_account_id = ANY($1)
          AND status = ANY($2)
          AND COALESCE(source_metadata ->> 'cancel_at_period_end', 'false') <> 'true'
        LIMIT 1
        """,
        [accounts, @renewing_statuses]
      )

    if rows == [], do: :ok, else: {:error, :subscription_active}
  end

  @doc """
  An Organization must keep an owner, so a User who is the only owner of one
  transfers ownership or adds an owner first. Only a User with a live Team
  Workspace can own one through Comma, so only that User needs Comma for
  Teams: when it does not answer, the check fails closed with
  `:bft_subsystem_unavailable`.
  """
  def no_sole_owned_org(user_id) do
    team_workspace? =
      Repo.exists?(
        from(w in Workspace,
          where:
            w.owner_user_id == ^user_id and w.kind == "team" and
              w.status not in ["suspended", "deleted"]
        )
      )

    if team_workspace? do
      case CftBridge.sole_owner_orgs_for_comma_user(user_id) do
        {:ok, []} -> :ok
        {:ok, orgs} when is_list(orgs) -> {:error, :sole_owner_must_transfer, orgs}
        _unavailable -> {:error, :bft_subsystem_unavailable}
      end
    else
      :ok
    end
  end

  defp schedule_locked(user_id, scheduled_at) do
    user = Repo.one(from(u in User, where: u.id == ^user_id, lock: "FOR UPDATE"))

    unless match?(%User{kind: "registered", status: "active"}, user) do
      Repo.rollback(:forbidden)
    end

    # Acquire per-group Comma.Repo credential lifecycle locks in deterministic
    # sorted order before revoking sessions/user state and advancing SalixStore
    # revocation watermarks so concurrent credential issuance blocks until this
    # outer Comma.Repo transaction commits and cannot escape revocation.
    groups =
      Repo.all(
        from(m in WorkspaceMembership,
          join: w in Workspace,
          on: w.id == m.workspace_id,
          where: m.user_id == ^user_id and not is_nil(w.salix_group_id),
          distinct: true,
          select: {w.salix_tenant_id, w.salix_group_id}
        )
      )
      |> Enum.sort_by(&elem(&1, 1))

    Enum.each(groups, fn {_tenant_id, group_id} ->
      Comma.Stations.Members.lock_group_cred_lifecycle!(group_id)
    end)

    {:ok, _count} =
      Sessions.revoke_all(user_id, repo: Repo, reason: "user_deletion_scheduled")

    user
    |> Ecto.Changeset.change(
      deletion_scheduled_at: scheduled_at,
      auth_epoch: user.auth_epoch + 1
    )
    |> Repo.update!()

    revocation_now = SystemsClock.system_time(:second)

    revocations =
      Enum.flat_map(groups, fn {tenant_id, group_id} ->
        if is_binary(tenant_id) and is_binary(group_id) do
          {_rev_at, revs} =
            SalixStore.Stations.Revocations.revoke_member_monotonic!(
              tenant_id,
              group_id,
              user_id,
              revocation_now
            )

          revs
        else
          []
        end
      end)

    {scheduled_at, revocations}
  end

  # A sign-in that took the deletion back holds the same row lock, so the
  # schedule is read again under it.
  defp delete_locked(user_id, hash, now) do
    user = Repo.one(from(u in User, where: u.id == ^user_id, lock: "FOR UPDATE"))

    due? =
      match?(%User{kind: "registered", status: "active"}, user) and
        not is_nil(user.deletion_scheduled_at) and
        DateTime.compare(user.deletion_scheduled_at, now) != :gt

    unless due?, do: Repo.rollback(:not_due)

    :ok = Comma.Billing.SignupCredits.reserve_gmail_history(user.email)

    case Comma.Auth.Abuse.retire_email(user.email) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end

    # Revocations reach the Groups of the account's Workspaces, so they run
    # while the memberships still name them.
    {:ok, _count} = Sessions.revoke_all(user_id, repo: Repo, reason: "user_deleted")
    _ = Comma.Stations.Revocations.user_revoked(Repo, user_id)

    # Acquire `(org_id, bft_user_id)` advisory locks in deterministic sorted
    # order BEFORE locking `comma_workspaces FOR UPDATE`, matching
    # `Comma.TeamWorkspaces` lock order (`User -> advisory_lock -> Workspace`).
    team_binding_keys =
      Repo.all(
        from(w in Workspace,
          where:
            w.owner_user_id == ^user_id and w.kind == "team" and
              w.status not in ["suspended", "deleted"] and
              not is_nil(w.org_id) and not is_nil(w.bft_user_id),
          select: {w.org_id, w.bft_user_id}
        )
      )
      |> Enum.uniq()
      |> Enum.sort()

    Enum.each(team_binding_keys, fn {org_id, bft_user_id} ->
      Comma.TeamWorkspaces.advisory_lock_binding!(org_id, bft_user_id)
    end)

    # Partition workspaces by domain: personal workspaces are deleted;
    # company-owned (`kind == "team"`) workspaces are suspended and preserved.
    owned_workspaces =
      Repo.all(
        from(w in Workspace,
          where: w.owner_user_id == ^user_id and w.status != "deleted",
          order_by: [asc: w.id],
          lock: "FOR UPDATE"
        )
      )

    {team_workspaces, personal_workspaces} =
      Enum.split_with(owned_workspaces, &(&1.kind == "team"))

    workspace_ids = Enum.map(personal_workspaces, & &1.id)

    active_team_workspaces =
      Enum.filter(team_workspaces, &(&1.status not in ["suspended", "deleted"]))

    if workspace_ids != [] do
      from(w in Workspace, where: w.id in ^workspace_ids)
      |> Repo.update_all(set: [status: "deleted", updated_at: now])

      for workspace_id <- workspace_ids do
        {:ok, _count} = Comma.MiniApps.delete_workspace_apps(workspace_id)
      end
    end

    # Only suspend currently active/provisioning team workspaces. Historical
    # already-suspended seats are left untouched so we never overwrite a
    # rebound successor's binding watermark.
    team_results =
      Enum.map(active_team_workspaces, fn team_ws ->
        suspend_team_workspace_on_account_deletion!(team_ws, user_id, now)
      end)

    team_guest_collaborator_ids = Enum.flat_map(team_results, & &1.guest_ids)

    # Personal links to Comma for Teams organizations end with the account,
    # with or without a Team Workspace. A deployment without Comma for Teams
    # has no organization to hold one.
    if CftBridge.impl() do
      Oban.insert!(
        Comma.Oban,
        Comma.Workers.EraseCftPersonalLinks.new(%{"comma_user_id" => user_id})
      )
    end

    avatar_ids =
      Repo.all(
        from(a in UserAvatar,
          where: a.user_id == ^user_id and a.status == "active",
          select: a.id
        )
      )

    from(a in UserAvatar, where: a.id in ^avatar_ids)
    |> Repo.update_all(set: [status: "cleanup", updated_at: now])

    collaboration_groups =
      Repo.all(
        from(c in TaskCollaborator,
          join: w in Workspace,
          on: w.id == c.workspace_id,
          where:
            c.host_user_id == ^user_id and w.kind != "team" and c.group_id != w.salix_group_id,
          distinct: true,
          select: %{"salix_tenant_id" => w.salix_tenant_id, "group_id" => c.group_id}
        )
      )

    personal_guest_collaborator_ids =
      Repo.all(
        from(c in TaskCollaborator,
          join: w in Workspace,
          on: w.id == c.workspace_id,
          where: c.host_user_id == ^user_id and w.kind != "team" and is_nil(c.user_id),
          select: c.id
        )
      )

    guest_collaborator_ids =
      Enum.uniq(personal_guest_collaborator_ids ++ team_guest_collaborator_ids)

    personal_notices = delete_personal_domain_rows!(user_id, workspace_ids, now)

    notices = %{
      org_ids:
        team_results
        |> Enum.map(& &1.org_id)
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq(),
      incoming_ws_ids:
        (Enum.flat_map(team_results, & &1.incoming_ws_ids) ++ personal_notices.incoming_ws_ids)
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq(),
      sent_notices:
        (Enum.flat_map(team_results, & &1.sent_notices) ++ personal_notices.sent_notices)
        |> Enum.uniq(),
      collab_user_ids:
        (Enum.flat_map(team_results, & &1.collab_user_ids) ++ personal_notices.collab_user_ids)
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()
    }

    # Revoked auth sessions remain to fence old tokens; clear their
    # `login_identity_id` before deleting `comma_user_identities` (`ON DELETE RESTRICT`).
    from(s in "comma_auth_sessions",
      where: s.user_id == ^user_id and not is_nil(s.login_identity_id)
    )
    |> Repo.update_all(set: [login_identity_id: nil])

    for {table, column} <- @owned_rows do
      from(r in table, where: field(r, ^column) == ^user_id) |> Repo.delete_all()
    end

    user
    |> Ecto.Changeset.change(
      email: placeholder_email(),
      name: nil,
      avatar_id: nil,
      locale: nil,
      review_login_code_hash: nil,
      signup_credit_eligible: false,
      status: "deleted",
      auth_epoch: user.auth_epoch + 1,
      deletion_scheduled_at: nil,
      deleted_at: now,
      deleted_email_hash: hash
    )
    |> Repo.update!()

    operation_id = "op_account_deletion_" <> user_id

    Multi.new()
    |> Operations.create_with_job(
      %{
        operation_id: operation_id,
        operation_type: @operation_type,
        owner_type: @owner_type,
        owner_id: user_id,
        generation: 1,
        status: "pending",
        attempt: 0,
        external_idempotency_key: "account_deletion:" <> user_id,
        metadata: %{
          "workspace_ids" => workspace_ids,
          "collaboration_groups" => collaboration_groups
        }
      },
      Comma.Workers.AccountDeletion.new(%{"operation_id" => operation_id})
    )
    |> Repo.transaction()
    |> case do
      {:ok, _changes} -> {avatar_ids, guest_collaborator_ids, notices}
      {:error, _step, reason, _changes} -> Repo.rollback(reason)
    end
  end

  defp suspend_team_workspace_on_account_deletion!(%Workspace{} = team_ws, user_id, now) do
    observed_version = max(team_ws.binding_version || 0, 1)
    binding_id = team_ws.binding_id || "account_deleted:" <> team_ws.id

    # `(org_id, bft_user_id)` advisory lock was already acquired in sorted order
    # before locking `comma_workspaces`; re-calling here is a re-entrant no-op
    # that also covers any seat that transitioned in between.
    watermark_matches? =
      if is_binary(team_ws.org_id) and is_binary(team_ws.bft_user_id) do
        Comma.TeamWorkspaces.advisory_lock_binding!(team_ws.org_id, team_ws.bft_user_id)

        wm =
          Repo.one(
            from(w in TeamBindingWatermark,
              where: w.org_id == ^team_ws.org_id and w.bft_user_id == ^team_ws.bft_user_id,
              lock: "FOR UPDATE"
            )
          )

        is_nil(wm) or wm.target_workspace_id == team_ws.id
      else
        true
      end

    team_ws
    |> Ecto.Changeset.change(status: "suspended", updated_at: now)
    |> Repo.update!()

    from(m in WorkspaceMembership,
      where: m.workspace_id == ^team_ws.id and m.user_id == ^user_id
    )
    |> Repo.update_all(set: [status: "removed", updated_at: now])

    if watermark_matches? and is_binary(team_ws.org_id) and is_binary(team_ws.bft_user_id) do
      # Guard against stale overwrite: only write if no row exists or the row
      # still points to this exact workspace and is not ahead in version.
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        INSERT INTO comma_team_binding_watermarks (
          org_id, bft_user_id, binding_id, last_version, last_op,
          target_comma_user_id, target_workspace_id, updated_at
        )
        VALUES ($1, $2, $3, $4, 'suspend', $5, $6, $7)
        ON CONFLICT (org_id, bft_user_id) DO UPDATE SET
          binding_id = EXCLUDED.binding_id,
          last_version = GREATEST(comma_team_binding_watermarks.last_version, EXCLUDED.last_version),
          last_op = 'suspend',
          target_comma_user_id = EXCLUDED.target_comma_user_id,
          target_workspace_id = EXCLUDED.target_workspace_id,
          updated_at = EXCLUDED.updated_at
        WHERE comma_team_binding_watermarks.target_workspace_id IS NOT DISTINCT FROM EXCLUDED.target_workspace_id
          AND comma_team_binding_watermarks.last_version <= EXCLUDED.last_version
        """,
        [
          team_ws.org_id,
          team_ws.bft_user_id,
          binding_id,
          observed_version,
          user_id,
          team_ws.id,
          now
        ]
      )
    end

    {_revoked_count, revoked_grantees} =
      from(g in TaskRequestGrant,
        where:
          g.org_id == ^team_ws.org_id and
            (g.workspace_id == ^team_ws.id or g.grantee_user_id == ^user_id) and
            g.status in ["invited", "active"],
        select: g.grantee_user_id
      )
      |> Repo.update_all(set: [status: "revoked", revoked_at: now, updated_at: now])

    {_declined_count, declined_requests} =
      from(r in TaskRequest,
        where:
          r.org_id == ^team_ws.org_id and r.status == "pending" and
            (r.workspace_id == ^team_ws.id or r.sender_user_id == ^user_id),
        select: {r.workspace_id, r.sender_user_id}
      )
      |> Repo.update_all(set: [status: "declined", decided_at: now, updated_at: now])

    hosted_collab_user_ids =
      Repo.all(
        from(c in TaskCollaborator,
          where:
            c.workspace_id == ^team_ws.id and c.status in ["invited", "active"] and
              not is_nil(c.user_id),
          distinct: true,
          select: c.user_id
        )
      )

    collab_ids =
      Repo.all(
        from(c in TaskCollaborator,
          join: w in Workspace,
          on: w.id == c.workspace_id,
          where:
            w.kind == "team" and w.org_id == ^team_ws.org_id and c.user_id == ^user_id and
              c.status in ["invited", "active"],
          select: c.id
        )
      )

    if collab_ids != [] do
      from(c in TaskCollaborator, where: c.id in ^collab_ids)
      |> Repo.update_all(set: [status: "removed", decided_at: now, updated_at: now])

      from(s in Comma.Data.CollaborationGuestSession,
        where: s.collaborator_id in ^collab_ids and is_nil(s.revoked_at)
      )
      |> Repo.update_all(set: [revoked_at: now, updated_at: now])
    end

    removed_member_user_ids = if(collab_ids != [], do: [user_id], else: [])

    if is_binary(team_ws.salix_group_id) do
      Comma.Stations.Members.lock_group_cred_lifecycle!(team_ws.salix_group_id)
    end

    revocation_now = SystemsClock.system_time(:second)

    suspended_at =
      if is_binary(team_ws.salix_tenant_id) and is_binary(team_ws.salix_group_id) and
           is_binary(user_id) do
        {at, _revs} =
          SalixStore.Stations.Revocations.revoke_member_monotonic!(
            team_ws.salix_tenant_id,
            team_ws.salix_group_id,
            user_id,
            revocation_now
          )

        at
      else
        revocation_now
      end

    Oban.insert!(
      Comma.Oban,
      Comma.Workers.TeamWorkspaceSuspension.new(%{
        "workspace_id" => team_ws.id,
        "user_id" => user_id,
        "binding_id" => binding_id,
        "binding_version" => observed_version,
        "suspended_at" => suspended_at,
        "guest_collaborator_ids" => collab_ids,
        "removed_member_user_ids" => removed_member_user_ids
      })
    )

    if watermark_matches? and is_binary(team_ws.org_id) and is_binary(team_ws.bft_user_id) do
      Oban.insert!(
        Comma.Oban,
        Comma.Workers.NotifyBftAccountDeleted.new(%{
          "org_id" => team_ws.org_id,
          "bft_user_id" => team_ws.bft_user_id,
          "comma_user_id" => user_id,
          "workspace_id" => team_ws.id,
          "binding_id" => binding_id,
          "binding_version" => observed_version
        })
      )
    end

    sent_user_ids =
      (revoked_grantees ++ Enum.map(declined_requests, &elem(&1, 1)))
      |> Enum.filter(&(is_binary(&1) and &1 != user_id))
      |> Enum.uniq()

    %{
      guest_ids: collab_ids,
      org_id: team_ws.org_id,
      incoming_ws_ids:
        Enum.map(declined_requests, &elem(&1, 0))
        |> Enum.filter(&(is_binary(&1) and &1 != team_ws.id))
        |> Enum.uniq(),
      sent_notices: Enum.map(sent_user_ids, &{&1, team_ws.org_id}),
      collab_user_ids: Enum.reject(hosted_collab_user_ids, &(&1 == user_id))
    }
  end

  defp delete_personal_domain_rows!(user_id, personal_workspace_ids, now) do
    from(r in Comma.SwarmTaskRequests.Request, where: r.requester_user_id == ^user_id)
    |> Repo.delete_all()

    incoming_ws_ids =
      Repo.all(
        from(r in TaskRequest,
          where: r.sender_user_id == ^user_id and is_nil(r.org_id) and r.status == "pending",
          distinct: true,
          select: r.workspace_id
        )
      )

    from(r in TaskRequest, where: r.sender_user_id == ^user_id and is_nil(r.org_id))
    |> Repo.delete_all()

    declined_incoming_senders =
      if personal_workspace_ids != [] do
        {_count, senders} =
          from(r in TaskRequest,
            where:
              r.workspace_id in ^personal_workspace_ids and is_nil(r.org_id) and
                r.status == "pending",
            select: r.sender_user_id
          )
          |> Repo.update_all(set: [status: "declined", decided_at: now, updated_at: now])

        senders
      else
        []
      end

    revoked_grantees =
      Repo.all(
        from(g in TaskRequestGrant,
          where: g.created_by == ^user_id and is_nil(g.org_id) and g.status == "active",
          distinct: true,
          select: g.grantee_user_id
        )
      )

    from(g in TaskRequestGrant,
      where: (g.grantee_user_id == ^user_id or g.created_by == ^user_id) and is_nil(g.org_id)
    )
    |> Repo.delete_all()

    personal_collab_rows =
      Repo.all(
        from(c in TaskCollaborator,
          join: w in Workspace,
          on: w.id == c.workspace_id,
          where: w.kind != "team" and (c.user_id == ^user_id or c.host_user_id == ^user_id),
          select: {c.id, c.host_user_id, c.user_id, c.status}
        )
      )

    personal_collab_ids = Enum.map(personal_collab_rows, &elem(&1, 0))

    collab_user_ids =
      personal_collab_rows
      |> Enum.flat_map(fn {_id, host_id, member_id, status} ->
        if status in ["invited", "active"] do
          [host_id, member_id]
        else
          []
        end
      end)
      |> Enum.filter(&(is_binary(&1) and &1 != user_id))
      |> Enum.uniq()

    if personal_collab_ids != [] do
      from(c in TaskCollaborator, where: c.id in ^personal_collab_ids) |> Repo.delete_all()
    end

    team_ws_subquery = from(w in Workspace, where: w.kind == "team", select: w.id)

    from(s in "comma_task_shares",
      where: s.created_by == ^user_id and s.workspace_id not in subquery(team_ws_subquery)
    )
    |> Repo.delete_all()

    from(s in "comma_document_shares",
      where: s.created_by == ^user_id and s.workspace_id not in subquery(team_ws_subquery)
    )
    |> Repo.delete_all()

    sent_user_ids =
      (revoked_grantees ++ declined_incoming_senders)
      |> Enum.filter(&(is_binary(&1) and &1 != user_id))
      |> Enum.uniq()

    %{
      incoming_ws_ids: Enum.reject(incoming_ws_ids, &(&1 in personal_workspace_ids)),
      sent_notices: Enum.map(sent_user_ids, &{&1, nil}),
      collab_user_ids: collab_user_ids
    }
  end

  defp placeholder_email do
    "d-" <>
      Base.encode16(SystemsRuntime.Proc.random_bytes(12), case: :lower) <>
      "@" <> @placeholder_domain
  end

  defp enqueue_avatar_cleanup(avatar_id) do
    case Oban.insert(
           Comma.Oban,
           Comma.Workers.ProfileAvatarCleanup.new(%{"avatar_id" => avatar_id})
         ) do
      {:ok, _job} -> :ok
      {:error, _reason} -> :ok
    end
  end
end
