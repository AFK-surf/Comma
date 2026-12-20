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

    * collects and writes station revocations, then hard-deletes Auth Sessions
      (cascading notification/live-status targets), personal Workspace
      memberships, Boruta OAuth tokens, and authorize requests;
    * marks owned personal Workspaces `deleted` with mutable PII scrubbed,
      deletes their Mini Apps and personal Workspace child tables, and marks
      active and pending avatars for cleanup;
    * removes the account's identities, links, shares and per-user state while
      preserving company-domain (`team`) Workspaces and swarm task requests;
    * scrubs raw email/name snapshots from `comma_admin_audit_events` and
      `billing_provider_customers` (preserving `provider_customer_id` and
      statutory financial ledgers);
    * keeps the User row without personal data: a placeholder email, no name,
      avatar or locale, status `deleted`, and a keyed hash of the old email
      (`deleted_email_hash`) so a new account with it gets no registration
      credits;
    * queues an `account_deletion` operation
      (`Comma.Workers.AccountDeletion`) that stops the Workspaces' outside
      effects in Salix (API keys, Voice, Agents, Meetings, IM connections,
      Linear OAuth, Cloud VM, coding sandboxes, Colab), enqueues bounded
      full-storage Salix tenant erasure (`Comma.Workers.SalixTenantErasure`),
      scrubs billing customer PII idempotently, optionally deletes the PostHog
      person, and cleans up the avatar objects.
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
  alias Comma.OauthIdp.{AuthorizeRequests, HashedAccessTokens}
  alias Comma.Ports.CftBridge
  alias Ecto.Multi

  @operation_type "account_deletion"
  @owner_type "user"
  @placeholder_domain "deleted.comma.invalid"
  @renewing_statuses ~w(active trialing past_due unpaid paused)
  @grace_seconds 7 * 24 * 60 * 60
  @sweep_batch 100

  # Personal-domain rows owned directly by the account (deleted by table and
  # column on account deletion). Auth Sessions and personal Workspace memberships
  # are hard-deleted in `delete_locked/4` after station revocations are collected;
  # company-domain rows (`kind == "team"` workspaces, org-scoped grants/requests/
  # collaborations) are preserved and suspended separately.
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
    {"comma_user_desktop_flags", :user_id},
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
        {:ok, {scheduled_at, revocations, revoked_oauth_tokens}} ->
          Comma.Stations.Revocations.publish(revocations)
          Comma.Stations.Revocations.publish_since(user_id, since)
          HashedAccessTokens.invalidate_tokens(revoked_oauth_tokens)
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
        {:ok, _result} ->
          :ok

        {:error, reason} ->
          Logger.warning("account deletion failed user_id=#{user_id} reason=#{inspect(reason)}")
      end
    end)
  end

  @doc """
  Immediately deletes a registered active account without waiting for the
  7-day grace window (for audited operator execution). Enforces the same
  renewing-subscription and sole-CFT-owner safety checks as self-service.
  """
  def delete_now(user_id, now \\ SystemsClock.timestamp(:utc_datetime_usec))
      when is_binary(user_id) do
    with {:ok, _user} <- deletable_user(user_id),
         :ok <- no_renewing_subscription(user_id),
         :ok <- no_sole_owned_org(user_id),
         {:ok, hash} <- email_hash_for(user_id) do
      case Repo.transaction(fn -> delete_locked(user_id, hash, now, immediate?: true) end) do
        {:ok, effects} ->
          run_post_commit(user_id, effects)
          {:ok, %{operation_id: effects.operation_id}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc false
  def delete_now_in_tx(user_id, now \\ SystemsClock.timestamp(:utc_datetime_usec))
      when is_binary(user_id) do
    with {:ok, _user} <- deletable_user(user_id),
         :ok <- no_renewing_subscription(user_id),
         :ok <- no_sole_owned_org(user_id),
         {:ok, hash} <- email_hash_for(user_id) do
      # Runs inside `execute_comma_audited`'s transaction; any `Repo.rollback/1`
      # inside `delete_locked/4` returns `{:error, reason}` to the outer handler
      # so audit failure recording stays intact.
      Repo.transaction(fn -> delete_locked(user_id, hash, now, immediate?: true) end)
    end
  end

  @doc false
  def run_post_commit(user_id, effects) when is_binary(user_id) and is_map(effects) do
    Comma.Stations.Revocations.publish(effects.station_revocations)
    HashedAccessTokens.invalidate_tokens(effects.revoked_oauth_tokens)
    Enum.each(effects.guest_collaborator_ids, &Comma.CollaborationGuests.broadcast_revoked/1)
    Enum.each(effects.notices.org_ids, &TeamWorkspaces.colleagues_changed/1)
    Enum.each(effects.notices.incoming_ws_ids, &TaskRequests.broadcast_incoming_changed/1)

    Enum.each(effects.notices.sent_notices, fn {uid, org_id} ->
      TaskRequests.broadcast_sent_changed(uid, org_id)
    end)

    Enum.each(effects.notices.collab_user_ids, &Collaborations.broadcast_changed/1)
    Enum.each(effects.avatar_ids, &enqueue_avatar_cleanup/1)
    _ = BillingCore.Accounts.scrub_provider_customer_pii(effects.billing_account_ids)

    unless Comma.Analytics.person_deletion_configured?() do
      Comma.Analytics.identify(user_id)
    end

    :ok
  end

  defp delete(user_id, now) do
    with {:ok, hash} <- email_hash_for(user_id) do
      case Repo.transaction(fn -> delete_locked(user_id, hash, now) end) do
        {:ok, effects} ->
          run_post_commit(user_id, effects)
          {:ok, %{operation_id: effects.operation_id}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Read-only preflight eligibility check using the exact guards enforced by
  `delete_now/2` and `schedule/2`. Fails closed with a `"billing_unavailable"`
  or `"bft_subsystem_unavailable"` blocker if a required store cannot answer.
  """
  @spec preflight(String.t()) :: {:ok, map()} | {:error, :not_found}
  def preflight(user_id) when is_binary(user_id) do
    case Repository.get_user(user_id) do
      {:error, :not_found} ->
        {:error, :not_found}

      {:ok, %User{} = user} ->
        blockers =
          []
          |> maybe_add_user_blocker(user)
          |> maybe_add_subscription_blocker(user)
          |> maybe_add_sole_owner_blocker(user)

        {:ok,
         %{
           "user_status" => user.status,
           "user_kind" => user.kind,
           "deletion_scheduled_at" =>
             if(user.deletion_scheduled_at,
               do: DateTime.to_iso8601(user.deletion_scheduled_at),
               else: nil
             ),
           "eligible_for_immediate_deletion" => blockers == [],
           "blockers" => blockers
         }}
    end
  end

  def preflight(_user_id), do: {:error, :not_found}

  defp maybe_add_user_blocker(blockers, %User{kind: "registered", status: "active"}),
    do: blockers

  defp maybe_add_user_blocker(blockers, %User{kind: kind, status: status}) do
    code =
      cond do
        kind != "registered" -> "not_registered_user"
        status == "deleted" -> "already_deleted"
        true -> "user_not_active"
      end

    blockers ++ [%{"code" => code}]
  end

  defp maybe_add_subscription_blocker(blockers, %User{status: "active", id: user_id}) do
    case safe_no_renewing_subscription(user_id) do
      :ok -> blockers
      {:error, :subscription_active} -> blockers ++ [%{"code" => "subscription_active"}]
      {:error, :billing_unavailable} -> blockers ++ [%{"code" => "billing_unavailable"}]
    end
  end

  defp maybe_add_subscription_blocker(blockers, _user), do: blockers

  defp maybe_add_sole_owner_blocker(blockers, %User{status: "active", id: user_id}) do
    case no_sole_owned_org(user_id) do
      :ok ->
        blockers

      {:error, :sole_owner_must_transfer, orgs} ->
        formatted =
          Enum.map(orgs, fn org ->
            %{"id" => org.org_id, "name" => org.org_name, "slug" => org.org_slug}
          end)

        blockers ++ [%{"code" => "sole_owner_must_transfer", "orgs" => formatted}]

      {:error, :bft_subsystem_unavailable} ->
        blockers ++ [%{"code" => "bft_subsystem_unavailable"}]
    end
  end

  defp maybe_add_sole_owner_blocker(blockers, _user), do: blockers

  defp safe_no_renewing_subscription(user_id) do
    if SystemsRuntime.Proc.whereis(BillingCore.Repo) != nil do
      no_renewing_subscription(user_id)
    else
      {:error, :billing_unavailable}
    end
  rescue
    _exception -> {:error, :billing_unavailable}
  catch
    :exit, _reason -> {:error, :billing_unavailable}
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
    groups = lock_member_groups_for_revocation!(user_id)

    {:ok, _count} =
      Sessions.revoke_all(user_id, repo: Repo, reason: "user_deletion_scheduled")

    revoked_oauth_tokens = HashedAccessTokens.revoke_all_for_user(user_id, repo: Repo)
    :ok = AuthorizeRequests.delete_for_user(user_id, repo: Repo)

    user
    |> Ecto.Changeset.change(
      deletion_scheduled_at: scheduled_at,
      auth_epoch: user.auth_epoch + 1
    )
    |> Repo.update!()

    revocations = revoke_member_groups_monotonic!(groups, user_id)

    {scheduled_at, revocations, revoked_oauth_tokens}
  end

  defp lock_member_groups_for_revocation!(user_id) do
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

    groups
  end

  defp revoke_member_groups_monotonic!(groups, user_id) do
    revocation_now = SystemsClock.system_time(:second)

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
  end

  # A sign-in that took the deletion back holds the same row lock, so the
  # schedule is read again under it.
  defp delete_locked(user_id, hash, now, opts \\ []) do
    immediate? = Keyword.get(opts, :immediate?, false)
    user = Repo.one(from(u in User, where: u.id == ^user_id, lock: "FOR UPDATE"))

    eligible? =
      match?(%User{kind: "registered", status: "active"}, user) and
        (immediate? or
           (not is_nil(user.deletion_scheduled_at) and
              DateTime.compare(user.deletion_scheduled_at, now) != :gt))

    unless eligible?, do: Repo.rollback(if(immediate?, do: :forbidden, else: :not_due))

    old_email = user.email

    :ok = Comma.Billing.SignupCredits.reserve_gmail_history(old_email)

    case Comma.Auth.Abuse.retire_email(old_email) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end

    # When bypassing the 7-day grace window, acquire the same per-group station
    # credential lifecycle locks as `schedule_locked/2` and advance monotonic
    # revocation watermarks so concurrent station credential issuance cannot
    # escape revocation.
    immediate_groups =
      if immediate?, do: lock_member_groups_for_revocation!(user_id), else: []

    # Collect station revocations while sessions and memberships still exist so
    # post-commit publish does not need to re-query deleted rows.
    {_count, session_revocations} =
      Sessions.revoke_all_collecting(user_id, repo: Repo, reason: "user_deleted", now: now)

    user_revocations =
      if immediate? do
        revoke_member_groups_monotonic!(immediate_groups, user_id)
      else
        Comma.Stations.Revocations.user_revoked(Repo, user_id)
      end

    station_revocations = user_revocations ++ session_revocations

    revoked_oauth_tokens = HashedAccessTokens.delete_all_for_user(user_id, repo: Repo)
    :ok = AuthorizeRequests.delete_for_user(user_id, repo: Repo)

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

    billing_account_ids =
      personal_workspaces
      |> Enum.filter(&(&1.kind == "standard"))
      |> Enum.map(& &1.billing_owner_id)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    active_team_workspaces =
      Enum.filter(team_workspaces, &(&1.status not in ["suspended", "deleted"]))

    if workspace_ids != [] do
      # Keep the Workspace row as a scrubbed `deleted` shell while MiniAppCleanup
      # (`ON DELETE RESTRICT`) and async Salix retirement finish.
      from(w in Workspace, where: w.id in ^workspace_ids)
      |> Repo.update_all(
        set: [
          status: "deleted",
          name: nil,
          vm: nil,
          vm_recreate_generation: nil,
          wechat_connect_id: nil,
          wechat_pending_connect_id: nil,
          router_notification_state: %{},
          updated_at: now
        ]
      )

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
          where: a.user_id == ^user_id and a.status in ["active", "pending"],
          select: a.id
        )
      )

    if avatar_ids != [] do
      from(a in UserAvatar, where: a.id in ^avatar_ids)
      |> Repo.update_all(
        set: [
          status: "cleanup",
          upload_token: nil,
          upload_deadline_at: nil,
          upload_session_url: nil,
          updated_at: now
        ]
      )
    end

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

    linear_connection_ids =
      if workspace_ids != [] do
        Repo.all(
          from(i in "comma_linear_installations",
            where: i.workspace_id in ^workspace_ids and not is_nil(i.connection_id),
            select: i.connection_id
          )
        )
        |> Enum.uniq()
      else
        []
      end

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

    # Delete personal memberships (keeping team memberships with status "removed").
    if workspace_ids != [] do
      from(m in WorkspaceMembership,
        where: m.user_id == ^user_id and m.workspace_id in ^workspace_ids
      )
      |> Repo.delete_all()
    end

    # Delete Auth Sessions in two passes: paired child sessions first
    # (`parent_session_id` is a non-deferrable self-FK `ON DELETE RESTRICT`),
    # then remaining sessions. Cascades `comma_notification_targets` and
    # `comma_live_status_targets`, and removes `login_identity_id` references
    # before deleting `comma_user_identities`.
    from(s in "comma_auth_sessions",
      where: s.user_id == ^user_id and not is_nil(s.parent_session_id)
    )
    |> Repo.delete_all()

    from(s in "comma_auth_sessions", where: s.user_id == ^user_id)
    |> Repo.delete_all()

    for {table, column} <- @owned_rows do
      from(r in table, where: field(r, ^column) == ^user_id) |> Repo.delete_all()
    end

    scrub_admin_audit_email!(user_id, old_email, now)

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

    # Clear the unmapped legacy JSONB `profile` column as well.
    from(u in "comma_users", where: u.id == ^user_id)
    |> Repo.update_all(set: [profile: %{}])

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
          "collaboration_groups" => collaboration_groups,
          "linear_connection_ids" => linear_connection_ids
        }
      },
      Comma.Workers.AccountDeletion.new(%{"operation_id" => operation_id})
    )
    |> Repo.transaction()
    |> case do
      {:ok, _changes} ->
        %{
          operation_id: operation_id,
          avatar_ids: avatar_ids,
          guest_collaborator_ids: guest_collaborator_ids,
          notices: notices,
          revoked_oauth_tokens: revoked_oauth_tokens,
          station_revocations: station_revocations,
          billing_account_ids: billing_account_ids
        }

      {:error, _step, reason, _changes} ->
        Repo.rollback(reason)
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
    # Preserve company-domain (`source_kind == "team_binding"`) swarm task requests.
    from(r in Comma.SwarmTaskRequests.Request,
      where: r.requester_user_id == ^user_id and r.source_kind == "personal_link"
    )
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
      where:
        (s.created_by == ^user_id or s.workspace_id in ^personal_workspace_ids) and
          s.workspace_id not in subquery(team_ws_subquery)
    )
    |> Repo.delete_all()

    from(s in "comma_document_shares",
      where:
        (s.created_by == ^user_id or s.workspace_id in ^personal_workspace_ids) and
          s.workspace_id not in subquery(team_ws_subquery)
    )
    |> Repo.delete_all()

    from(a in "comma_plugin_install_attempts",
      where:
        (a.initiator_user_id == ^user_id or a.workspace_id in ^personal_workspace_ids) and
          a.workspace_id not in subquery(team_ws_subquery)
    )
    |> Repo.delete_all()

    from(o in "comma_device_setup_offers",
      where:
        (o.reporter_user_id == ^user_id or o.workspace_id in ^personal_workspace_ids) and
          o.workspace_id not in subquery(team_ws_subquery)
    )
    |> Repo.delete_all()

    legacy_session_ids =
      Repo.all(
        from(s in "comma_sessions",
          where: s.user_id == ^user_id or s.workspace_id in ^personal_workspace_ids,
          select: s.id
        )
      )

    if legacy_session_ids != [] do
      from(b in "comma_session_budget_consumptions", where: b.session_id in ^legacy_session_ids)
      |> Repo.delete_all()

      from(s in "comma_sessions", where: s.id in ^legacy_session_ids)
      |> Repo.delete_all()
    end

    from(s in "comma_router_thread_states",
      where: s.user_id == ^user_id or s.workspace_id in ^personal_workspace_ids
    )
    |> Repo.delete_all()

    if personal_workspace_ids != [] do
      for table <- [
            "comma_live_statuses",
            "comma_router_notification_messages",
            "comma_stations",
            "comma_station_revocations",
            "comma_plugin_installations",
            "comma_linear_agent_sessions",
            "comma_linear_installations",
            "comma_workspace_conversation_items",
            "comma_salix_conversation_projections",
            "comma_conversation_adoption_attempts",
            "comma_conversation_adoption_suppressions",
            "comma_conversation_bindings"
          ] do
        from(r in table, where: r.workspace_id in ^personal_workspace_ids) |> Repo.delete_all()
      end
    end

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

  # Scrubs raw email PII from Admin audit records whose target_id,
  # idempotency_key, or reason captured the user's pre-deletion email (e.g.
  # `create_user` or operator notes), replacing it with the opaque `user_id`
  # while preserving audit integrity and table constraints.
  defp scrub_admin_audit_email!(user_id, old_email, now)
       when is_binary(old_email) and old_email != "" do
    normalized = String.downcase(old_email)
    email_re = Regex.compile!(Regex.escape(normalized), "i")

    from(e in Comma.Admin.AuditEvent,
      where: e.target_type == "user" and e.target_id == ^normalized
    )
    |> Repo.update_all(set: [target_id: user_id, updated_at: now])

    Repo.all(
      from(e in Comma.Admin.AuditEvent,
        where: e.target_type == "user" and e.target_id == ^user_id,
        select: {e.id, e.actor_key, e.action, e.idempotency_key, e.reason}
      )
    )
    |> Enum.each(fn {event_id, actor_key, action, key, reason} ->
      updates =
        []
        |> maybe_scrub_audit_key(event_id, actor_key, action, key, normalized, email_re, user_id)
        |> maybe_scrub_audit_reason(reason, normalized, email_re, user_id)

      if updates != [] do
        from(e in Comma.Admin.AuditEvent, where: e.id == ^event_id)
        |> Repo.update_all(set: [{:updated_at, now} | updates])
      end
    end)
  end

  defp scrub_admin_audit_email!(_user_id, _old_email, _now), do: :ok

  defp maybe_scrub_audit_key(updates, event_id, actor_key, action, key, normalized, email_re, uid)
       when is_binary(key) do
    if String.contains?(String.downcase(key), normalized) do
      scrubbed = Regex.replace(email_re, key, uid) |> String.slice(0, 200)

      conflict? =
        Repo.exists?(
          from(e in Comma.Admin.AuditEvent,
            where:
              e.id != ^event_id and e.actor_key == ^actor_key and e.action == ^action and
                e.idempotency_key == ^scrubbed
          )
        )

      if conflict?, do: updates, else: [{:idempotency_key, scrubbed} | updates]
    else
      updates
    end
  end

  defp maybe_scrub_audit_key(updates, _, _, _, _, _, _, _), do: updates

  defp maybe_scrub_audit_reason(updates, reason, normalized, email_re, uid)
       when is_binary(reason) do
    if String.contains?(String.downcase(reason), normalized) do
      scrubbed = Regex.replace(email_re, reason, uid) |> String.slice(0, 500)
      [{:reason, scrubbed} | updates]
    else
      updates
    end
  end

  defp maybe_scrub_audit_reason(updates, _, _, _, _), do: updates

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
