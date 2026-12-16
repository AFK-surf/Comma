defmodule SalixStore.CondensedWorkspaces do
  @moduledoc """
  PostgreSQL owner of each Group's Condensed Workspace (shared Group-wide
  statements) and Agent-private Standing Memory partitions (`standing_memories`
  JSONB keyed by `agent_id`, guarded by a monotonic `policy_epoch`).

  One row per Group (`[:group_id]` primary key — rolling-upgrade safe for
  Group CW readers/writers and tenant erasure).

  Group shared layer (`get/1`, `apply_operations/3`):
    * Applies `add`, `replace`, `remove` under a `FOR UPDATE` row lock.
    * 16 KiB hard limit with drop-from-end truncation.

  Agent-private Standing Memory layer (`get_standing_memory/2`,
  `apply_standing_operations/5`, `consolidate_standing_memory/5`,
  `record_pending_target/4`, `get_standing_memory_enabled/1`,
  `set_standing_memory_enabled/2`, `check_and_record_consolidator_run/3`,
  `purge_group_standing_memories/2`):
    * Partitioned per `agent_id` inside `standing_memories`, never exposed by `get/1`.
    * Separates CAS `revision` from visible `content_revision` (cursor-only
      advances do not bump `content_revision`).
    * Maintains unified monotonic per-session cursors (`scanned_through_seq`,
      `cutoff_seq`, `pending_target_seq`).
    * Stores workspace toggle in `standing_memories["__settings__"]` (decoupled
      from `PersonalIM`), monotonic `purged_binding_version` watermark in
      `standing_memories["__meta__"]`, and shared per-Group rate-limit windows
      in `standing_memories["__rate__"]`.
  """

  import Ecto.Query
  alias SalixStore.{Repo, StandingMemoryPolicy, StatementList}

  @hard_limit_bytes 16 * 1024
  @recommended_bytes 4 * 1024
  @max_statement_bytes 2 * 1024
  @max_operations 32

  @settings_key "__settings__"
  @meta_key "__meta__"
  @rate_key "__rate__"
  @hour_seconds 3_600
  @day_seconds 86_400

  defmodule Row do
    @moduledoc false
    use Ecto.Schema
    @primary_key false
    schema "condensed_workspaces" do
      field(:group_id, :string, primary_key: true)
      field(:revision, :integer)
      field(:value, :map)
      field(:updated_by, :map)
      field(:updated_at, :utc_datetime_usec)
      field(:policy_epoch, :integer, default: 0)
      field(:standing_memories, :map, default: %{})
    end
  end

  def hard_limit_bytes, do: @hard_limit_bytes
  def recommended_bytes, do: @recommended_bytes
  def max_statement_bytes, do: @max_statement_bytes
  def max_operations, do: @max_operations

  # ---- Group shared Condensed Workspace (100% backward compatible) ----

  @doc "The Group's workspace without a lock. An unwritten Group reads as revision 0."
  def get(group_id) when is_binary(group_id) do
    case Repo.one(from(row in Row, where: row.group_id == ^group_id)) do
      nil -> {:ok, empty(group_id)}
      row -> {:ok, view(row)}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  @doc """
  Applies `operations` atomically. `updated_by` records the writer, for
  example `%{"kind" => "agent", "agent_id" => ..., "session_id" => ...}` or
  `%{"kind" => "user", "user_id" => ...}`.
  """
  def apply_operations(group_id, operations, updated_by)
      when is_binary(group_id) and is_map(updated_by) do
    with {:ok, operations} <- normalize_operations(operations) do
      Repo.transaction(fn ->
        ensure_row!(group_id)
        row = lock_row!(group_id)

        case apply_to_value(row.value, operations) do
          {:ok, value, removed} ->
            row =
              row
              |> Ecto.Changeset.change(
                revision: row.revision + 1,
                value: value,
                updated_by: updated_by,
                updated_at: SystemsClock.timestamp(:utc_datetime_usec)
              )
              |> Repo.update!()

            {view(row), removed}

          {:conflict, missing} ->
            Repo.rollback({:conflict, missing, view(row)})
        end
      end)
      |> case do
        {:ok, {workspace, removed}} -> {:ok, workspace, removed}
        {:error, _} = error -> error
      end
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  @doc "The text every Session sees: one `- [id] text` line per statement."
  def render(statements), do: StatementList.render(statements)

  @doc "Rendered size in bytes, the unit of both limits."
  def rendered_bytes(statements), do: StatementList.rendered_bytes(statements)

  @doc false
  def apply_to_value(value, operations) do
    StatementList.apply_to_value(value, operations,
      hard_limit_bytes: @hard_limit_bytes,
      overflow_policy: :truncate,
      allow_empty_result: true
    )
  end

  @doc false
  def normalize_operations(operations) do
    StatementList.normalize_operations(operations,
      max_statement_bytes: @max_statement_bytes,
      max_operations: @max_operations,
      allow_empty_operations: false
    )
  end

  @doc false
  def view(%Row{} = row) do
    %{
      group_id: row.group_id,
      revision: row.revision,
      statements: List.wrap(row.value["statements"]),
      updated_by: row.updated_by || %{},
      updated_at: row.updated_at
    }
  end

  @doc false
  def empty(group_id),
    do: %{group_id: group_id, revision: 0, statements: [], updated_by: %{}, updated_at: nil}

  # ---- Agent-private Standing Memory ----

  @doc """
  Reads the Agent-private Standing Memory partition for `(group_id, agent_id)`
  without a lock. Never exposes or mixes with Group shared statements.
  """
  @spec get_standing_memory(String.t(), String.t()) ::
          {:ok, map()} | {:error, :condensed_workspace_unavailable}
  def get_standing_memory(group_id, agent_id)
      when is_binary(group_id) and group_id != "" and is_binary(agent_id) and agent_id != "" do
    case Repo.one(from(row in Row, where: row.group_id == ^group_id)) do
      nil ->
        {:ok, empty_standing_memory(group_id, agent_id, 0)}

      row ->
        {:ok, standing_view(row, agent_id)}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  @doc """
  Reads the independent workspace-level Standing Memory toggle stored in
  `condensed_workspaces.standing_memories["__settings__"]` (defaults to `true`
  per D2=A). Completely decoupled from `PersonalIM` settings.
  """
  @spec get_standing_memory_enabled(String.t()) ::
          {:ok, boolean()} | {:error, :condensed_workspace_unavailable}
  def get_standing_memory_enabled(group_id) when is_binary(group_id) and group_id != "" do
    case Repo.one(from(row in Row, where: row.group_id == ^group_id)) do
      nil ->
        {:ok, true}

      %Row{standing_memories: standing_map} ->
        settings = (is_map(standing_map) && standing_map[@settings_key]) || %{}
        {:ok, Map.get(settings, "enabled", true) != false}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  @doc """
  Persists the independent workspace-level Standing Memory toggle under a row lock.

  On a state transition (`true -> false` or `false -> true`), atomically
  increments `policy_epoch` (fencing any in-flight `consolidate_standing_memory`
  CAS, even across a rapid disable -> re-enable) and advances ONLY
  `scanned_through_seq` (plus `pending_target_seq = max(pending, next_scanned)`)
  for all known/live sessions in the group so disabled-period messages are never
  retroactively consolidated or verbatim-bridged, while preserving existing
  statements, `cutoff_seq`, `content_revision`, and `next_id` untouched.
  """
  @spec set_standing_memory_enabled(String.t(), boolean(), keyword()) ::
          {:ok, boolean()} | {:error, :condensed_workspace_unavailable}
  def set_standing_memory_enabled(group_id, enabled?, opts \\ [])
      when is_binary(group_id) and group_id != "" and is_boolean(enabled?) and is_list(opts) do
    extra_agent_ids =
      opts |> Keyword.get(:agent_ids, []) |> List.wrap() |> Enum.filter(&is_binary/1)

    explicit_cutoffs = Keyword.get(opts, :session_cutoffs, %{})

    Repo.transaction(fn ->
      ensure_row!(group_id)
      row = lock_row!(group_id)
      standing_map = row.standing_memories || %{}

      current_settings =
        (is_map(standing_map[@settings_key]) && standing_map[@settings_key]) || %{}

      was_enabled? = Map.get(current_settings, "enabled", true) != false
      has_explicit_targets? = extra_agent_ids != [] or map_size(explicit_cutoffs) > 0

      if enabled? == was_enabled? and not has_explicit_targets? do
        enabled?
      else
        now = Keyword.get_lazy(opts, :now, fn -> SystemsClock.timestamp(:utc_datetime_usec) end)
        next_epoch = (row.policy_epoch || 0) + 1
        settings = Map.put(current_settings, "enabled", enabled?)

        existing_agent_ids =
          standing_map
          |> Map.keys()
          |> Enum.reject(&reserved_key?/1)

        live_by_agent = live_group_session_seqs(group_id, existing_agent_ids ++ extra_agent_ids)

        all_agent_ids =
          (existing_agent_ids ++ extra_agent_ids ++ Map.keys(live_by_agent))
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()

        base_standing = Map.put(standing_map, @settings_key, settings)

        next_standing =
          Enum.reduce(all_agent_ids, base_standing, fn agent_id, acc ->
            part = standing_partition(standing_map, agent_id)
            existing_cursors = part["cursors"] || %{}

            agent_explicit =
              case Map.get(explicit_cutoffs, agent_id) do
                %{} = m -> m
                _ -> filter_seq_map(explicit_cutoffs)
              end

            merged_seqs =
              merge_cutoff_maps(Map.get(live_by_agent, agent_id, %{}), agent_explicit)

            next_cursors = advance_cursors_scanned_only(existing_cursors, merged_seqs)

            cond do
              next_cursors != existing_cursors ->
                next_part =
                  part
                  |> Map.put("cursors", next_cursors)
                  |> Map.put("revision", (part["revision"] || 0) + 1)
                  |> Map.put("updated_by", %{
                    "kind" => "system",
                    "reason" => "standing_memory_toggle"
                  })
                  |> Map.put("updated_at", DateTime.to_iso8601(now))

                Map.put(acc, agent_id, next_part)

              Map.has_key?(standing_map, agent_id) ->
                Map.put(acc, agent_id, part)

              true ->
                acc
            end
          end)

        row
        |> Ecto.Changeset.change(
          policy_epoch: next_epoch,
          standing_memories: next_standing
        )
        |> Repo.update!()

        enabled?
      end
    end)
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  @doc """
  Applies a batch of standing memory operations atomically under a `FOR UPDATE`
  row lock.

  When the batch contains `"clear_all"`, atomically increments `policy_epoch`,
  clears statements, and advances `cutoff_seq` and `scanned_through_seq` for
  all known/live sessions of `agent_id` to their current `last_seq` so
  earlier history cannot be re-surfaced by the verbatim bridge or consolidator
  while newer messages (`seq > cutoff_seq`) in the same second remain eligible.
  """
  @spec apply_standing_operations(String.t(), String.t(), list(), map(), keyword()) ::
          {:ok, map(), [String.t()]}
          | {:error, :cas_conflict}
          | {:error, :workspace_binding_revoked}
          | {:error, {:invalid | :g4_rejected, String.t()}}
          | {:error, {:conflict, [String.t()], map()}}
          | {:error, {:protected_statement, [String.t()], map()}}
          | {:error, {:overflow, non_neg_integer(), pos_integer(), map()}}
          | {:error, :condensed_workspace_unavailable}
  def apply_standing_operations(group_id, agent_id, operations, updated_by, opts \\ [])
      when is_binary(group_id) and group_id != "" and is_binary(agent_id) and agent_id != "" and
             is_map(updated_by) do
    actor_origin = Keyword.get(opts, :actor_origin) || infer_actor_origin(updated_by)
    default_pinned = actor_origin == "owner"
    expected_policy_epoch = Keyword.get(opts, :expected_policy_epoch)
    expected_binding_version = Keyword.get(opts, :expected_binding_version)
    explicit_cutoffs = Keyword.get(opts, :session_cutoffs, %{})

    with {:ok, normalized} <-
           StandingMemoryPolicy.normalize_operations(operations,
             default_origin: actor_origin,
             default_pinned: default_pinned,
             allow_empty_operations: false
           ) do
      Repo.transaction(fn ->
        ensure_row!(group_id)
        row = lock_row!(group_id)
        policy_epoch = row.policy_epoch || 0
        standing_map = row.standing_memories || %{}
        meta = (is_map(standing_map[@meta_key]) && standing_map[@meta_key]) || %{}
        purged_v = meta["purged_binding_version"] || 0

        if is_integer(expected_binding_version) and expected_binding_version > 0 and
             purged_v >= expected_binding_version do
          Repo.rollback(:workspace_binding_revoked)
        end

        if is_integer(expected_policy_epoch) and policy_epoch != expected_policy_epoch do
          Repo.rollback(:cas_conflict)
        end

        now = Keyword.get_lazy(opts, :now, fn -> SystemsClock.timestamp(:utc_datetime_usec) end)
        partition = standing_partition(standing_map, agent_id)
        has_clear_all? = Enum.any?(normalized, &(&1["op"] == "clear_all"))

        case StandingMemoryPolicy.apply_to_partition(partition, normalized,
               actor_origin: actor_origin,
               now: now
             ) do
          {:ok, updated_partition, evicted_ids} ->
            next_policy_epoch = if has_clear_all?, do: policy_epoch + 1, else: policy_epoch

            updated_partition =
              if has_clear_all? do
                live_seqs = live_agent_session_seqs(agent_id)
                merged_cutoffs = merge_cutoff_maps(live_seqs, explicit_cutoffs)

                next_cursors =
                  advance_cursors_to_cutoffs(partition["cursors"] || %{}, merged_cutoffs)

                Map.put(updated_partition, "cursors", next_cursors)
              else
                updated_partition
              end

            next_partition =
              updated_partition
              |> Map.put("revision", (partition["revision"] || 0) + 1)
              |> Map.put("content_revision", (partition["content_revision"] || 0) + 1)
              |> Map.put("updated_by", updated_by)
              |> Map.put("updated_at", DateTime.to_iso8601(now))

            next_standing =
              standing_map
              |> Map.put(agent_id, next_partition)
              |> maybe_record_active_binding_version(expected_binding_version)

            updated_row =
              row
              |> Ecto.Changeset.change(
                policy_epoch: next_policy_epoch,
                standing_memories: next_standing
              )
              |> Repo.update!()

            {standing_view(updated_row, agent_id), evicted_ids}

          {:conflict, missing} ->
            Repo.rollback({:conflict, missing, standing_view(row, agent_id)})

          {:error, {:protected_statement, ids}} ->
            Repo.rollback({:protected_statement, ids, standing_view(row, agent_id)})

          {:error, {:overflow, bytes, limit}} ->
            Repo.rollback({:overflow, bytes, limit, standing_view(row, agent_id)})
        end
      end)
      |> case do
        {:ok, {memory, evicted_ids}} -> {:ok, memory, evicted_ids}
        {:error, _} = err -> err
      end
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  @doc """
  Single-transaction CAS commit for the async Standing Memory consolidator.

  Atomically verifies `expected_revision`, `expected_scanned_seq`,
  `expected_cutoff_seq`, `expected_policy_epoch`, and live session `clear_seq`
  under a `FOR UPDATE` row lock, applies any filtered operations against active
  (non-expired, non-cleared) statements, and monotonically advances
  `cursors[session_id]["scanned_through_seq"]` and `"cutoff_seq"`.

  Cursor-only commits (`operations == []`) advance CAS `revision` without
  bumping `content_revision`, preventing unnecessary same-generation re-injection.
  """
  @spec consolidate_standing_memory(String.t(), String.t(), String.t(), map(), map()) ::
          {:ok, map(), [String.t()]}
          | {:error, :cas_conflict}
          | {:error, term()}
  def consolidate_standing_memory(group_id, agent_id, session_id, params, updated_by)
      when is_binary(group_id) and group_id != "" and is_binary(agent_id) and agent_id != "" and
             is_binary(session_id) and session_id != "" and is_map(params) and is_map(updated_by) do
    operations = List.wrap(params[:operations] || params["operations"] || [])
    expected_revision = params[:expected_revision] || params["expected_revision"] || 0
    expected_scanned_seq = params[:expected_scanned_seq] || params["expected_scanned_seq"] || 0
    expected_policy_epoch = params[:expected_policy_epoch] || params["expected_policy_epoch"] || 0
    expected_cutoff_seq = params[:expected_cutoff_seq] || params["expected_cutoff_seq"]

    expected_binding_version =
      params[:expected_binding_version] || params["expected_binding_version"]

    new_scanned_seq =
      params[:scanned_through_seq] || params["scanned_through_seq"] || expected_scanned_seq

    new_clear_seq =
      params[:clear_seq] || params["clear_seq"] || params[:cutoff_seq] || params["cutoff_seq"] ||
        params[:clear_floor] || params["clear_floor"] || 0

    now = params[:now] || SystemsClock.timestamp(:utc_datetime_usec)

    with {:ok, normalized} <-
           StandingMemoryPolicy.normalize_operations(operations,
             default_origin: "auto",
             default_pinned: false,
             allow_empty_operations: true
           ) do
      Repo.transaction(fn ->
        ensure_row!(group_id)
        row = lock_row!(group_id)
        policy_epoch = row.policy_epoch || 0
        standing_map = row.standing_memories || %{}
        settings = (is_map(standing_map[@settings_key]) && standing_map[@settings_key]) || %{}

        if Map.get(settings, "enabled", true) == false do
          Repo.rollback(:standing_memory_disabled)
        end

        meta = (is_map(standing_map[@meta_key]) && standing_map[@meta_key]) || %{}
        purged_v = meta["purged_binding_version"] || 0

        if is_integer(expected_binding_version) and expected_binding_version > 0 and
             purged_v >= expected_binding_version do
          Repo.rollback(:workspace_binding_revoked)
        end

        partition = standing_partition(standing_map, agent_id)
        current_revision = partition["revision"] || 0
        current_content_rev = partition["content_revision"] || 0
        cursors = partition["cursors"] || %{}
        session_cursor = normalize_cursor(cursors[session_id])
        current_scanned = session_cursor["scanned_through_seq"]
        current_cutoff = session_cursor["cutoff_seq"]
        current_pending = session_cursor["pending_target_seq"]

        cutoff_mismatch? =
          is_integer(expected_cutoff_seq) and current_cutoff != expected_cutoff_seq

        if policy_epoch != expected_policy_epoch or
             current_revision != expected_revision or
             current_scanned != expected_scanned_seq or
             cutoff_mismatch? do
          Repo.rollback(:cas_conflict)
        end

        live_clear_seq =
          case live_session_clear_seq(agent_id, session_id) do
            {:ok, seq} ->
              seq

            {:error, reason} ->
              Repo.rollback(reason)
          end

        if live_clear_seq > max(current_cutoff, new_clear_seq) do
          Repo.rollback(:cas_conflict)
        end

        next_cutoff =
          Enum.max([
            current_cutoff,
            if(is_integer(new_clear_seq), do: new_clear_seq, else: 0),
            live_clear_seq
          ])

        {updated_partition, evicted_ids} =
          if normalized == [] do
            {partition, []}
          else
            case StandingMemoryPolicy.apply_to_partition(partition, normalized,
                   actor_origin: "auto",
                   now: now,
                   cursors: cursors,
                   session_id: session_id,
                   current_clear_seq: next_cutoff
                 ) do
              {:ok, part, evicted} ->
                {part, evicted}

              {:conflict, missing} ->
                Repo.rollback({:conflict, missing, standing_view(row, agent_id)})

              {:error, {:protected_statement, ids}} ->
                Repo.rollback({:protected_statement, ids, standing_view(row, agent_id)})

              {:error, {:overflow, bytes, limit}} ->
                Repo.rollback({:overflow, bytes, limit, standing_view(row, agent_id)})
            end
          end

        next_scanned = max(max(current_scanned, new_scanned_seq), next_cutoff)

        next_cursors =
          Map.put(cursors, session_id, %{
            "scanned_through_seq" => next_scanned,
            "cutoff_seq" => next_cutoff,
            "pending_target_seq" => max(current_pending, next_scanned),
            "scanned_through_queue_id" => session_cursor["scanned_through_queue_id"]
          })

        content_changed? = normalized != []

        changed? =
          content_changed? or next_scanned != current_scanned or
            next_cutoff != current_cutoff

        next_partition =
          updated_partition
          |> Map.put("cursors", next_cursors)
          |> Map.put("revision", if(changed?, do: current_revision + 1, else: current_revision))
          |> Map.put(
            "content_revision",
            if(content_changed?, do: current_content_rev + 1, else: current_content_rev)
          )
          |> Map.put("updated_by", updated_by)
          |> Map.put("updated_at", DateTime.to_iso8601(now))

        next_standing =
          standing_map
          |> Map.put(agent_id, next_partition)
          |> maybe_record_active_binding_version(expected_binding_version)

        updated_row =
          row
          |> Ecto.Changeset.change(standing_memories: next_standing)
          |> Repo.update!()

        {standing_view(updated_row, agent_id), evicted_ids}
      end)
      |> case do
        {:ok, {memory, evicted_ids}} -> {:ok, memory, evicted_ids}
        {:error, _} = err -> err
      end
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  @doc """
  Durably records the monotonic maximum settled target sequence
  (`pending_target_seq`) for `(group_id, agent_id, session_id)` without bumping
  CAS `revision` or `content_revision`, so in-flight consolidations do not
  falsely conflict and restarts/flushes can resume pending work from PostgreSQL.
  """
  @spec record_pending_target(String.t(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, :condensed_workspace_unavailable}
  def record_pending_target(group_id, agent_id, session_id, target_seq)
      when is_binary(group_id) and group_id != "" and is_binary(agent_id) and agent_id != "" and
             is_binary(session_id) and session_id != "" and is_integer(target_seq) and
             target_seq >= 0 do
    Repo.transaction(fn ->
      ensure_row!(group_id)
      row = lock_row!(group_id)
      standing_map = row.standing_memories || %{}
      settings = (is_map(standing_map[@settings_key]) && standing_map[@settings_key]) || %{}
      partition = standing_partition(standing_map, agent_id)
      cursors = partition["cursors"] || %{}
      session_cursor = normalize_cursor(cursors[session_id])
      current_pending = session_cursor["pending_target_seq"]

      if Map.get(settings, "enabled", true) == false do
        current_pending
      else
        next_pending = max(current_pending, target_seq)

        if next_pending == current_pending do
          current_pending
        else
          next_cursors =
            Map.put(
              cursors,
              session_id,
              Map.put(session_cursor, "pending_target_seq", next_pending)
            )

          next_partition = Map.put(partition, "cursors", next_cursors)
          next_standing = Map.put(standing_map, agent_id, next_partition)

          row
          |> Ecto.Changeset.change(standing_memories: next_standing)
          |> Repo.update!()

          next_pending
        end
      end
    end)
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  @doc """
  Shared per-Group rate-limit gate persisted inside `condensed_workspaces`
  (`standing_memories["__rate__"]`) so multi-node deployments share the same
  hourly/daily consolidation budget without unbounded in-memory growth.

  Returns `:ok`, `{:rate_limited, retry_after_ms}`, or `{:error, reason}`.
  """
  @spec check_and_record_consolidator_run(String.t(), pos_integer(), pos_integer(), keyword()) ::
          :ok
          | {:rate_limited, pos_integer()}
          | {:error, :standing_memory_disabled}
          | {:error, :cas_conflict}
          | {:error, :condensed_workspace_unavailable}
  def check_and_record_consolidator_run(group_id, hourly_limit, daily_limit, opts \\ [])
      when is_binary(group_id) and group_id != "" and is_integer(hourly_limit) and
             hourly_limit > 0 and is_integer(daily_limit) and daily_limit > 0 and is_list(opts) do
    now_s = SystemsClock.system_time(:second)
    cutoff_day = now_s - @day_seconds
    cutoff_hour = now_s - @hour_seconds
    expected_policy_epoch = Keyword.get(opts, :expected_policy_epoch)

    Repo.transaction(fn ->
      ensure_row!(group_id)
      row = lock_row!(group_id)
      standing_map = row.standing_memories || %{}
      settings = (is_map(standing_map[@settings_key]) && standing_map[@settings_key]) || %{}

      cond do
        Map.get(settings, "enabled", true) == false ->
          Repo.rollback(:standing_memory_disabled)

        is_integer(expected_policy_epoch) and (row.policy_epoch || 0) != expected_policy_epoch ->
          Repo.rollback(:cas_conflict)

        true ->
          recent =
            standing_map
            |> Map.get(@rate_key, [])
            |> List.wrap()
            |> Enum.filter(&(is_integer(&1) and &1 > cutoff_day))
            |> Enum.sort(:desc)

          hour_runs = Enum.filter(recent, &(&1 > cutoff_hour))

          cond do
            length(hour_runs) >= hourly_limit ->
              oldest_hour = List.last(hour_runs)
              retry_s = max(1, oldest_hour + @hour_seconds - now_s)
              {:rate_limited, retry_s * 1000}

            length(recent) >= daily_limit ->
              oldest_day = List.last(recent)
              retry_s = max(1, oldest_day + @day_seconds - now_s)
              {:rate_limited, retry_s * 1000}

            true ->
              next_recent = Enum.take([now_s | recent], daily_limit)
              next_standing = Map.put(standing_map, @rate_key, next_recent)

              row
              |> Ecto.Changeset.change(standing_memories: next_standing)
              |> Repo.update!()

              :ok
          end
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, :standing_memory_disabled} -> {:error, :standing_memory_disabled}
      {:error, :cas_conflict} -> {:error, :cas_conflict}
      {:error, _} -> {:error, :condensed_workspace_unavailable}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  @doc """
  Advances `cursors[session_id]["cutoff_seq"]` inside the caller's existing
  `SalixStore.Repo` transaction when a session commits a `mode: "clear"`
  `clear_seq` (P1-4). Safe no-op when no `condensed_workspaces` row exists for
  `group_id` so unrelated sessions never create empty rows or contend.
  """
  @spec advance_standing_clear_floor_in_tx!(
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer()
        ) :: :ok
  def advance_standing_clear_floor_in_tx!(group_id, agent_id, session_id, clear_seq)
      when is_binary(group_id) and group_id != "" and is_binary(agent_id) and agent_id != "" and
             is_binary(session_id) and session_id != "" and is_integer(clear_seq) and
             clear_seq > 0 do
    case Repo.one(from(row in Row, where: row.group_id == ^group_id, lock: "FOR UPDATE")) do
      nil ->
        :ok

      %Row{} = row ->
        standing_map = row.standing_memories || %{}
        partition = standing_partition(standing_map, agent_id)
        cursors = partition["cursors"] || %{}
        session_cursor = normalize_cursor(cursors[session_id])
        current_cutoff = session_cursor["cutoff_seq"]
        current_scanned = session_cursor["scanned_through_seq"]
        current_pending = session_cursor["pending_target_seq"]

        next_cutoff = max(current_cutoff, clear_seq)
        next_scanned = max(current_scanned, next_cutoff)

        if next_cutoff == current_cutoff and next_scanned == current_scanned do
          :ok
        else
          now = SystemsClock.timestamp(:utc_datetime_usec)

          next_cursors =
            Map.put(cursors, session_id, %{
              "scanned_through_seq" => next_scanned,
              "cutoff_seq" => next_cutoff,
              "pending_target_seq" => max(current_pending, next_scanned),
              "scanned_through_queue_id" => session_cursor["scanned_through_queue_id"]
            })

          next_partition =
            partition
            |> Map.put("cursors", next_cursors)
            |> Map.put("revision", (partition["revision"] || 0) + 1)
            |> Map.put("updated_by", %{"kind" => "system", "reason" => "session_clear_seq"})
            |> Map.put("updated_at", DateTime.to_iso8601(now))

          next_standing = Map.put(standing_map, agent_id, next_partition)

          row
          |> Ecto.Changeset.change(standing_memories: next_standing)
          |> Repo.update!()

          :ok
        end
    end
  end

  @doc """
  Monotonically advances `cursors[session_id]["cutoff_seq"]` (and
  `scanned_through_seq` to at least `cutoff_seq`) under a row lock.
  """
  @spec advance_standing_clear_floor(String.t(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, map()} | {:error, :condensed_workspace_unavailable}
  def advance_standing_clear_floor(group_id, agent_id, session_id, clear_seq)
      when is_binary(group_id) and group_id != "" and is_binary(agent_id) and agent_id != "" and
             is_binary(session_id) and session_id != "" and is_integer(clear_seq) and
             clear_seq >= 0 do
    Repo.transaction(fn ->
      ensure_row!(group_id)
      row = lock_row!(group_id)
      now = SystemsClock.timestamp(:utc_datetime_usec)
      standing_map = row.standing_memories || %{}
      partition = standing_partition(standing_map, agent_id)
      cursors = partition["cursors"] || %{}
      session_cursor = normalize_cursor(cursors[session_id])
      current_cutoff = session_cursor["cutoff_seq"]
      current_scanned = session_cursor["scanned_through_seq"]
      current_pending = session_cursor["pending_target_seq"]

      next_cutoff = max(current_cutoff, clear_seq)
      next_scanned = max(current_scanned, next_cutoff)

      if next_cutoff == current_cutoff and next_scanned == current_scanned do
        standing_view(row, agent_id)
      else
        next_cursors =
          Map.put(cursors, session_id, %{
            "scanned_through_seq" => next_scanned,
            "cutoff_seq" => next_cutoff,
            "pending_target_seq" => max(current_pending, next_scanned),
            "scanned_through_queue_id" => session_cursor["scanned_through_queue_id"]
          })

        next_partition =
          partition
          |> Map.put("cursors", next_cursors)
          |> Map.put("revision", (partition["revision"] || 0) + 1)
          |> Map.put("updated_by", %{"kind" => "system", "reason" => "cutoff_seq"})
          |> Map.put("updated_at", DateTime.to_iso8601(now))

        next_standing = Map.put(standing_map, agent_id, next_partition)

        updated_row =
          row
          |> Ecto.Changeset.change(standing_memories: next_standing)
          |> Repo.update!()

        standing_view(updated_row, agent_id)
      end
    end)
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  @doc """
  Read-only check returning `{:ok, true}` iff `group_id` has no unpurged
  Standing Memory statements and its monotonic `purged_binding_version` is at
  least `binding_version`. When `binding_version` is an integer and no row
  exists yet, returns `{:ok, false}` so legacy Routers with existing
  `salix_sessions` history must persist `purged_binding_version` and session
  `cutoff_seq` before reactivation. Fails closed with
  `{:error, :condensed_workspace_unavailable}` on DB error.
  """
  @spec standing_memory_purged_for_version?(String.t(), integer() | nil) ::
          {:ok, boolean()} | {:error, :condensed_workspace_unavailable}
  def standing_memory_purged_for_version?(group_id, binding_version)
      when is_binary(group_id) and group_id != "" do
    case Repo.one(from(row in Row, where: row.group_id == ^group_id)) do
      nil ->
        {:ok, not is_integer(binding_version)}

      %Row{standing_memories: standing_map} ->
        map = standing_map || %{}
        meta = (is_map(map[@meta_key]) && map[@meta_key]) || %{}
        purged_v = meta["purged_binding_version"] || 0
        has_statements? = has_non_empty_statements?(map)

        purged? =
          if is_integer(binding_version) do
            purged_v >= binding_version and not has_statements?
          else
            not has_statements?
          end

        {:ok, purged?}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  @doc """
  Synchronously purges all Agent-private standing memory statements for
  `group_id` and increments `policy_epoch` in a single transaction, while:
    * Preserving `standing_memories["__settings__"]` (workspace toggle) and
      `standing_memories["__rate__"]`.
    * Preserving all session cursors and advancing each known/live session's
      `cutoff_seq` and `scanned_through_seq` to its current `last_seq` so
      re-activating and reusing the same session never re-reads pre-suspension
      history from seq 0.
    * Enforcing a monotonic `purged_binding_version` watermark when
      `binding_version: v` is provided.
  """
  @spec purge_group_standing_memories(String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :condensed_workspace_unavailable}
  def purge_group_standing_memories(group_id, opts \\ [])
      when is_binary(group_id) and group_id != "" do
    binding_version = Keyword.get(opts, :binding_version)

    extra_agent_ids =
      opts |> Keyword.get(:agent_ids, []) |> List.wrap() |> Enum.filter(&is_binary/1)

    explicit_cutoffs = Keyword.get(opts, :session_cutoffs, %{})

    Repo.transaction(fn ->
      ensure_row!(group_id)
      row = lock_row!(group_id)
      now = SystemsClock.timestamp(:utc_datetime_usec)
      standing_map = row.standing_memories || %{}
      meta = (is_map(standing_map[@meta_key]) && standing_map[@meta_key]) || %{}
      prev_purged_v = meta["purged_binding_version"] || 0
      active_v = meta["active_binding_version"] || 0
      has_statements? = has_non_empty_statements?(standing_map)

      already_purged? =
        is_integer(binding_version) and
          (active_v > binding_version or
             prev_purged_v > binding_version or
             (prev_purged_v == binding_version and not has_statements?))

      if already_purged? do
        row.policy_epoch || 0
      else
        next_epoch = (row.policy_epoch || 0) + 1

        next_meta =
          cond do
            is_integer(binding_version) ->
              Map.put(meta, "purged_binding_version", binding_version)

            prev_purged_v > 0 ->
              Map.put(meta, "purged_binding_version", prev_purged_v)

            true ->
              meta
          end

        existing_agent_ids =
          standing_map
          |> Map.keys()
          |> Enum.reject(&reserved_key?/1)

        live_by_agent = live_group_session_seqs(group_id, existing_agent_ids ++ extra_agent_ids)

        all_agent_ids =
          (existing_agent_ids ++ extra_agent_ids ++ Map.keys(live_by_agent))
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()

        base_standing =
          %{}
          |> then(fn acc ->
            if map_size(next_meta) > 0, do: Map.put(acc, @meta_key, next_meta), else: acc
          end)
          |> then(fn acc ->
            if is_map(standing_map[@settings_key]),
              do: Map.put(acc, @settings_key, standing_map[@settings_key]),
              else: acc
          end)
          |> then(fn acc ->
            if is_list(standing_map[@rate_key]),
              do: Map.put(acc, @rate_key, standing_map[@rate_key]),
              else: acc
          end)

        next_standing =
          Enum.reduce(all_agent_ids, base_standing, fn agent_id, acc ->
            part = standing_partition(standing_map, agent_id)

            agent_explicit =
              case Map.get(explicit_cutoffs, agent_id) do
                %{} = m -> m
                _ -> filter_seq_map(explicit_cutoffs)
              end

            merged_cutoffs =
              merge_cutoff_maps(Map.get(live_by_agent, agent_id, %{}), agent_explicit)

            next_cursors = advance_cursors_to_cutoffs(part["cursors"] || %{}, merged_cutoffs)

            cleared_part = %{
              "revision" => (part["revision"] || 0) + 1,
              "content_revision" => (part["content_revision"] || 0) + 1,
              "next_id" => 1,
              "statements" => [],
              "cursors" => next_cursors,
              "updated_by" => %{"kind" => "system", "reason" => "purge"},
              "updated_at" => DateTime.to_iso8601(now)
            }

            Map.put(acc, agent_id, cleared_part)
          end)

        row
        |> Ecto.Changeset.change(
          policy_epoch: next_epoch,
          standing_memories: next_standing
        )
        |> Repo.update!()

        next_epoch
      end
    end)
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  # ---- internal helpers ----

  defp ensure_row!(group_id) do
    Repo.insert!(
      %Row{
        group_id: group_id,
        revision: 0,
        value: %{"statements" => [], "next_id" => 1},
        updated_by: %{"kind" => "system"},
        updated_at: SystemsClock.timestamp(:utc_datetime_usec),
        policy_epoch: 0,
        standing_memories: %{}
      },
      on_conflict: :nothing,
      conflict_target: [:group_id]
    )
  end

  defp lock_row!(group_id) do
    Repo.one!(from(row in Row, where: row.group_id == ^group_id, lock: "FOR UPDATE"))
  end

  defp standing_partition(standing_map, agent_id) when is_map(standing_map) do
    case Map.get(standing_map, agent_id) do
      %{} = part ->
        raw_cursors = if(is_map(part["cursors"]), do: part["cursors"], else: %{})

        normalized_cursors =
          Map.new(raw_cursors, fn {sid, cursor} -> {sid, normalize_cursor(cursor)} end)

        %{
          "revision" => part["revision"] || 0,
          "content_revision" => part["content_revision"] || 0,
          "next_id" => part["next_id"] || 1,
          "statements" => List.wrap(part["statements"]),
          "cursors" => normalized_cursors,
          "updated_by" => if(is_map(part["updated_by"]), do: part["updated_by"], else: %{}),
          "updated_at" => part["updated_at"]
        }

      _ ->
        empty_partition()
    end
  end

  defp empty_partition do
    %{
      "revision" => 0,
      "content_revision" => 0,
      "next_id" => 1,
      "statements" => [],
      "cursors" => %{},
      "updated_by" => %{},
      "updated_at" => nil
    }
  end

  defp normalize_cursor(cursor) when is_map(cursor) do
    scanned = non_neg_int(cursor["scanned_through_seq"])

    cutoff =
      max(
        non_neg_int(cursor["cutoff_seq"]),
        non_neg_int(cursor["clear_seq"])
      )

    pending = non_neg_int(cursor["pending_target_seq"])
    scanned_queue_id = non_neg_int(cursor["scanned_through_queue_id"])

    %{
      "scanned_through_seq" => scanned,
      "cutoff_seq" => cutoff,
      "pending_target_seq" => pending,
      "scanned_through_queue_id" => scanned_queue_id
    }
  end

  defp normalize_cursor(_),
    do: %{
      "scanned_through_seq" => 0,
      "cutoff_seq" => 0,
      "pending_target_seq" => 0,
      "scanned_through_queue_id" => 0
    }

  defp non_neg_int(v) when is_integer(v) and v >= 0, do: v
  defp non_neg_int(_), do: 0

  defp reserved_key?(@settings_key), do: true
  defp reserved_key?(@meta_key), do: true
  defp reserved_key?(@rate_key), do: true
  defp reserved_key?(<<"__", _::binary>>), do: true
  defp reserved_key?(_), do: false

  defp has_non_empty_statements?(standing_map) when is_map(standing_map) do
    standing_map
    |> Enum.reject(fn {key, _val} -> reserved_key?(key) end)
    |> Enum.any?(fn {_aid, part} ->
      is_map(part) and List.wrap(part["statements"]) != []
    end)
  end

  defp has_non_empty_statements?(_), do: false

  defp maybe_record_active_binding_version(standing_map, version)
       when is_map(standing_map) and is_integer(version) and version > 0 do
    meta = (is_map(standing_map[@meta_key]) && standing_map[@meta_key]) || %{}
    prev = meta["active_binding_version"] || 0

    if version > prev do
      Map.put(standing_map, @meta_key, Map.put(meta, "active_binding_version", version))
    else
      standing_map
    end
  end

  defp maybe_record_active_binding_version(standing_map, _version), do: standing_map

  defp standing_view(%Row{} = row, agent_id) do
    standing_map = row.standing_memories || %{}
    partition = standing_partition(standing_map, agent_id)
    settings = (is_map(standing_map[@settings_key]) && standing_map[@settings_key]) || %{}

    %{
      group_id: row.group_id,
      agent_id: agent_id,
      policy_epoch: row.policy_epoch || 0,
      revision: partition["revision"],
      content_revision: partition["content_revision"],
      next_id: partition["next_id"],
      statements: partition["statements"],
      cursors: partition["cursors"],
      workspace_enabled?: Map.get(settings, "enabled", true) != false,
      updated_by: partition["updated_by"],
      updated_at: partition["updated_at"]
    }
  end

  defp empty_standing_memory(group_id, agent_id, policy_epoch) do
    %{
      group_id: group_id,
      agent_id: agent_id,
      policy_epoch: policy_epoch,
      revision: 0,
      content_revision: 0,
      next_id: 1,
      statements: [],
      cursors: %{},
      workspace_enabled?: true,
      updated_by: %{},
      updated_at: nil
    }
  end

  defp advance_cursors_to_cutoffs(existing_cursors, cutoffs) do
    all_sids =
      (Map.keys(existing_cursors || %{}) ++ Map.keys(cutoffs || %{}))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    Map.new(all_sids, fn sid ->
      cur = normalize_cursor(Map.get(existing_cursors || %{}, sid))

      %{seq: target_seq, queue_id: target_qid} =
        normalize_watermark_target(Map.get(cutoffs || %{}, sid))

      next_cutoff = max(cur["cutoff_seq"], target_seq)
      next_scanned = max(cur["scanned_through_seq"], next_cutoff)
      next_pending = max(cur["pending_target_seq"], next_scanned)
      next_queue_id = max(cur["scanned_through_queue_id"], target_qid)

      {sid,
       %{
         "scanned_through_seq" => next_scanned,
         "cutoff_seq" => next_cutoff,
         "pending_target_seq" => next_pending,
         "scanned_through_queue_id" => next_queue_id
       }}
    end)
  end

  defp advance_cursors_scanned_only(existing_cursors, target_seqs) do
    all_sids =
      (Map.keys(existing_cursors || %{}) ++ Map.keys(target_seqs || %{}))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    Map.new(all_sids, fn sid ->
      cur = normalize_cursor(Map.get(existing_cursors || %{}, sid))

      %{seq: target_seq, queue_id: target_qid} =
        normalize_watermark_target(Map.get(target_seqs || %{}, sid))

      current_cutoff = cur["cutoff_seq"]
      next_scanned = Enum.max([cur["scanned_through_seq"], current_cutoff, target_seq])
      next_pending = max(cur["pending_target_seq"], next_scanned)
      next_queue_id = max(cur["scanned_through_queue_id"], target_qid)

      {sid,
       %{
         "scanned_through_seq" => next_scanned,
         "cutoff_seq" => current_cutoff,
         "pending_target_seq" => next_pending,
         "scanned_through_queue_id" => next_queue_id
       }}
    end)
  end

  defp normalize_watermark_target(v) when is_integer(v) and v >= 0,
    do: %{seq: v, queue_id: 0}

  defp normalize_watermark_target(%{} = m) do
    %{
      seq: non_neg_int(Map.get(m, :seq, Map.get(m, "seq"))),
      queue_id: non_neg_int(Map.get(m, :queue_id, Map.get(m, "queue_id")))
    }
  end

  defp normalize_watermark_target(_), do: %{seq: 0, queue_id: 0}

  defp merge_cutoff_maps(a, b) do
    Map.merge(filter_seq_map(a), filter_seq_map(b), fn _k, v1, v2 ->
      %{
        seq: max(v1.seq, v2.seq),
        queue_id: max(v1.queue_id, v2.queue_id)
      }
    end)
  end

  defp filter_seq_map(map) when is_map(map) do
    Enum.reduce(map, %{}, fn
      {k, v}, acc when is_binary(k) and k != "" and is_integer(v) and v >= 0 ->
        Map.put(acc, k, %{seq: v, queue_id: 0})

      {k, %{} = m}, acc when is_binary(k) and k != "" ->
        if Map.has_key?(m, :seq) or Map.has_key?(m, "seq") or Map.has_key?(m, :queue_id) or
             Map.has_key?(m, "queue_id") do
          Map.put(acc, k, normalize_watermark_target(m))
        else
          acc
        end

      _, acc ->
        acc
    end)
  end

  defp filter_seq_map(_), do: %{}

  defp live_agent_session_seqs(agent_id) when is_binary(agent_id) and agent_id != "" do
    case Ecto.Adapters.SQL.query(
           Repo,
           """
           SELECT session_id,
                  COALESCE(last_seq, 0),
                  GREATEST(COALESCE(next_queue_id, 1) - 1, COALESCE(queue_ack_id, 0), 0)
           FROM salix_sessions
           WHERE agent_id = $1 AND deleted_at IS NULL
           """,
           [agent_id],
           log: false
         ) do
      {:ok, %{rows: rows}} ->
        Map.new(rows, fn [sid, seq, qid] ->
          {sid, %{seq: non_neg_int(seq), queue_id: non_neg_int(qid)}}
        end)

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  end

  defp live_group_session_seqs(group_id, agent_ids) do
    agent_ids =
      agent_ids |> List.wrap() |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()

    prefix =
      case group_id do
        <<"grp1_", body::binary>> when body != "" -> "agt1_" <> body <> "_%"
        _ -> nil
      end

    query_res =
      cond do
        is_binary(prefix) and agent_ids != [] ->
          Ecto.Adapters.SQL.query(
            Repo,
            """
            SELECT agent_id,
                   session_id,
                   COALESCE(last_seq, 0),
                   GREATEST(COALESCE(next_queue_id, 1) - 1, COALESCE(queue_ack_id, 0), 0)
            FROM salix_sessions
            WHERE deleted_at IS NULL AND (agent_id = ANY($1) OR agent_id LIKE $2)
            """,
            [agent_ids, prefix],
            log: false
          )

        is_binary(prefix) ->
          Ecto.Adapters.SQL.query(
            Repo,
            """
            SELECT agent_id,
                   session_id,
                   COALESCE(last_seq, 0),
                   GREATEST(COALESCE(next_queue_id, 1) - 1, COALESCE(queue_ack_id, 0), 0)
            FROM salix_sessions
            WHERE deleted_at IS NULL AND agent_id LIKE $1
            """,
            [prefix],
            log: false
          )

        agent_ids != [] ->
          Ecto.Adapters.SQL.query(
            Repo,
            """
            SELECT agent_id,
                   session_id,
                   COALESCE(last_seq, 0),
                   GREATEST(COALESCE(next_queue_id, 1) - 1, COALESCE(queue_ack_id, 0), 0)
            FROM salix_sessions
            WHERE deleted_at IS NULL AND agent_id = ANY($1)
            """,
            [agent_ids],
            log: false
          )

        true ->
          {:ok, %{rows: []}}
      end

    case query_res do
      {:ok, %{rows: rows}} ->
        Enum.reduce(rows, %{}, fn [aid, sid, seq, qid], acc ->
          agent_map = Map.get(acc, aid, %{})
          prev = Map.get(agent_map, sid, %{seq: 0, queue_id: 0})

          merged = %{
            seq: max(prev.seq, non_neg_int(seq)),
            queue_id: max(prev.queue_id, non_neg_int(qid))
          }

          Map.put(acc, aid, Map.put(agent_map, sid, merged))
        end)

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  end

  @doc """
  Stable cursor-paginated recovery scan ordered by `group_id ASC` returning up
  to `limit` `(group_id, agent_id, session_id, pending_target_seq)` entries
  whose durable `pending_target_seq` is ahead of
  `max(scanned_through_seq, cutoff_seq)`, along with `next_cursor` (`nil` when
  exhausted).

  Accepts `after_cursor` as `nil`, a `group_id` string, or a composite cursor
  `%{group_id: group_id, agent_id: agent_id | nil, session_id: session_id | nil}`
  so both >`limit` sessions within one Group and >256 Groups are scanned cleanly
  without truncation.
  """
  @spec list_pending_consolidations(nil | String.t() | map(), pos_integer()) ::
          {:ok, [map()], map() | nil} | {:error, :condensed_workspace_unavailable}
  def list_pending_consolidations(after_cursor \\ nil, limit \\ 64)
      when is_integer(limit) and limit > 0 do
    {cursor_group, cursor_agent, cursor_session} = normalize_pending_cursor(after_cursor)
    row_batch_limit = max(limit + 1, 64)

    base_query =
      from(row in Row,
        where: fragment("? <> '{}'::jsonb", row.standing_memories),
        order_by: [asc: row.group_id],
        limit: ^row_batch_limit,
        select: {row.group_id, row.standing_memories}
      )

    query =
      cond do
        is_binary(cursor_group) and cursor_group != "" and is_binary(cursor_agent) ->
          from(row in base_query, where: row.group_id >= ^cursor_group)

        is_binary(cursor_group) and cursor_group != "" ->
          from(row in base_query, where: row.group_id > ^cursor_group)

        true ->
          base_query
      end

    rows = Repo.all(query)

    {collected, has_more_in_rows?} =
      Enum.reduce_while(rows, {[], false}, fn {group_id, standing_map}, {acc, _more} ->
        entries =
          group_id
          |> extract_pending_entries(standing_map)
          |> Enum.sort_by(&{&1.agent_id, &1.session_id})
          |> drop_through_cursor(group_id, cursor_group, cursor_agent, cursor_session)

        next = acc ++ entries

        if length(next) > limit do
          {:halt, {Enum.take(next, limit), true}}
        else
          {:cont, {next, false}}
        end
      end)

    next_cursor =
      cond do
        has_more_in_rows? ->
          last = List.last(collected)
          %{group_id: last.group_id, agent_id: last.agent_id, session_id: last.session_id}

        length(rows) == row_batch_limit ->
          {last_gid, _} = List.last(rows)
          %{group_id: last_gid, agent_id: nil, session_id: nil}

        true ->
          nil
      end

    {:ok, collected, next_cursor}
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, :condensed_workspace_unavailable}
  end

  defp normalize_pending_cursor(nil), do: {nil, nil, nil}
  defp normalize_pending_cursor(gid) when is_binary(gid), do: {gid, nil, nil}

  defp normalize_pending_cursor(%{group_id: gid} = map) when is_binary(gid) do
    {gid, Map.get(map, :agent_id), Map.get(map, :session_id)}
  end

  defp normalize_pending_cursor(_), do: {nil, nil, nil}

  defp drop_through_cursor(entries, group_id, cursor_group, cursor_agent, cursor_session)
       when is_binary(cursor_group) and group_id == cursor_group and is_binary(cursor_agent) and
              is_binary(cursor_session) do
    Enum.filter(entries, fn entry ->
      {entry.agent_id, entry.session_id} > {cursor_agent, cursor_session}
    end)
  end

  defp drop_through_cursor(entries, _group_id, _cursor_group, _cursor_agent, _cursor_session),
    do: entries

  defp extract_pending_entries(group_id, standing_map) when is_map(standing_map) do
    settings = (is_map(standing_map[@settings_key]) && standing_map[@settings_key]) || %{}

    if Map.get(settings, "enabled", true) == false do
      []
    else
      standing_map
      |> Enum.reject(fn {key, _val} -> reserved_key?(key) end)
      |> Enum.flat_map(fn {agent_id, part} ->
        cursors = (is_map(part) && is_map(part["cursors"]) && part["cursors"]) || %{}

        Enum.flat_map(cursors, fn {session_id, raw_cursor} ->
          cur = normalize_cursor(raw_cursor)
          floor_seq = max(cur["scanned_through_seq"], cur["cutoff_seq"])

          if cur["pending_target_seq"] > floor_seq do
            [
              %{
                group_id: group_id,
                agent_id: agent_id,
                session_id: session_id,
                pending_target_seq: cur["pending_target_seq"],
                scanned_through_seq: cur["scanned_through_seq"]
              }
            ]
          else
            []
          end
        end)
      end)
    end
  end

  defp extract_pending_entries(_group_id, _standing_map), do: []

  defp live_session_clear_seq(agent_id, session_id) do
    case Ecto.Adapters.SQL.query(
           Repo,
           """
           SELECT s.compacted_seq, s.context_revision, c.payload
           FROM salix_sessions s
           LEFT JOIN salix_session_contexts c
             ON c.agent_id = s.agent_id
            AND c.session_id = s.session_id
            AND c.context_revision = s.context_revision
           WHERE s.agent_id = $1 AND s.session_id = $2 AND s.deleted_at IS NULL
           """,
           [agent_id, session_id],
           log: false
         ) do
      {:ok, %{rows: [[compacted_seq, rev, payload]]}}
      when is_integer(rev) and is_binary(payload) ->
        decode_live_clear_seq(payload, compacted_seq)

      {:ok, %{rows: [[_compacted_seq, _rev, _payload]]}} ->
        {:error, :context_missing}

      {:ok, %{rows: []}} ->
        {:error, :session_missing}

      _ ->
        {:error, :condensed_workspace_unavailable}
    end
  rescue
    _ -> {:error, :condensed_workspace_unavailable}
  end

  defp decode_live_clear_seq(payload, compacted_seq) do
    ctx = :erlang.binary_to_term(payload, [:safe])

    if is_map(ctx) do
      raw_clear_seq = Map.get(ctx, :clear_seq, Map.get(ctx, "clear_seq"))

      clear_handover? =
        case Map.get(ctx, :handover, Map.get(ctx, "handover")) do
          %{"mode" => "clear"} -> true
          %{mode: "clear"} -> true
          _ -> false
        end

      seq =
        cond do
          is_integer(raw_clear_seq) and raw_clear_seq > 0 -> raw_clear_seq
          is_nil(raw_clear_seq) and clear_handover? -> non_neg_int(compacted_seq)
          true -> 0
        end

      {:ok, seq}
    else
      {:error, :invalid_context}
    end
  rescue
    _ -> {:error, :invalid_context}
  end

  defp infer_actor_origin(%{"kind" => "user"}), do: "owner"
  defp infer_actor_origin(%{"kind" => "owner"}), do: "owner"
  defp infer_actor_origin(%{"kind" => "agent"}), do: "agent"
  defp infer_actor_origin(_), do: "auto"
end
