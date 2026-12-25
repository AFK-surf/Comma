defmodule BridgeForTeams.Salix.Reconciler do
  @moduledoc """
  Drains `reconcile_outbox` to the Salix S3 control-plane (design §4.2). At-
  least-once, idempotent (salix control writes are create-once / CAS upserts).
  Reads rows `FOR UPDATE SKIP LOCKED`; applies each via `BridgeForTeams.Salix.Client`.
  Optionally gated by a `SalixStore.Lease` for single-drainer.

  A GenServer in the supervision tree; `drain_once/1` is the deterministic unit
  used by tests (the periodic loop calls it).

  ## Outbox ops

  `op` (a string) selects the erpc the row applies. Recognized ops and their
  `payload` shape (JSONB, so string keys after a round-trip — both atom and
  string keys are accepted):

    * `"create_tenant"`        — `%{"attrs" => map}`            → `create_tenant/1`
    * `"ensure_tenant_config"` — `%{"org_id" => org_id}` → current BFT tenant config ensure
    * `"create_group"`         — `%{"attrs" => map}`            → `create_group/1`
    * `"delete_group_im_connects"` — tenant/group-scoped route retirement after archival
    * `"update_group"`         — `%{"group_id" =>, "tenant_id" =>, "attrs" =>}` → `update_group/3`
    * `"update_agent"`         — `%{"agent_id" =>, "tenant_id" =>, "attrs" =>}` → `update_agent/3`
    * `"team_workspace_projection"` — `%{"scope" => "org" | "member", "org_id" =>, "bft_user_id" =>}`
      → `BridgeForTeams.TeamWorkspaceProjection.perform/1` (sends the current snapshot)
    * `"send_binding_invite"`  — Team Workspace invitation email → `BridgeForTeams.TeamWorkspaceInvites.deliver/1`
    * `"sync_inbound_principals"` — `%{"project_id" =>}` → `BridgeForTeams.InboundPrincipals.sync/1`
      (builds the Group's `lead_principals`, and a `"cxo"` Group's
      `inbound_whitelist`, from the memberships as they are when it runs).
      A retried row waits 5 s, doubling up to 5 min, before it runs again.
    * `"sync_cxo_global_read"` — `%{"org_id" =>}` → `BridgeForTeams.CxoGlobalRead.sync/1`
      (the `"cxo"` Groups' `cxo_global_read` flags and the tenant's target
      projection, from the Organization as it is when it runs), with the same
      backoff.
    * `"cross_swarm_ask_progress"` — `%{"ask_id" =>}` → `BridgeForTeams.CrossSwarmAsks.progress/1`
      (creates the target Swarm's Task, asks its leads once, or tells the
      source Swarm's Router the outcome once, as the ask's state owes), with
      the same backoff. Each drain also expires the pending asks whose time
      ran out (`BridgeForTeams.CrossSwarmAsks.expire_due/0`).
    * `"bootstrap_operator"` — retired; skipped (`{:ok, :skipped}`) so any row
      written by an earlier node during a rolling upgrade does not fail.
    * `"deliver_dreaming_skill"` — `%{"proposal_id" =>}` →
      `BridgeForTeams.DreamingSkillProposals.deliver_from_outbox/1` (each
      target of an approved proposal, then its cards), with the same backoff
      while a failed target has tries left.

  A Group's `search_group_ids` is sent as Postgres holds it when the row is
  applied (`BridgeForTeams.Departments.effective_search_group_ids_for_group/1`),
  not as the row's payload recorded it, so rows that run late, retry or run out
  of order still leave Salix with the current list. A search-list-only
  `update_group` that finds no Group while that Group's `create_group` row is
  still pending waits for it (transient), since the create carries the list.

  ## Outcome handling

    * `{:ok, _}`                       → row `done`, `processed_at` stamped.
    * transient `{:error, reason}` → row stays `pending`, `attempts` bumped,
      `last_error` recorded — retried next drain.
    * any other `{:error, _}` or unknown op → row `failed`, `attempts` bumped.
  """
  use SystemsRuntime.Server

  require Logger

  import Ecto.Query

  alias BridgeForTeams.{Departments, Observability, Repo, Telemetry}
  alias BridgeForTeams.Salix.{Client, TenantConfig}
  alias BridgeForTeams.Schema.{Agent, Organization, Project, ReconcileOutbox}

  @default_limit 50
  @defer_warn_attempts 5
  # Errors that mean "salix briefly unreachable" — keep the row pending.
  @transient [:unavailable, :timeout]
  # Ops whose retries wait 5 s, doubling up to 5 min.
  @backoff_ops [
    "sync_inbound_principals",
    "sync_cxo_global_read",
    "cross_swarm_ask_progress",
    "deliver_dreaming_skill",
    # Retired op (applied as `{:ok, :skipped}` during rolling upgrades).
    "bootstrap_operator"
  ]

  @doc "Start the reconcile worker."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Enqueue a reconcile op (called inside the domain mutation's transaction)."
  @spec enqueue(String.t(), String.t(), String.t(), map()) ::
          {:ok, ReconcileOutbox.t()} | {:error, term()}
  def enqueue(aggregate, aggregate_id, op, payload) do
    %ReconcileOutbox{}
    |> ReconcileOutbox.changeset(%{
      aggregate: aggregate,
      aggregate_id: aggregate_id,
      op: op,
      payload: payload,
      status: "pending"
    })
    |> Repo.insert()
  end

  @doc """
  Drain up to `limit` pending outbox rows once. Returns the count of rows whose
  status was advanced (done or failed). Transiently-deferred rows are not
  counted.

  Each candidate row is read outside a transaction, applied via its idempotent
  downstream RPC outside any DB lock, and then settled (`done`, `failed`, or
  deferred `pending`) inside a short `FOR UPDATE SKIP LOCKED` CAS transaction
  conditioned on `(id, status, attempts)`. Options:

    * `:limit` — max rows per drain (default #{@default_limit}).
  """
  @spec drain_once(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def drain_once(opts \\ []) do
    limit = Keyword.get(opts, :limit, @default_limit)
    drain_ids(fn -> select_pending_ids(limit) end)
  end

  @doc """
  Apply the pending outbox rows of one aggregate now, for a read that needs
  their effect (a new project's Salix group). Waits for any in-flight drainer
  holding those rows via a short `FOR UPDATE` barrier transaction (with no RPC
  inside), then applies each remaining pending row via the same off-transaction
  idempotent RPC + short `FOR UPDATE SKIP LOCKED` CAS settlement path as
  `drain_once/1`. Returns the count of rows this call advanced.
  """
  @spec settle_aggregate(String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def settle_aggregate(aggregate, aggregate_id) do
    now_ms = SystemsClock.system_time(:millisecond)

    drain_ids(fn ->
      {:ok, ids} =
        Repo.transaction(fn ->
          from(r in ReconcileOutbox,
            where:
              r.status == "pending" and r.aggregate == ^aggregate and
                r.aggregate_id == ^aggregate_id and
                fragment("COALESCE((?->>'not_before_ms')::bigint, 0) <= ?", r.payload, ^now_ms),
            order_by: [asc: r.created_at],
            lock: "FOR UPDATE",
            select: r.id
          )
          |> Repo.all()
        end)

      ids
    end)
  end

  defp drain_ids(select_ids) do
    started = SystemsClock.monotonic_time()

    try do
      candidate_ids = select_ids.()

      count =
        Enum.reduce(candidate_ids, 0, fn row_id, acc ->
          acc + process_row_by_id(row_id)
        end)

      Telemetry.emit_operation(:reconcile, "ok", SystemsClock.monotonic_time() - started)
      {:ok, count}
    rescue
      e ->
        Telemetry.emit_operation(:reconcile, "error", SystemsClock.monotonic_time() - started)
        Logger.error("bridge_for_teams.salix_reconcile.failed", error_class: "internal")
        {:error, {:exception, e}}
    end
  end

  # ---- GenServer ----------------------------------------------------------

  @impl true
  def init(opts) do
    cfg = SystemsRuntime.get_env(:bridge_for_teams_core, __MODULE__, [])

    state = %{
      interval: opts[:interval_ms] || cfg[:interval_ms] || 5_000,
      limit: opts[:limit] || cfg[:limit] || @default_limit,
      enabled: Keyword.get(opts, :enabled, Keyword.get(cfg, :enabled, true))
    }

    if state.enabled, do: schedule(state.interval)
    {:ok, state}
  end

  @impl true
  def handle_info(:drain, state) do
    _ = drain_once(limit: state.limit)
    expire_cross_swarm_asks()
    schedule(state.interval)
    {:noreply, state}
  end

  # Pending cross-Swarm asks whose time ran out (`CrossSwarmAsks.expire_due/0`),
  # a bounded batch per drain. A failure waits for the next drain.
  defp expire_cross_swarm_asks do
    _ = BridgeForTeams.CrossSwarmAsks.expire_due()
    :ok
  rescue
    exception ->
      Logger.warning("cross swarm ask expiry failed", reason: Exception.message(exception))
      :ok
  end

  defp schedule(interval),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :drain, interval)

  # ---- Draining -----------------------------------------------------------

  # Single unified fair round-robin queue across fresh and retrying rows for all
  # `limit >= 1` (including `limit: 1`): fresh rows use their `created_at` epoch
  # ms and deferred rows move to the back via `payload["last_tried_at_ms"]`.
  # For per-member FIFO `"update_member_credit_cap"` rows, only the head-of-line
  # pending row per `aggregate_id` is selectable so queued rows behind a failing
  # head never occupy a `limit: 1` slot or run out of order.
  defp select_pending_ids(limit) when is_integer(limit) and limit > 0 do
    now_ms = SystemsClock.system_time(:millisecond)

    from(r in ReconcileOutbox,
      where: r.status == "pending",
      where: fragment("COALESCE((?->>'not_before_ms')::bigint, 0) <= ?", r.payload, ^now_ms),
      # A retried `@backoff_ops` row waits 5 s, doubling to at most 5 min, so a
      # directory or Salix write that keeps failing does not hold the drainer.
      where:
        r.op not in ^@backoff_ops or r.attempts == 0 or
          fragment(
            "COALESCE((?->>'last_tried_at_ms')::bigint, 0) + LEAST(5000 * power(2, LEAST(?, 8) - 1), 300000) <= ?",
            r.payload,
            r.attempts,
            ^now_ms
          ),
      where:
        r.op != "update_member_credit_cap" or
          fragment(
            "NOT EXISTS (SELECT 1 FROM reconcile_outbox prev WHERE prev.status = 'pending' AND prev.aggregate = ? AND prev.aggregate_id = ? AND prev.op = 'update_member_credit_cap' AND COALESCE((prev.payload->>'billing_committed')::boolean, false) = false AND (COALESCE((prev.payload->>'seq')::bigint, 0) < COALESCE((?->>'seq')::bigint, 0) OR (COALESCE((prev.payload->>'seq')::bigint, 0) = COALESCE((?->>'seq')::bigint, 0) AND (prev.created_at < ? OR (prev.created_at = ? AND prev.id < ?)))))",
            r.aggregate,
            r.aggregate_id,
            r.payload,
            r.payload,
            r.created_at,
            r.created_at,
            r.id
          ),
      order_by: [
        asc:
          fragment(
            "COALESCE((?->>'last_tried_at_ms')::bigint, FLOOR(EXTRACT(EPOCH FROM ?) * 1000)::bigint)",
            r.payload,
            r.created_at
          ),
        asc: r.created_at,
        asc: r.id
      ],
      limit: ^limit,
      select: r.id
    )
    |> Repo.all()
  end

  defp select_pending_ids(_), do: []

  # Never hold a DB row lock / transaction across remote Salix/Comma RPCs:
  #   1. Read pending row outside transaction.
  #   2. For per-member FIFO `"update_member_credit_cap"` rows, delegate to
  #      `BridgeForTeams.TeamWorkspaceBindings.reconcile_credit_cap_head/1`,
  #      which runs strictly head-of-line under a per-member transaction-scoped
  #      advisory lock (`pg_advisory_xact_lock`) for local Postgres Billing +
  #      BFT audit atomicity.
  #   3. For all remote RPC ops, execute outside transaction, then CAS-update
  #      row state inside a short `FOR UPDATE SKIP LOCKED` transaction.
  defp process_row_by_id(row_id) do
    case Repo.get_by(ReconcileOutbox, id: row_id, status: "pending") do
      %ReconcileOutbox{id: id, op: "update_member_credit_cap", aggregate_id: binding_id} ->
        BridgeForTeams.TeamWorkspaceBindings.reconcile_credit_cap_head(binding_id, id)

      %ReconcileOutbox{} = row ->
        if not_yet_due?(row), do: 0, else: apply_row(row)

      nil ->
        0
    end
  end

  # A later write may have moved the row's `not_before_ms` since it was
  # selected: it waits for that time.
  defp not_yet_due?(%ReconcileOutbox{payload: payload}) do
    case normalize(payload)["not_before_ms"] do
      not_before when is_integer(not_before) ->
        not_before > SystemsClock.system_time(:millisecond)

      _none ->
        false
    end
  end

  defp apply_row(%ReconcileOutbox{} = row) do
    outcome = apply_op(row.op, normalize(row.payload))
    gen = row_gen(row)

    # A row whose `attempts` or payload `"gen"` changed while it ran was
    # made due again by a later write (`CxoGlobalRead.enqueue/1`): it
    # stays pending and runs again.
    case Repo.transaction(fn ->
           case from(r in ReconcileOutbox,
                  where:
                    r.id == ^row.id and r.status == "pending" and
                      r.attempts == ^row.attempts and
                      fragment("COALESCE(?->>'gen', '0') = ?", r.payload, ^gen),
                  lock: "FOR UPDATE SKIP LOCKED"
                )
                |> Repo.one() do
             %ReconcileOutbox{} = locked -> settle_row_outcome(locked, outcome)
             nil -> 0
           end
         end) do
      {:ok, advanced} when is_integer(advanced) -> advanced
      _ -> 0
    end
  end

  defp row_gen(%ReconcileOutbox{payload: payload}),
    do: to_string(Map.get(normalize(payload), "gen", 0))

  defp settle_row_outcome(%ReconcileOutbox{} = row, outcome) do
    base = %{aggregate: row.aggregate, aggregate_id: row.aggregate_id, op: row.op}

    case outcome do
      {:ok, {:reschedule, delay_ms}} when is_integer(delay_ms) and delay_ms > 0 ->
        CommaLog.log("reconcile_applied", base)
        mark(row, "done", nil)
        enqueue_periodic_refresh(row, delay_ms)
        1

      {:ok, _} ->
        CommaLog.log("reconcile_applied", base)
        mark(row, "done", nil)
        1

      {:error, reason} ->
        if transient_reason?(row.op, reason) do
          retry_reason = transient_retry_reason(reason)
          CommaLog.log("reconcile_deferred", Map.put(base, :reason, retry_reason))
          defer(row, retry_reason)
          0
        else
          CommaLog.log("reconcile_failed", Map.put(base, :reason, reason))

          row
          |> mark("failed", inspect(reason))
          |> maybe_record_reconcile_failure(reason)

          1
        end

      :unknown_op ->
        CommaLog.log("reconcile_failed", Map.put(base, :reason, :unknown_op))

        row
        |> mark("failed", "unknown op #{inspect(row.op)}")
        |> maybe_record_reconcile_failure(:unknown_op)

        1
    end
  end

  defp transient_reason?(_op, {:transient, _reason}), do: true
  defp transient_reason?(_op, reason) when reason in @transient, do: true

  defp transient_reason?(_op, _reason), do: false

  defp transient_retry_reason({:transient, reason}), do: reason
  defp transient_retry_reason(reason), do: reason

  defp apply_op("create_tenant", payload) do
    Client.impl().create_tenant(fetch(payload, "attrs", %{}))
  end

  defp apply_op("ensure_tenant_config", payload) do
    case fetch(payload, "org_id") do
      org_id when is_binary(org_id) and org_id != "" ->
        TenantConfig.reconcile_ensure_org(org_id)

      _missing ->
        {:error, :missing_org_id}
    end
  end

  defp apply_op("create_group", payload) do
    attrs = fetch(payload, "attrs", %{})

    attrs =
      case Departments.effective_search_group_ids_for_group(attrs["group_id"]) do
        {:ok, []} -> Map.delete(attrs, "search_group_ids")
        {:ok, ids} -> Map.put(attrs, "search_group_ids", ids)
        :unknown -> attrs
      end

    Client.impl().create_group(attrs)
  end

  defp apply_op("delete_group_im_connects", payload) do
    case Client.impl().delete_group_im_connects(
           fetch(payload, "tenant_id"),
           fetch(payload, "group_id")
         ) do
      :ok ->
        {:ok, :deleted}

      {:error, reason}
      when reason in [:not_found, :invalid_connect_record, :connect_scan_limit_exceeded] ->
        {:error, reason}

      {:error, reason} ->
        {:error, {:transient, reason}}
    end
  end

  defp apply_op("retire_group_colab", payload) do
    case Client.call_optional(:retire_group_colab, [
           fetch(payload, "tenant_id"),
           fetch(payload, "group_id")
         ]) do
      :ok ->
        {:ok, :retired}

      {:ok, _} ->
        {:ok, :retired}

      {:error, :unsupported} ->
        {:error, {:transient, :unsupported}}

      {:error, reason} ->
        {:error, {:transient, reason}}
    end
  end

  defp apply_op("retire_group_asc", payload) do
    case Client.call_optional(:retire_group_asc, [
           fetch(payload, "tenant_id"),
           fetch(payload, "group_id")
         ]) do
      :ok ->
        {:ok, :retired}

      {:ok, _} ->
        {:ok, :retired}

      {:error, :unsupported} ->
        {:error, {:transient, :unsupported}}

      {:error, reason} ->
        {:error, {:transient, reason}}
    end
  end

  defp apply_op("update_group", payload) do
    update_group(
      fetch(payload, "group_id"),
      fetch(payload, "tenant_id"),
      fetch(payload, "attrs", %{})
    )
  end

  defp apply_op("create_owned_agent", payload) do
    attrs = fetch(payload, "attrs", %{})
    create_agent_with(attrs, fn attrs -> Client.impl().create_owned_agent(attrs) end)
  end

  defp apply_op("create_agent", payload) do
    create_agent(fetch(payload, "attrs", %{}))
  end

  # A row written before the Project's Cloud VM switch moved to its Group, and
  # the switch is gone since: there is nothing left to set.
  defp apply_op("apply_product_vm_default", _payload), do: {:ok, :cloud_vm_switch_retired}

  defp apply_op("update_agent", payload) do
    Client.impl().update_agent(
      fetch(payload, "agent_id"),
      fetch(payload, "tenant_id"),
      fetch(payload, "attrs", %{})
    )
  end

  defp apply_op("team_workspace_sync", payload) do
    BridgeForTeams.Workers.TeamWorkspaceSync.perform(payload)
  end

  defp apply_op("team_workspace_projection", payload) do
    BridgeForTeams.TeamWorkspaceProjection.perform(payload)
  end

  defp apply_op("send_binding_invite", payload) do
    BridgeForTeams.TeamWorkspaceInvites.deliver(payload)
  end

  defp apply_op("sync_inbound_principals", payload) do
    BridgeForTeams.InboundPrincipals.sync(fetch(payload, "project_id"))
  end

  defp apply_op("sync_cxo_global_read", payload) do
    BridgeForTeams.CxoGlobalRead.sync(fetch(payload, "org_id"))
  end

  defp apply_op("cross_swarm_ask_progress", payload) do
    BridgeForTeams.CrossSwarmAsks.progress(fetch(payload, "ask_id"))
  end

  defp apply_op("deliver_dreaming_skill", payload) do
    BridgeForTeams.DreamingSkillProposals.deliver_from_outbox(fetch(payload, "proposal_id"))
  end

  # Retired: skipped so rows written during a rolling upgrade do not fail.
  defp apply_op("bootstrap_operator", _payload), do: {:ok, :skipped}

  defp apply_op(_unknown, _payload), do: :unknown_op

  defp create_agent(attrs),
    do: create_agent_with(attrs, fn attrs -> Client.impl().create_agent(attrs) end)

  defp create_agent_with(attrs, create), do: create.(attrs)

  # The Group's Cloud VM switch is gone (docs/architecture/DOMAIN_CONCEPTS.md,
  # Group): a row of the release before that still carries it sends the rest.
  defp update_group(group_id, tenant_id, attrs) do
    case Map.delete(attrs, "cloud_vm_enabled") do
      stripped when map_size(stripped) == 0 and map_size(attrs) > 0 ->
        {:ok, :cloud_vm_switch_retired}

      stripped ->
        stripped = current_search_group_ids(group_id, stripped)

        case Client.impl().update_group(group_id, tenant_id, stripped) do
          {:error, :not_found} = not_found ->
            if Map.keys(stripped) == ["search_group_ids"] and group_create_pending?(group_id),
              do: {:error, {:transient, :group_create_pending}},
              else: not_found

          result ->
            result
        end
    end
  end

  defp current_search_group_ids(group_id, %{"search_group_ids" => _} = attrs) do
    case Departments.effective_search_group_ids_for_group(group_id) do
      {:ok, ids} -> Map.put(attrs, "search_group_ids", ids)
      :unknown -> attrs
    end
  end

  defp current_search_group_ids(_group_id, attrs), do: attrs

  defp group_create_pending?(group_id) when is_binary(group_id) do
    from(r in ReconcileOutbox,
      where:
        r.status == "pending" and r.op == "create_group" and
          fragment("?->'attrs'->>'group_id' = ?", r.payload, ^group_id)
    )
    |> Repo.exists?()
  end

  defp group_create_pending?(_group_id), do: false

  # ---- Row updates --------------------------------------------------------

  # `last_error` is a varchar(255) column and reasons are inspect/1 of arbitrary
  # terms (nested erpc errors easily exceed that). An oversized write aborts the
  # whole drain transaction (Postgres 22001), rolling back every row update and
  # wedging the queue at attempts=0 — clamp before writing.
  @last_error_limit 255

  defp clamp_error(nil), do: nil
  defp clamp_error(text) when is_binary(text), do: String.slice(text, 0, @last_error_limit)

  defp mark(row, status, last_error) do
    row
    |> ReconcileOutbox.changeset(%{
      status: status,
      attempts: row.attempts + 1,
      last_error: clamp_error(last_error),
      processed_at: SystemsClock.utc_now()
    })
    |> Repo.update()
  end

  defp enqueue_periodic_refresh(%ReconcileOutbox{} = row, delay_ms) do
    other_pending? =
      from(r in ReconcileOutbox,
        where:
          r.status == "pending" and r.op == ^row.op and r.aggregate == ^row.aggregate and
            r.aggregate_id == ^row.aggregate_id and r.id != ^row.id
      )
      |> Repo.exists?()

    unless other_pending? do
      base_payload =
        row.payload
        |> normalize()
        |> Map.drop(["last_tried_at_ms", "gen"])
        |> Map.put("not_before_ms", SystemsClock.system_time(:millisecond) + delay_ms)

      _ =
        BridgeForTeams.Outbox.enqueue(row.aggregate, row.aggregate_id, row.op, base_payload)
    end

    :ok
  end

  defp defer(row, reason) do
    next_attempts = row.attempts + 1

    if next_attempts >= @defer_warn_attempts do
      Logger.warning("bridge_for_teams.salix_reconcile.repeated_defer",
        op: row.op,
        attempts: next_attempts
      )
    end

    payload = normalize(row.payload)

    prev_ms =
      case Map.get(payload, "last_tried_at_ms") do
        v when is_integer(v) -> v
        _ -> 0
      end

    tried_at_ms = max(SystemsClock.system_time(:millisecond), prev_ms + 1)

    row
    |> ReconcileOutbox.changeset(%{
      status: "pending",
      attempts: next_attempts,
      payload: Map.put(payload, "last_tried_at_ms", tried_at_ms),
      last_error: clamp_error("transient: #{inspect(reason)}")
    })
    |> Repo.update()
  end

  defp maybe_record_reconcile_failure({:ok, %ReconcileOutbox{} = row}, reason) do
    case reconcile_scope(row) do
      nil ->
        :ok

      scope ->
        case Observability.create_event(reconcile_failure_event_attrs(row, reason, scope)) do
          {:ok, _event} ->
            :ok

          {:error, event_reason} ->
            Logger.warning(
              "reconcile_failure_observability_failed row_id=#{row.id} reason=#{inspect(event_reason)}"
            )

            :ok
        end
    end
  end

  defp maybe_record_reconcile_failure(_result, _reason), do: :ok

  defp reconcile_scope(%ReconcileOutbox{aggregate: "organization", aggregate_id: org_id})
       when is_binary(org_id) do
    with {:ok, org_id} <- cast_uuid(org_id),
         %Organization{} = org <- Repo.get(Organization, org_id) do
      %{
        org_id: org.id,
        project_id: nil,
        domain: "org",
        resource_type: "salix_tenant",
        resource_id: org.salix_tenant_id || org.id,
        resource_label: org.name
      }
    else
      _ -> nil
    end
  end

  defp reconcile_scope(%ReconcileOutbox{aggregate: "project", aggregate_id: project_id})
       when is_binary(project_id) do
    with {:ok, project_id} <- cast_uuid(project_id),
         %Project{} = project <- Repo.get(Project, project_id) do
      %{
        org_id: project.org_id,
        project_id: project.id,
        domain: "project",
        resource_type: "salix_group",
        resource_id: project.salix_group_id || project.id,
        resource_label: project.name
      }
    else
      _ -> nil
    end
  end

  defp reconcile_scope(%ReconcileOutbox{aggregate: "agent", aggregate_id: agent_id})
       when is_binary(agent_id) do
    with {:ok, agent_id} <- cast_uuid(agent_id),
         %Agent{} = agent <- Repo.get(Agent, agent_id),
         %Project{} = project <- Repo.get(Project, agent.project_id) do
      %{
        org_id: project.org_id,
        project_id: project.id,
        domain: "agent",
        resource_type: "salix_agent",
        resource_id: agent.salix_agent_id || agent.id,
        resource_label: agent.salix["name"] || agent.role || agent.salix_agent_id
      }
    else
      _ -> nil
    end
  end

  defp reconcile_scope(%ReconcileOutbox{
         aggregate: aggregate,
         aggregate_id: binding_id,
         payload: payload
       })
       when aggregate in ["team_workspace_binding", "team_workspace_credit_cap"] and
              is_binary(binding_id) do
    org_id = fetch(normalize(payload), "org_id")

    with true <- is_binary(org_id),
         {:ok, org_uuid} <- cast_uuid(org_id),
         %Organization{} = org <- Repo.get(Organization, org_uuid) do
      %{
        org_id: org.id,
        project_id: nil,
        domain: "org",
        resource_type: "team_workspace_binding",
        resource_id: binding_id,
        resource_label: org.name
      }
    else
      _ -> nil
    end
  end

  defp reconcile_scope(_row), do: nil

  defp cast_uuid(value), do: Ecto.UUID.cast(value)

  defp reconcile_failure_event_attrs(%ReconcileOutbox{} = row, reason, scope) do
    reason_class = reconcile_reason_class(reason)

    %{
      org_id: scope.org_id,
      project_id: scope.project_id,
      domain: scope.domain,
      resource_type: scope.resource_type,
      resource_id: scope.resource_id,
      source: "salix.control",
      event_type: "salix.reconcile.failed",
      severity: "error",
      status: "failed",
      reason_class: reason_class,
      summary: "Salix reconcile #{row.op} failed for #{scope.resource_label || row.aggregate}",
      evidence: %{
        aggregate: row.aggregate,
        aggregate_id: row.aggregate_id,
        op: row.op,
        attempts: to_string(row.attempts),
        reason_class: reason_class,
        reconcile_outbox_id: row.id
      },
      correlation_id: "reconcile:#{row.id}",
      occurred_at: row.processed_at || SystemsClock.utc_now()
    }
  end

  defp reconcile_reason_class(:unknown_op), do: "unknown_op"
  defp reconcile_reason_class(:invalid_role), do: "validation_failed"
  defp reconcile_reason_class(:not_found), do: "not_found"
  defp reconcile_reason_class(:conflict), do: "conflict"
  defp reconcile_reason_class(:precondition_failed), do: "conflict"
  defp reconcile_reason_class({:precondition_failed, _detail}), do: "conflict"
  defp reconcile_reason_class({:http, status}) when is_integer(status), do: "provider_http_error"
  defp reconcile_reason_class({:error, reason}), do: reconcile_reason_class(reason)
  defp reconcile_reason_class({reason, _detail}) when is_atom(reason), do: to_string(reason)
  defp reconcile_reason_class(reason) when is_atom(reason), do: to_string(reason)
  defp reconcile_reason_class(reason) when is_binary(reason) and reason != "", do: reason
  defp reconcile_reason_class(_reason), do: "runtime"

  # JSONB round-trips to string keys; accept atom-keyed payloads too (enqueue
  # from inside a transaction may pass atoms before a re-read).
  defp normalize(nil), do: %{}
  defp normalize(payload) when is_map(payload), do: payload

  defp fetch(payload, key, default \\ nil) do
    Map.get(payload, key, Map.get(payload, safe_atom(key), default))
  end

  defp safe_atom(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> :"#{key}__missing"
  end
end
