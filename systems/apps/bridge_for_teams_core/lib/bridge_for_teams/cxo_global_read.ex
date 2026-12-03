defmodule BridgeForTeams.CxoGlobalRead do
  @moduledoc """
  An Organization's CXO global read: while it is on, the Organization's
  `"cxo"` Agent Swarm may read the org's other work, without the 64-Group
  `search_group_ids` bound. This module is its authority and keeps the Salix
  side in step; the readers (Task index, IM mirror) come later.

  ## The switch

  `organizations.cxo_global_read_enabled_at` is nil while it is off and the
  time it was turned on while it is on. Only an active owner of the active
  Organization turns it on or off (`set_enabled/3`, under the organization row
  lock, audited `org.cxo_global_read.updated`). Turning it on while it is on
  keeps the time; turning it off clears it; turning it on again writes the
  time of that turn, never the earlier one. Nothing before that time becomes
  readable (no retroactive reading).

  ## What Salix holds

    * `cxo_global_read` on the org's active `"cxo"` Group, `true` while the
      switch is on (`Salix.Control.Groups.set_cxo_global_read/3`; no Group
      create or update can set it). An archived `"cxo"` Group gets `false`.
    * The target projection (`SalixStore.CxoReadTargets`): one row per Group
      the `"cxo"` Group may read, with `visible_from = max(enabled_at,
      joined_at)`. Only two kinds of Group are targets:
        * `"standard_swarm"`: each `"standard"` Project of the org that is not
          archived; `joined_at` is its `created_at`.
        * `"team_workspace"`: the Team Workspace of each `active` Team binding
          (`OrgMemberCommaBinding`) of a current member, when Comma answers that
          the Workspace is `kind: "team"`, `active`, of this org and in its
          tenant (`Ports.CommaTeamWorkspace.cxo_read_workspace_groups/3`);
          `joined_at` is the binding's `activated_at` (`created_at` for a
          binding made active before that column).
      A `"privacy"` or `"cxo"` Project, an archived Project, a personal
      Workspace, a binding that is not `active`, and a Collaborative Task's
      hidden Group are never targets. Salix refuses again any Group that is
      hidden or of the `"cxo"` or `"privacy"` kind.
    * While the switch is off: every `"cxo"` Group of the org has `false` and
      the tenant has no target row.

  ## Sync

  A write that changes the answer enqueues a `"sync_cxo_global_read"` outbox
  row for the Organization in its own transaction: turning the switch on or
  off (`enqueue/1`), and, while the switch is on (`enqueue_if_on/1`),
  creating or archiving a `"standard"` or `"cxo"` Project and a Team binding
  that becomes `active`, stops being `active` or changes Workspace while
  `active`. Such a write reads the switch while it holds a lock that turning
  the switch on (organization row) or the sync's binding read (`FOR SHARE`)
  waits for, so a switch turned on meanwhile still sees the write. `BridgeForTeams.Salix.Reconciler` applies it with
  `sync/1`, which reads the Organization, its Projects and bindings when it
  runs and sends the whole answer, built from nothing: a row that runs late,
  twice or out of order writes the current answer. After the write it reads
  them again; if they changed while it ran, the row is retried, so the last
  write comes from the latest state. It is retried, with the backoff of the
  inbound principal sync (5 s, doubling up to 5 min), while Comma or Salix
  cannot be read, a target or `"cxo"` Group does not exist yet, or a Team
  Workspace is still being made. An Organization keeps at most two pending
  rows.
  """

  require Logger

  import Ecto.Query

  alias BridgeForTeams.{Observability, OrgCommaAccounts, Outbox, Repo}
  alias BridgeForTeams.Ports.CommaTeamWorkspace
  alias BridgeForTeams.Salix.Client

  alias BridgeForTeams.Schema.{
    Organization,
    OrgMemberCommaBinding,
    OrgMembership,
    Project,
    ReconcileOutbox,
    User
  }

  @op "sync_cxo_global_read"
  @aggregate "organization"

  @type status :: %{enabled: boolean(), effective_at: DateTime.t() | nil}

  @doc "The outbox op `sync/1` applies."
  @spec op() :: String.t()
  def op, do: @op

  @doc "The Organization's switch: whether it is on, and since when."
  @spec status(Organization.t()) :: status()
  def status(%Organization{cxo_global_read_enabled_at: enabled_at}),
    do: %{enabled: not is_nil(enabled_at), effective_at: enabled_at}

  @doc """
  Turns the switch on or off as `opts[:actor_user_id]`. Under the organization
  row lock the actor must be an active user who is an `owner` of the active
  Organization, else `{:error, :forbidden}` and nothing changes. A change
  enqueues a sync in the same transaction and is audited with the values
  before and after.
  """
  @spec set_enabled(Organization.t(), boolean(), keyword()) ::
          {:ok, status()} | {:error, :forbidden | :org_not_found | term()}
  def set_enabled(%Organization{} = org, enabled, opts) when is_boolean(enabled) do
    actor_user_id = Keyword.get(opts, :actor_user_id)

    Repo.transaction(fn ->
      with :ok <- OrgCommaAccounts.lock_org(org.id),
           :ok <- owner(org.id, actor_user_id),
           %Organization{} = current <- Repo.get(Organization, org.id),
           before = status(current),
           {:ok, updated} <- write_switch(current, enabled),
           after_status = status(updated),
           :ok <- if(after_status == before, do: :ok, else: enqueue(org.id)),
           {:ok, _audit} <- audit(org, actor_user_id, before, after_status, opts) do
        after_status
      else
        nil -> Repo.rollback(:org_not_found)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  def set_enabled(%Organization{}, _enabled, _opts), do: {:error, :invalid_policy}

  # On while on keeps its time; on from off takes the time of this turn.
  defp write_switch(%Organization{cxo_global_read_enabled_at: nil} = org, true),
    do: update_switch(org, SystemsClock.timestamp(:utc_datetime_usec))

  defp write_switch(%Organization{} = org, true), do: {:ok, org}
  defp write_switch(%Organization{cxo_global_read_enabled_at: nil} = org, false), do: {:ok, org}
  defp write_switch(%Organization{} = org, false), do: update_switch(org, nil)

  defp update_switch(org, enabled_at),
    do: org |> Organization.cxo_global_read_changeset(enabled_at) |> Repo.update()

  defp owner(org_id, user_id) when is_binary(user_id) do
    from(m in OrgMembership,
      join: o in Organization,
      on: o.id == m.org_id,
      join: u in User,
      on: u.id == m.user_id,
      where:
        m.org_id == ^org_id and m.user_id == ^user_id and m.role == "owner" and
          o.status == "active" and u.status == "active",
      select: true
    )
    |> Repo.exists?()
    |> if(do: :ok, else: {:error, :forbidden})
  end

  defp owner(_org_id, _user_id), do: {:error, :forbidden}

  defp audit(org, actor_user_id, before, after_status, opts) do
    Observability.record_audit(%{
      org_id: org.id,
      actor_type: "user",
      actor_user_id: actor_user_id,
      actor_label: Keyword.get(opts, :actor_label),
      action: "org.cxo_global_read.updated",
      resource_type: "organization",
      resource_id: org.id,
      resource_label: org.name,
      result: "ok",
      request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
      metadata: %{"before" => public(before), "after" => public(after_status)}
    })
  end

  @doc "The switch as the dashboard API shows it."
  @spec public(status()) :: map()
  def public(%{enabled: enabled, effective_at: effective_at}),
    do: %{
      "enabled" => enabled,
      "effective_at" => effective_at && DateTime.to_iso8601(effective_at)
    }

  # ---- Enqueue ----

  @doc """
  Enqueues one sync of the Organization. Call it inside the transaction of the
  write that changes the answer. An Organization that already has two pending
  rows gets no third; instead the newer one is made due now (its retry count
  and backoff reset) and its payload `"gen"` advances, so a run of it that is
  under way does not settle and runs again after this write
  (`BridgeForTeams.Salix.Reconciler` compares `"gen"` when it settles a row).
  """
  @spec enqueue(Ecto.UUID.t()) :: :ok | {:error, term()}
  def enqueue(org_id) when is_binary(org_id) do
    pending =
      from(r in pending_rows(org_id), select: count(r.id))
      |> Repo.one()

    if pending >= 2 and due_now(org_id) == :ok do
      :ok
    else
      case Outbox.enqueue(@aggregate, org_id, @op, %{"org_id" => org_id}) do
        {:ok, _row} -> :ok
        {:error, _reason} = error -> error
      end
    end
  end

  @doc """
  `enqueue/1` while the Organization's switch is on, nothing while it is off:
  for a write that changes only the targets (a Project created or archived, a
  Team binding). Call it while the transaction holds a lock that a concurrent
  `set_enabled/3` or sync waits for: the organization row lock (Projects) or
  the binding row lock (`after_binding_change/1`; the sync reads the
  bindings `FOR SHARE`). Then a switch turned on after this read sees this
  write in its own sync.
  """
  @spec enqueue_if_on(Ecto.UUID.t()) :: :ok | {:error, term()}
  def enqueue_if_on(org_id) when is_binary(org_id) do
    enabled_at =
      from(o in Organization, where: o.id == ^org_id, select: o.cxo_global_read_enabled_at)
      |> Repo.one()

    if is_nil(enabled_at), do: :ok, else: enqueue(org_id)
  end

  defp pending_rows(org_id) do
    from(r in ReconcileOutbox,
      where:
        r.status == "pending" and r.op == @op and r.aggregate == @aggregate and
          r.aggregate_id == ^org_id
    )
  end

  # `:none` when no pending row could be taken (both are being settled right
  # now): the caller enqueues a new one.
  defp due_now(org_id) do
    row =
      from(r in pending_rows(org_id),
        order_by: [desc: r.created_at, desc: r.id],
        limit: 1,
        lock: "FOR UPDATE SKIP LOCKED"
      )
      |> Repo.one()

    case row do
      %ReconcileOutbox{} ->
        payload = row.payload || %{}
        gen = payload |> Map.get("gen", 0) |> then(&if(is_integer(&1), do: &1, else: 0))

        row
        |> ReconcileOutbox.changeset(%{
          attempts: 0,
          payload: payload |> Map.delete("last_tried_at_ms") |> Map.put("gen", gen + 1)
        })
        |> Repo.update()
        |> case do
          {:ok, _row} -> :ok
          {:error, _reason} = error -> error
        end

      nil ->
        :none
    end
  end

  @doc """
  `prepare_changes` hook of `OrgMemberCommaBinding.changeset/2`: a binding
  that becomes `active`, stops being `active`, or changes its Workspace or
  activation while `active` enqueues a sync of its Organization in the same
  transaction while the switch is on. An existing binding's row is locked
  first, so a sync that runs meanwhile waits for this write.
  """
  @spec after_binding_change(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def after_binding_change(%Ecto.Changeset{} = changeset) do
    was_active = changeset.data.status == "active"
    active = Ecto.Changeset.get_field(changeset, :status) == "active"

    changed =
      Enum.any?(
        [:status, :team_workspace_id, :activated_at],
        &Ecto.Changeset.changed?(changeset, &1)
      )

    if (was_active or active) and changed do
      org_id = Ecto.Changeset.get_field(changeset, :org_id)

      result =
        case changeset.data.id do
          # A new binding is not visible to a running sync at all: always sync.
          nil ->
            enqueue(org_id)

          id ->
            from(b in OrgMemberCommaBinding, where: b.id == ^id, lock: "FOR UPDATE", select: b.id)
            |> changeset.repo.all()

            enqueue_if_on(org_id)
        end

      case result do
        :ok -> changeset
        {:error, reason} -> changeset.repo.rollback(reason)
      end
    else
      changeset
    end
  end

  # ---- Sync ----

  @doc """
  Builds the Organization's answer from the current state and writes it to
  Salix. `{:ok, _}` when written or when there is nothing to sync (the
  Organization is gone or has no tenant); `{:error, {:transient, reason}}` to
  be retried; `{:error, reason}` for a request Salix refuses for good.
  """
  @spec sync(term()) :: {:ok, term()} | {:error, term()}
  def sync(org_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(org_id),
         %{tenant_id: tenant_id} = inputs when is_binary(tenant_id) <- inputs(uuid) do
      run(uuid, tenant_id, inputs)
    else
      _ -> {:ok, :nothing_to_sync}
    end
  end

  defp run(org_id, tenant_id, inputs) do
    with {:ok, request, provisioning} <- request(org_id, tenant_id, inputs),
         {:ok, result} <- write(tenant_id, request) do
      missing = result["missing"] || []

      if (result["rejected"] || []) != [],
        do:
          Logger.warning("bft_cxo_global_read_targets_refused", count: length(result["rejected"]))

      cond do
        # A write that landed while this run read: run again from it.
        inputs(org_id) != inputs -> {:error, {:transient, :inputs_changed}}
        missing != [] -> {:error, {:transient, {:groups_missing, length(missing)}}}
        provisioning != [] -> {:error, {:transient, :workspaces_provisioning}}
        true -> {:ok, if(request["enabled"], do: :synced, else: :cleared)}
      end
    end
  end

  # The state a run builds from. While the switch is off, only the `"cxo"`
  # Groups matter.
  defp inputs(org_id) do
    case Repo.get(Organization, org_id) do
      %Organization{salix_tenant_id: tenant_id} = org when is_binary(tenant_id) ->
        enabled_at = org.cxo_global_read_enabled_at

        base = %{tenant_id: tenant_id, enabled_at: enabled_at, cxo: cxo_groups(org_id)}

        if enabled_at,
          do: Map.merge(base, %{swarms: swarms(org_id), bindings: bindings(org_id)}),
          else: base

      _ ->
        nil
    end
  end

  defp cxo_groups(org_id) do
    from(p in Project,
      where: p.org_id == ^org_id and p.kind == "cxo" and not is_nil(p.salix_group_id),
      order_by: [asc: p.salix_group_id],
      select: {p.salix_group_id, is_nil(p.archived_at)}
    )
    |> Repo.all()
  end

  defp swarms(org_id) do
    from(p in Project,
      where:
        p.org_id == ^org_id and p.kind == "standard" and is_nil(p.archived_at) and
          not is_nil(p.salix_group_id),
      order_by: [asc: p.salix_group_id],
      select: {p.salix_group_id, p.created_at}
    )
    |> Repo.all()
  end

  # Active bindings of current members only: a former member's leftover
  # binding shows nothing.
  defp bindings(org_id) do
    # Wait for any binding write of the org under way (it holds its row
    # lock while it decides whether to enqueue), so this read sees it.
    {:ok, rows} =
      Repo.transaction(fn ->
        from(b in OrgMemberCommaBinding,
          where: b.org_id == ^org_id,
          lock: "FOR SHARE",
          select: b.id
        )
        |> Repo.all()

        from(b in OrgMemberCommaBinding,
          join: m in OrgMembership,
          on: m.org_id == b.org_id and m.user_id == b.user_id,
          where: b.org_id == ^org_id and b.status == "active" and not is_nil(b.team_workspace_id),
          order_by: [asc: b.team_workspace_id],
          select: {b.team_workspace_id, b.activated_at, b.created_at}
        )
        |> Repo.all()
      end)

    Enum.map(rows, fn {workspace_id, activated_at, created_at} ->
      {workspace_id, activated_at || created_at}
    end)
  end

  defp request(_org_id, _tenant_id, %{enabled_at: nil, cxo: cxo}) do
    {:ok,
     %{
       "enabled" => false,
       "cxo_groups" => Enum.map(cxo, fn {group_id, _active} -> cxo_group(group_id, false) end),
       "targets" => []
     }, []}
  end

  defp request(org_id, tenant_id, %{enabled_at: enabled_at} = inputs) do
    with {:ok, workspaces, provisioning} <- workspaces(org_id, tenant_id, inputs.bindings) do
      swarm_targets =
        for {group_id, created_at} <- inputs.swarms,
            do: target(group_id, "standard_swarm", enabled_at, created_at)

      workspace_targets =
        for {workspace_id, activated_at} <- inputs.bindings,
            group_id <- List.wrap(workspaces[workspace_id]),
            is_binary(group_id),
            do: target(group_id, "team_workspace", enabled_at, activated_at)

      {:ok,
       %{
         "enabled" => true,
         "cxo_groups" =>
           Enum.map(inputs.cxo, fn {group_id, active} -> cxo_group(group_id, active) end),
         "targets" => swarm_targets ++ workspace_targets
       }, provisioning}
    end
  end

  defp cxo_group(group_id, enabled), do: %{"group_id" => group_id, "enabled" => enabled}

  # Never earlier than the switch: what came before it stays unreadable.
  defp target(group_id, kind, enabled_at, joined_at),
    do: %{
      "group_id" => group_id,
      "target_kind" => kind,
      "visible_from" => latest(enabled_at, joined_at)
    }

  defp latest(enabled_at, nil), do: enabled_at

  defp latest(enabled_at, joined_at),
    do: if(DateTime.compare(joined_at, enabled_at) == :gt, do: joined_at, else: enabled_at)

  defp workspaces(_org_id, _tenant_id, []), do: {:ok, %{}, []}

  defp workspaces(org_id, tenant_id, bindings) do
    adapter = CommaTeamWorkspace.impl()
    ids = Enum.map(bindings, &elem(&1, 0))

    result =
      if Code.ensure_loaded?(adapter) and
           function_exported?(adapter, :cxo_read_workspace_groups, 3),
         do: adapter.cxo_read_workspace_groups(org_id, tenant_id, ids),
         else: {:error, :unsupported}

    case result do
      {:ok, %{"active" => active, "provisioning" => provisioning}}
      when is_map(active) and is_list(provisioning) ->
        {:ok, active, provisioning}

      {:ok, _malformed} ->
        {:error, {:transient, :comma_answer_malformed}}

      {:error, reason} ->
        {:error, {:transient, reason}}
    end
  end

  defp write(tenant_id, request) do
    case Client.call_optional(:apply_cxo_global_read, [tenant_id, request]) do
      {:ok, %{} = result} -> {:ok, result}
      {:error, {:bad_request, _message} = reason} -> {:error, reason}
      {:error, reason} -> {:error, {:transient, reason}}
      other -> {:error, {:transient, {:unexpected, other}}}
    end
  end
end
