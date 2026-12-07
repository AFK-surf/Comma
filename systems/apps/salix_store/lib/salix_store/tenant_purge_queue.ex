defmodule SalixStore.TenantPurgeQueue do
  @moduledoc """
  Durable queue of erased personal Salix tenants and their former `agent_id`s
  awaiting batched asynchronous ClickHouse purge.

  Personal tenant erasure records each deleted tenant's `agent_id`s here before
  removing `salix_agents` rows so ClickHouse tables keyed only by `agent_id`
  (such as `agent_session_history`) remain purgeable after PG erasure completes.
  """

  use Ecto.Schema
  import Ecto.Query

  alias SalixStore.Repo

  @primary_key {:tenant_id, :string, autogenerate: false}
  @timestamps_opts [
    type: :utc_datetime_usec,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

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
  If a row already exists (e.g. a second-pass or concurrent erasure), new
  `agent_ids` are unioned without losing previously captured IDs and the row is
  kept or re-armed as `"pending"`.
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

    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    next_at = Keyword.get(opts, :next_attempt_at, now)

    Repo.query!(
      """
      INSERT INTO salix_tenant_purge_queue
        (tenant_id, agent_ids, status, pass, attempts, next_attempt_at, inserted_at, updated_at)
      VALUES ($1, $2, 'pending', 1, 0, $3, $4, $4)
      ON CONFLICT (tenant_id) DO UPDATE
      SET agent_ids = ARRAY(
            SELECT DISTINCT x
            FROM unnest(salix_tenant_purge_queue.agent_ids || EXCLUDED.agent_ids) AS x
            ORDER BY x
          ),
          status = CASE
            WHEN salix_tenant_purge_queue.status = 'failed' THEN 'pending'
            WHEN salix_tenant_purge_queue.status = 'completed' AND
                 NOT (salix_tenant_purge_queue.agent_ids @> EXCLUDED.agent_ids)
            THEN 'pending'
            ELSE salix_tenant_purge_queue.status
          END,
          last_error = CASE
            WHEN salix_tenant_purge_queue.status = 'failed' THEN NULL
            ELSE salix_tenant_purge_queue.last_error
          END,
          next_attempt_at = LEAST(salix_tenant_purge_queue.next_attempt_at, EXCLUDED.next_attempt_at),
          updated_at = EXCLUDED.updated_at
      """,
      [tenant_id, ids, next_at, now]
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

  @doc "Durably marks Phase 1 complete for `tenant_id` so subsequent snooze steps skip it."
  @spec mark_phase1_completed(String.t(), keyword()) :: :ok | {:error, term()}
  def mark_phase1_completed(tenant_id, opts \\ [])

  def mark_phase1_completed(tenant_id, opts)
      when is_binary(tenant_id) and tenant_id != "" and is_list(opts) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)

    Repo.query!(
      """
      INSERT INTO salix_tenant_purge_queue
        (tenant_id, agent_ids, status, pass, attempts, next_attempt_at, phase1_completed_at, inserted_at, updated_at)
      VALUES ($1, '{}', 'pending', 1, 0, $2, $2, $2, $2)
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

  @doc "Durably records a terminal erasure failure for `tenant_id` so operators can inspect and retry."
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
      VALUES ($1, '{}', 'failed', 1, 1, $2, $3, $2, $2)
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

  @doc "Lists up to `limit` due pending entries ordered by `next_attempt_at`."
  def due(now \\ SystemsClock.utc_now(), limit \\ 100)
      when is_integer(limit) and limit in 1..500 do
    from(q in __MODULE__,
      where: q.status == "pending" and q.next_attempt_at <= ^now,
      order_by: [asc: q.next_attempt_at, asc: q.tenant_id],
      limit: ^limit
    )
    |> Repo.all()
  end
end
