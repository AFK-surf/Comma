defmodule SalixAnalytics.TenantPurge do
  @moduledoc """
  Batched asynchronous ClickHouse purge for erased personal Salix tenants.

  Consumes `SalixStore.TenantPurgeQueue` rows produced by
  `Salix.Control.TenantErasure` (`pass >= 1`) and submits non-blocking
  `ALTER TABLE ... DELETE ... SETTINGS mutations_sync = 0` mutations across all
  non-billing ClickHouse tables while explicitly retaining the five statutory
  billing tables (`billing_charge_events`, `billing_source_events`,
  `fee_control_checks`, `storage_usage_events`, `vm_usage_events`).

  To avoid ClickHouse mutation storms and guarantee completeness against
  in-flight ETS/outbox flushes:
  1. Checks `system.mutations` (`is_done = 0`) before advancing or starting a
     batch; never stacks overlapping delete mutations.
  2. Advances previously `"running"` rows once their mutations drain, deleting
     any late PG `salix_llm_usage_hours` rows first:
     - `pass == 1` moves to `pass = 2` delayed by 15 minutes.
     - `pass >= 2` moves to `"completed"`.
  3. Claims up to `@default_batch_size` due `"pending"` rows (`pass >= 1`),
     inspects `system.tables` to skip tables not yet migrated, submits one
     batched delete per existing target table, and marks the batch `"running"`.
  """

  require Logger

  alias SalixStore.TenantPurgeQueue

  @default_table "salix_analytics.events"
  @default_batch_size 50
  @receive_timeout_ms 30_000

  # Statutory 7-year accounting & billing tables: NEVER mutated on account deletion.
  @retained_billing_tables ~w(
    billing_charge_events
    billing_source_events
    fee_control_checks
    storage_usage_events
    vm_usage_events
  )

  # Non-billing tenant-keyed ClickHouse tables purged via `WHERE tenant_id IN (...)`.
  @tenant_tables ~w(
    agent_event_archive
    agent_phase_events
    agent_run_events
    agent_run_events_v2
    feishu_messages
    lark_messages
    llm_attempt_events
    llm_call_events
    llm_call_events_v2
    qq_messages
    slack_message_event_triggers
    slack_message_metadata
    slack_message_payloads
    slack_message_pins
    slack_message_reaction_deltas
    slack_message_reactions
    slack_message_search_components
    slack_message_search_documents
    slack_messages
    slack_semantic_documents
    slack_semantic_files
    tool_call_events
    tool_call_events_v2
    trajectory_eval_events
  )

  # Non-billing agent-keyed ClickHouse tables in `cfg.database` (in addition to
  # `cfg.table`, which uses column `agent`).
  @agent_tables [
    {"agent_session_history", "agent_id"}
  ]

  @doc "Billing tables explicitly retained across account deletion."
  @spec retained_billing_tables() :: [String.t()]
  def retained_billing_tables, do: @retained_billing_tables

  @doc "Tenant-keyed ClickHouse tables purged on personal account deletion."
  @spec tenant_tables() :: [String.t()]
  def tenant_tables, do: @tenant_tables

  @doc "Agent-keyed ClickHouse tables (`{table, column}`) in the analytics database."
  @spec agent_tables() :: [{String.t(), String.t()}]
  def agent_tables, do: @agent_tables

  @doc """
  Runs one bounded reconciliation tick against ClickHouse and
  `salix_tenant_purge_queue`.

  Returns `{:ok, :disabled}` when ClickHouse is not configured.
  """
  @spec run_batch(keyword()) :: {:ok, :disabled | map()} | {:error, term()}
  def run_batch(opts \\ []) when is_list(opts) do
    case config(opts) do
      :disabled ->
        {:ok, :disabled}

      {:error, _} = error ->
        error

      {:ok, cfg} ->
        with {:ok, _} <- Application.ensure_all_started(:req),
             {:ok, mutation_state} <- check_active_delete_mutations(cfg) do
          case mutation_state do
            {:failed, details} ->
              now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
              summary = format_failed_mutations(details)
              _ = TenantPurgeQueue.record_running_error(summary, now: now)

              Logger.error("clickhouse tenant purge observed failed delete mutation",
                failed_count: length(details),
                tables: Enum.map(details, & &1["table"])
              )

              {:error, {:clickhouse_mutation_failed, details}}

            {:in_flight, pending_count} ->
              {:ok, %{status: :mutations_in_flight, pending: pending_count}}

            :idle ->
              reconcile_idle(cfg, opts)
          end
        end
    end
  end

  defp reconcile_idle(cfg, opts) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    batch_size = Keyword.get(opts, :batch_size, @default_batch_size)
    second_pass_delay = Keyword.get(opts, :second_pass_delay_seconds, 900)

    # 1. All previously submitted ClickHouse delete mutations have drained.
    #    Clean late PG `salix_llm_usage_hours` and advance `running` rows.
    running_entries = TenantPurgeQueue.running()

    with {:ok, advanced} <- finish_entries(running_entries, now, second_pass_delay) do
      due_entries = TenantPurgeQueue.due(now, batch_size)

      if due_entries == [] do
        {:ok, %{status: :idle, advanced: advanced, submitted_tenants: 0, submitted_mutations: 0}}
      else
        submit_due_batch(cfg, due_entries, advanced, now, second_pass_delay, opts)
      end
    end
  end

  defp finish_entries([], _now, _delay),
    do: {:ok, %{to_second_pass: 0, completed: 0, late_llm_hours_deleted: 0}}

  defp finish_entries(entries, now, delay) do
    tenant_ids = Enum.map(entries, & &1.tenant_id)

    with {:ok, deleted_hours} <- TenantPurgeQueue.delete_late_llm_usage_hours(tenant_ids),
         {:ok, counts} <-
           TenantPurgeQueue.advance_entries(entries,
             now: now,
             second_pass_delay_seconds: delay
           ) do
      {:ok, Map.put(counts, :late_llm_hours_deleted, deleted_hours)}
    end
  end

  defp submit_due_batch(cfg, due_entries, advanced, now, second_pass_delay, opts) do
    tenant_ids =
      due_entries
      |> Enum.map(& &1.tenant_id)
      |> Enum.filter(&valid_value?/1)
      |> Enum.uniq()
      |> Enum.sort()

    agent_ids =
      due_entries
      |> Enum.flat_map(&List.wrap(&1.agent_ids))
      |> Enum.filter(&valid_value?/1)
      |> Enum.uniq()
      |> Enum.sort()

    with {:ok, existing_tables} <- list_existing_tables(cfg),
         {:ok, submitted} <- submit_mutations(cfg, existing_tables, tenant_ids, agent_ids) do
      if submitted > 0 do
        with :ok <- TenantPurgeQueue.mark_running(tenant_ids, now: now) do
          {:ok,
           %{
             status: :submitted,
             advanced: advanced,
             submitted_tenants: length(tenant_ids),
             submitted_agents: length(agent_ids),
             submitted_mutations: submitted
           }}
        end
      else
        # No target ClickHouse tables exist in this deployment; still clear late
        # PG rows and advance the queue so rows never stall forever.
        with {:ok, extra_advanced} <- finish_entries(due_entries, now, second_pass_delay) do
          {:ok,
           %{
             status: :no_target_tables,
             advanced: merge_advanced(advanced, extra_advanced),
             submitted_tenants: length(tenant_ids),
             submitted_agents: length(agent_ids),
             submitted_mutations: 0
           }}
        end
      end
    else
      {:error, reason} ->
        _ =
          TenantPurgeQueue.record_batch_error(
            tenant_ids,
            inspect(reason),
            now: now,
            max_attempts: Keyword.get(opts, :max_attempts, 12)
          )

        {:error, reason}
    end
  end

  defp merge_advanced(a, b) do
    %{
      to_second_pass: a.to_second_pass + b.to_second_pass,
      completed: a.completed + b.completed,
      late_llm_hours_deleted: a.late_llm_hours_deleted + b.late_llm_hours_deleted
    }
  end

  defp check_active_delete_mutations(cfg) do
    dbs = target_databases(cfg)

    sql = """
    SELECT count() AS pending, countIf(latest_fail_reason != '') AS failed
    FROM system.mutations
    WHERE database IN (#{sql_tuple(dbs)})
      AND is_done = 0
      AND command LIKE 'DELETE %'
    FORMAT JSONEachRow
    """

    with {:ok, rows} <- query_json_rows(cfg, sql) do
      {pending, failed} =
        case rows do
          [%{"pending" => p, "failed" => f} | _] -> {to_int(p), to_int(f)}
          _ -> {0, 0}
        end

      cond do
        failed > 0 ->
          detail_sql = """
          SELECT database, table, mutation_id, latest_fail_reason
          FROM system.mutations
          WHERE database IN (#{sql_tuple(dbs)})
            AND is_done = 0
            AND command LIKE 'DELETE %'
            AND latest_fail_reason != ''
          LIMIT 5
          FORMAT JSONEachRow
          """

          case query_json_rows(cfg, detail_sql) do
            {:ok, details} -> {:ok, {:failed, details}}
            {:error, reason} -> {:error, reason}
          end

        pending > 0 ->
          {:ok, {:in_flight, pending}}

        true ->
          {:ok, :idle}
      end
    end
  end

  defp list_existing_tables(cfg) do
    dbs = target_databases(cfg)

    sql = """
    SELECT database, name
    FROM system.tables
    WHERE database IN (#{sql_tuple(dbs)})
    FORMAT JSONEachRow
    """

    with {:ok, rows} <- query_json_rows(cfg, sql) do
      set =
        rows
        |> Enum.reduce(MapSet.new(), fn
          %{"database" => db, "name" => name}, acc when is_binary(db) and is_binary(name) ->
            MapSet.put(acc, {db, name})

          _other, acc ->
            acc
        end)

      {:ok, set}
    end
  end

  defp submit_mutations(cfg, existing_tables, tenant_ids, agent_ids) do
    tenant_targets =
      if tenant_ids == [] do
        []
      else
        @tenant_tables
        |> Enum.filter(&MapSet.member?(existing_tables, {cfg.database, &1}))
        |> Enum.map(&{cfg.database, &1, "tenant_id", tenant_ids})
      end

    agent_targets =
      if agent_ids == [] do
        []
      else
        base_agent_tables =
          Enum.map(@agent_tables, fn {table, col} -> {cfg.database, table, col} end) ++
            [{cfg.events_database, cfg.events_table, "agent"}]

        base_agent_tables
        |> Enum.uniq()
        |> Enum.filter(fn {db, table, _col} -> MapSet.member?(existing_tables, {db, table}) end)
        |> Enum.map(fn {db, table, col} -> {db, table, col, agent_ids} end)
      end

    targets = tenant_targets ++ agent_targets

    Enum.reduce_while(targets, {:ok, 0}, fn {db, table, col, ids}, {:ok, count} ->
      sql =
        "ALTER TABLE #{db}.#{table} DELETE WHERE #{col} IN (#{sql_tuple(ids)}) SETTINGS mutations_sync = 0"

      case execute(cfg, sql) do
        {:ok, _body} ->
          {:cont, {:ok, count + 1}}

        {:error, reason} ->
          {:halt, {:error, {:clickhouse_delete_failed, "#{db}.#{table}", reason}}}
      end
    end)
  end

  defp target_databases(cfg) do
    [cfg.database, cfg.events_database] |> Enum.uniq() |> Enum.sort()
  end

  defp query_json_rows(cfg, sql) do
    with {:ok, body} <- execute(cfg, sql) do
      body
      |> to_string()
      |> String.split("\n", trim: true)
      |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
        case Jason.decode(line) do
          {:ok, %{"exception" => exc}} -> {:halt, {:error, {:clickhouse_exception, exc}}}
          {:ok, map} when is_map(map) -> {:cont, {:ok, [map | acc]}}
          {:ok, _other} -> {:halt, {:error, {:invalid_json_row, line}}}
          {:error, reason} -> {:halt, {:error, {:invalid_json_row, reason}}}
        end
      end)
      |> case do
        {:ok, rows} -> {:ok, Enum.reverse(rows)}
        error -> error
      end
    end
  end

  defp execute(cfg, sql) do
    case Req.post(cfg.base_url,
           params: [{"output_format_json_quote_64bit_integers", "0"}],
           body: sql,
           headers: headers(cfg),
           receive_timeout: @receive_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error, {:http, status, body |> to_string() |> String.slice(0, 300) |> String.trim()}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp headers(%{user: user, password: pass}) when is_binary(user) and user != "" do
    [{"x-clickhouse-user", user}, {"x-clickhouse-key", pass || ""}]
  end

  defp headers(_), do: []

  defp config(opts) do
    cfg = Keyword.merge(SystemsRuntime.get_env(:salix_analytics, :clickhouse, []), opts)
    base_url = cfg[:base_url]
    table = cfg[:table] || @default_table

    cond do
      not is_binary(base_url) or String.trim(base_url) == "" ->
        :disabled

      true ->
        with {:ok, {events_db, events_table}} <- parse_table(table) do
          database =
            case cfg[:database] do
              db when is_binary(db) and db != "" -> db
              _ -> events_db
            end

          if valid_identifier?(database) do
            {:ok,
             %{
               base_url: base_url,
               database: database,
               events_database: events_db,
               events_table: events_table,
               user: cfg[:user],
               password: cfg[:password]
             }}
          else
            {:error, {:invalid_database, database}}
          end
        end
    end
  end

  defp parse_table(table) when is_binary(table) do
    case String.split(table, ".", parts: 2) do
      [db, name] ->
        if valid_identifier?(db) and valid_identifier?(name) do
          {:ok, {db, name}}
        else
          {:error, {:invalid_table, table}}
        end

      _ ->
        {:error, {:invalid_table, table}}
    end
  end

  defp parse_table(table), do: {:error, {:invalid_table, table}}

  defp valid_identifier?(value) when is_binary(value),
    do: Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, value)

  defp valid_identifier?(_), do: false

  defp valid_value?(value) when is_binary(value) and value != "",
    do: not String.contains?(value, <<0>>)

  defp valid_value?(_), do: false

  defp sql_tuple(values), do: Enum.map_join(values, ",", &sql_string/1)

  defp sql_string(value) do
    escaped = value |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")
    "'" <> escaped <> "'"
  end

  defp format_failed_mutations(details) do
    summary =
      Enum.map_join(details, "; ", fn row ->
        "#{row["database"]}.#{row["table"]}(#{row["mutation_id"]}): #{row["latest_fail_reason"]}"
      end)

    "clickhouse_mutation_failed: " <> summary
  end

  defp to_int(v) when is_integer(v), do: v

  defp to_int(v) when is_binary(v) do
    case Integer.parse(v) do
      {int, ""} -> int
      _ -> 0
    end
  end

  defp to_int(_), do: 0
end
