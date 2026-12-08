defmodule SalixStore.TenantPurgeQueue do
  @moduledoc """
  Durable handoff queue from Salix personal tenant erasure (`Salix.Control.TenantErasure`)
  to batched asynchronous ClickHouse purge (`SalixAnalytics.TenantPurge`).

  Lifecycle:
  - `pass = 0, status = "pending"`: Salix PG/S3 erasure (primary pass and delayed
    second-pass sweep) is still in progress (`phase1_completed_at` and
    incremental `agent_ids` are recorded here before `salix_agents` rows are
    deleted). ClickHouse purge ignores `pass = 0` rows.
  - `pass = 1, status = "pending"`: Salix primary and delayed second-pass
    erasure finished; ready for ClickHouse Pass 1 batched `ALTER TABLE ... DELETE`.
  - `pass = 1, status = "running"`: Pass 1 ClickHouse mutations submitted; waiting
    for `system.mutations` (`is_done = 0`) to drain.
  - `pass = 2, status = "pending"`: Pass 1 drained and late PG
    `salix_llm_usage_hours` cleared; delayed 15 minutes before Pass 2 to catch
    in-flight ETS/outbox flushes.
  - `pass = 2, status = "running"`: Pass 2 ClickHouse mutations submitted.
  - `pass = 2, status = "completed"`: Pass 2 drained and final PG
    `salix_llm_usage_hours` cleared.
  - `status = "failed"`: Terminal erasure or ClickHouse purge failure recorded
    with `last_error` for operator inspection and retry.
  """

  use Ecto.Schema
  import Ecto.Query

  alias SalixStore.Repo

  @primary_key {:tenant_id, :string, autogenerate: false}
  @timestamps_opts [
    type: :utc_datetime_usec,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  @default_second_pass_delay_seconds 900
  @default_max_attempts 12
  @pg_statement_timeout_ms 5_000
  @pg_lock_timeout_ms 500

  schema "salix_tenant_purge_queue" do
    field(:agent_ids, {:array, :string}, default: [])
    field(:status, :string, default: "pending")
    field(:pass, :integer, default: 1)
    field(:attempts, :integer, default: 0)
    field(:next_attempt_at, :utc_datetime_usec)
    field(:phase1_completed_at, :utc_datetime_usec)
    field(:last_error, :string)
    field(:completed_at, :utc_datetime_usec)

    timestamps()
  end

  @doc """
  Idempotently records `tenant_id` and merges `agent_ids` into the purge queue.

  Options:
  - `:ready` (default `true`): when `false`, inserts with `pass = 0` so
    ClickHouse purge waits until Salix primary and delayed second-pass PG/S3
    erasure both complete and call `enqueue(tenant_id, [], ready: true)`.
  - `:now` / `:next_attempt_at`: clock overrides for deterministic tests.
  """
  @spec enqueue(String.t(), [String.t()], keyword()) :: :ok | {:error, term()}
  def enqueue(tenant_id, agent_ids \\ [], opts \\ [])

  def enqueue(tenant_id, agent_ids, opts)
      when is_binary(tenant_id) and tenant_id != "" and is_list(agent_ids) and is_list(opts) do
    ids =
      agent_ids
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.sort()

    ready? = Keyword.get(opts, :ready, true)
    initial_pass = if ready?, do: 1, else: 0
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    next_at = Keyword.get(opts, :next_attempt_at, now)

    Repo.query!(
      """
      INSERT INTO salix_tenant_purge_queue
        (tenant_id, agent_ids, status, pass, attempts, next_attempt_at, inserted_at, updated_at)
      VALUES ($1, $2, 'pending', $3, 0, $4, $5, $5)
      ON CONFLICT (tenant_id) DO UPDATE
      SET agent_ids = ARRAY(
            SELECT DISTINCT x
            FROM unnest(salix_tenant_purge_queue.agent_ids || EXCLUDED.agent_ids) AS x
            ORDER BY x
          ),
          pass = CASE
            WHEN $6 AND salix_tenant_purge_queue.pass = 0 THEN 1
            WHEN NOT $6 AND salix_tenant_purge_queue.status = 'completed' AND
                 NOT (salix_tenant_purge_queue.agent_ids @> EXCLUDED.agent_ids)
            THEN 0
            WHEN salix_tenant_purge_queue.status = 'running' AND
                 salix_tenant_purge_queue.pass >= 2 AND
                 NOT (salix_tenant_purge_queue.agent_ids @> EXCLUDED.agent_ids)
            THEN 1
            WHEN $6 AND salix_tenant_purge_queue.status = 'completed' AND
                 NOT (salix_tenant_purge_queue.agent_ids @> EXCLUDED.agent_ids)
            THEN 2
            ELSE salix_tenant_purge_queue.pass
          END,
          status = CASE
            WHEN salix_tenant_purge_queue.status = 'running' THEN 'running'
            WHEN salix_tenant_purge_queue.status = 'failed' THEN 'pending'
            WHEN $6 AND salix_tenant_purge_queue.pass = 0 THEN 'pending'
            WHEN salix_tenant_purge_queue.status = 'completed' AND
                 NOT (salix_tenant_purge_queue.agent_ids @> EXCLUDED.agent_ids)
            THEN 'pending'
            ELSE salix_tenant_purge_queue.status
          END,
          completed_at = CASE
            WHEN salix_tenant_purge_queue.status = 'completed' AND
                 NOT (salix_tenant_purge_queue.agent_ids @> EXCLUDED.agent_ids)
            THEN NULL
            ELSE salix_tenant_purge_queue.completed_at
          END,
          last_error = CASE
            WHEN salix_tenant_purge_queue.status = 'failed' THEN NULL
            ELSE salix_tenant_purge_queue.last_error
          END,
          next_attempt_at = CASE
            WHEN salix_tenant_purge_queue.status = 'running' THEN salix_tenant_purge_queue.next_attempt_at
            WHEN salix_tenant_purge_queue.status = 'failed' THEN EXCLUDED.next_attempt_at
            WHEN $6 AND salix_tenant_purge_queue.pass = 0 THEN EXCLUDED.next_attempt_at
            WHEN $6 AND salix_tenant_purge_queue.status = 'completed' AND
                 NOT (salix_tenant_purge_queue.agent_ids @> EXCLUDED.agent_ids)
            THEN EXCLUDED.next_attempt_at
            ELSE salix_tenant_purge_queue.next_attempt_at
          END,
          updated_at = EXCLUDED.updated_at
      """,
      [tenant_id, ids, initial_pass, next_at, now, ready?]
    )

    :ok
  rescue
    exception -> {:error, {:purge_queue_failed, exception.__struct__}}
  end

  @doc "Fetches one queued entry by `tenant_id`."
  def get(tenant_id) when is_binary(tenant_id), do: Repo.get(__MODULE__, tenant_id)

  @doc "Returns true once Phase 1 live-surface & external teardown completed for `tenant_id`."
  @spec phase1_completed?(String.t()) :: boolean()
  def phase1_completed?(tenant_id) when is_binary(tenant_id) and tenant_id != "" do
    case get(tenant_id) do
      %__MODULE__{phase1_completed_at: %DateTime{}} -> true
      _ -> false
    end
  end

  def phase1_completed?(_tenant_id), do: false

  @doc """
  Durably marks Phase 1 complete for `tenant_id` so subsequent snooze steps skip
  it. Inserts with `pass = 0` so ClickHouse purge waits until full Salix erasure
  marks the row ready.
  """
  @spec mark_phase1_completed(String.t(), keyword()) :: :ok | {:error, term()}
  def mark_phase1_completed(tenant_id, opts \\ [])

  def mark_phase1_completed(tenant_id, opts)
      when is_binary(tenant_id) and tenant_id != "" and is_list(opts) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)

    Repo.query!(
      """
      INSERT INTO salix_tenant_purge_queue
        (tenant_id, agent_ids, status, pass, attempts, next_attempt_at, phase1_completed_at, inserted_at, updated_at)
      VALUES ($1, '{}', 'pending', 0, 0, $2, $2, $2, $2)
      ON CONFLICT (tenant_id) DO UPDATE
      SET phase1_completed_at = COALESCE(salix_tenant_purge_queue.phase1_completed_at, EXCLUDED.phase1_completed_at),
          updated_at = EXCLUDED.updated_at
      """,
      [tenant_id, now]
    )

    :ok
  rescue
    exception -> {:error, {:purge_queue_failed, exception.__struct__}}
  end

  @doc "Durably records a terminal erasure or purge failure for `tenant_id`."
  @spec mark_failed(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def mark_failed(tenant_id, reason, opts \\ [])

  def mark_failed(tenant_id, reason, opts)
      when is_binary(tenant_id) and tenant_id != "" and is_list(opts) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    error_text = reason |> to_string() |> String.slice(0, 500)

    Repo.query!(
      """
      INSERT INTO salix_tenant_purge_queue
        (tenant_id, agent_ids, status, pass, attempts, next_attempt_at, last_error, inserted_at, updated_at)
      VALUES ($1, '{}', 'failed', 0, 1, $2, $3, $2, $2)
      ON CONFLICT (tenant_id) DO UPDATE
      SET status = 'failed',
          attempts = salix_tenant_purge_queue.attempts + 1,
          last_error = EXCLUDED.last_error,
          updated_at = EXCLUDED.updated_at
      """,
      [tenant_id, now, error_text]
    )

    :ok
  rescue
    exception -> {:error, {:purge_queue_failed, exception.__struct__}}
  end

  @doc "Lists up to `limit` ready (`pass >= 1`) due pending entries ordered by `next_attempt_at`."
  def due(now \\ SystemsClock.utc_now(), limit \\ 100)
      when is_integer(limit) and limit in 1..500 do
    from(q in __MODULE__,
      where: q.status == "pending" and q.pass >= 1 and q.next_attempt_at <= ^now,
      order_by: [asc: q.next_attempt_at, asc: q.tenant_id],
      limit: ^limit
    )
    |> Repo.all()
  end

  @doc "Lists entries whose ClickHouse mutations have been submitted and are awaiting completion."
  def running(limit \\ 500) when is_integer(limit) and limit in 1..1_000 do
    from(q in __MODULE__,
      where: q.status == "running" and q.pass >= 1,
      order_by: [asc: q.tenant_id],
      limit: ^limit
    )
    |> Repo.all()
  end

  @doc "Marks a submitted batch of `tenant_ids` as `running` while ClickHouse executes mutations."
  @spec mark_running([String.t()], keyword()) :: :ok | {:error, term()}
  def mark_running(tenant_ids, opts \\ [])

  def mark_running([], _opts), do: :ok

  def mark_running(tenant_ids, opts) when is_list(tenant_ids) and is_list(opts) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)

    from(q in __MODULE__,
      where: q.tenant_id in ^tenant_ids and q.status == "pending" and q.pass >= 1
    )
    |> Repo.update_all(set: [status: "running", last_error: nil, updated_at: now])

    :ok
  rescue
    exception -> {:error, {:purge_queue_failed, exception.__struct__}}
  end

  @doc """
  Advances completed ClickHouse purge entries:
  - `pass == 1` moves to `pass = 2, status = "pending"` delayed by
    `:second_pass_delay_seconds` (default 900s = 15 minutes).
  - `pass >= 2` moves to `status = "completed", completed_at = now`.
  """
  @spec advance_entries([%__MODULE__{}], keyword()) ::
          {:ok, %{to_second_pass: non_neg_integer(), completed: non_neg_integer()}}
          | {:error, term()}
  def advance_entries(entries, opts \\ [])

  def advance_entries([], _opts), do: {:ok, %{to_second_pass: 0, completed: 0}}

  def advance_entries(entries, opts) when is_list(entries) and is_list(opts) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)

    delay =
      Keyword.get(opts, :second_pass_delay_seconds, @default_second_pass_delay_seconds)

    next_at = DateTime.add(now, delay, :second)

    pass1_ids = entries |> Enum.filter(&(&1.pass == 1)) |> Enum.map(& &1.tenant_id)
    pass2_ids = entries |> Enum.filter(&(&1.pass >= 2)) |> Enum.map(& &1.tenant_id)

    case Repo.transaction(
           fn ->
             Repo.query!("SET LOCAL statement_timeout = '#{@pg_statement_timeout_ms}ms'")
             Repo.query!("SET LOCAL lock_timeout = '#{@pg_lock_timeout_ms}ms'")

             {p1_count, _} =
               if pass1_ids == [] do
                 {0, nil}
               else
                 from(q in __MODULE__,
                   where: q.tenant_id in ^pass1_ids and q.status in ["pending", "running"]
                 )
                 |> Repo.update_all(
                   set: [
                     pass: 2,
                     status: "pending",
                     next_attempt_at: next_at,
                     last_error: nil,
                     updated_at: now
                   ]
                 )
               end

             {p2_count, _} =
               if pass2_ids == [] do
                 {0, nil}
               else
                 from(q in __MODULE__,
                   where: q.tenant_id in ^pass2_ids and q.status in ["pending", "running"]
                 )
                 |> Repo.update_all(
                   set: [
                     status: "completed",
                     completed_at: now,
                     last_error: nil,
                     updated_at: now
                   ]
                 )
               end

             %{to_second_pass: p1_count, completed: p2_count}
           end,
           timeout: @pg_statement_timeout_ms + 5_000
         ) do
      {:ok, counts} -> {:ok, counts}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Records a batch ClickHouse submission failure for `tenant_ids`, incrementing
  `attempts`, applying bounded backoff, and marking `"failed"` once
  `attempts >= max_attempts`.
  """
  @spec record_batch_error([String.t()], String.t(), keyword()) :: :ok | {:error, term()}
  def record_batch_error(tenant_ids, reason, opts \\ [])

  def record_batch_error([], _reason, _opts), do: :ok

  def record_batch_error(tenant_ids, reason, opts) when is_list(tenant_ids) and is_list(opts) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    max_attempts = Keyword.get(opts, :max_attempts, @default_max_attempts)
    error_text = reason |> to_string() |> String.slice(0, 500)

    Repo.query!(
      """
      UPDATE salix_tenant_purge_queue
      SET attempts = attempts + 1,
          status = CASE
            WHEN attempts + 1 >= $2 THEN 'failed'
            ELSE 'pending'
          END,
          last_error = $3,
          next_attempt_at = $4::timestamp + make_interval(secs => LEAST(3600, (60 * POWER(2, LEAST(attempts, 6)))::integer)),
          updated_at = $4::timestamp
      WHERE tenant_id = ANY($1) AND status IN ('pending', 'running')
      """,
      [tenant_ids, max_attempts, error_text, now]
    )

    :ok
  rescue
    exception -> {:error, {:purge_queue_failed, exception.__struct__}}
  end

  @doc """
  Records a ClickHouse mutation failure summary on all currently `"running"`
  queue rows (keeping `status = "running"` so rows never advance past a failed
  mutation while making the stall visible in the queue table).
  """
  @spec record_running_error(String.t(), keyword()) :: :ok | {:error, term()}
  def record_running_error(reason, opts \\ []) when is_list(opts) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    error_text = reason |> to_string() |> String.slice(0, 500)

    from(q in __MODULE__, where: q.status == "running" and q.pass >= 1)
    |> Repo.update_all(set: [last_error: error_text, updated_at: now])

    :ok
  rescue
    exception -> {:error, {:purge_queue_failed, exception.__struct__}}
  end

  @doc """
  Deletes any late PG `salix_llm_usage_hours` rows flushed from in-flight ETS
  counters after primary Salix PG erasure completed.
  """
  @spec delete_late_llm_usage_hours([String.t()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def delete_late_llm_usage_hours([]), do: {:ok, 0}

  def delete_late_llm_usage_hours(tenant_ids) when is_list(tenant_ids) do
    case Repo.transaction(
           fn ->
             Repo.query!("SET LOCAL statement_timeout = '#{@pg_statement_timeout_ms}ms'")
             Repo.query!("SET LOCAL lock_timeout = '#{@pg_lock_timeout_ms}ms'")

             %{num_rows: count} =
               Repo.query!(
                 "DELETE FROM salix_llm_usage_hours WHERE tenant_id = ANY($1)",
                 [tenant_ids]
               )

             count
           end,
           timeout: @pg_statement_timeout_ms + 5_000
         ) do
      {:ok, count} -> {:ok, count}
      {:error, reason} -> {:error, reason}
    end
  end
end
