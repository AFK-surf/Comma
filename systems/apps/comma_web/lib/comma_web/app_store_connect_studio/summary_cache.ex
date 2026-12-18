defmodule CommaWeb.AppStoreConnectStudio.SummaryCache do
  @moduledoc """
  ETS-backed short-TTL cache for App Store Connect Studio New Tab summary
  snapshots, keyed by `{tenant_id, group_id, app_id}`.

  Bounded eviction: when the table reaches `@max_entries` (`500`), expired
  entries are purged first; if still at or above capacity, the oldest 10%
  (by `expires_at`) are evicted rather than clearing the entire table.
  """

  use SystemsRuntime.Server

  @table :asc_studio_summary_cache
  @max_entries 500

  def start_link(opts), do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  def max_entries, do: @max_entries

  @impl true
  def init(_opts) do
    ensure_table()
    {:ok, %{}}
  end

  @doc "Return `{:ok, snapshot}` if a non-expired entry exists for `key`, else `:miss`."
  @spec get({String.t(), String.t(), String.t()}) :: {:ok, map()} | :miss
  def get(key) do
    if :ets.whereis(@table) != :undefined do
      now = SystemsClock.monotonic_time(:millisecond)

      case :ets.lookup(@table, key) do
        [{^key, expires_at, snapshot}] when expires_at > now ->
          {:ok, snapshot}

        [{^key, _expired, _snapshot}] ->
          :ets.delete(@table, key)
          :miss

        [] ->
          :miss
      end
    else
      :miss
    end
  end

  @doc "Store `snapshot` under `key` for `ttl_ms` clock milliseconds."
  @spec put({String.t(), String.t(), String.t()}, map(), pos_integer()) :: :ok
  def put(key, snapshot, ttl_ms) when is_map(snapshot) and is_integer(ttl_ms) and ttl_ms > 0 do
    if :ets.whereis(@table) != :undefined do
      now = SystemsClock.monotonic_time(:millisecond)
      maybe_evict(now, key)
      :ets.insert(@table, {key, now + ttl_ms, snapshot})
    end

    :ok
  end

  @doc "Invalidate all cached app summaries for a workspace scope (`tenant_id`, `group_id`)."
  @spec invalidate_scope(String.t(), String.t()) :: :ok
  def invalidate_scope(tenant_id, group_id) do
    if :ets.whereis(@table) != :undefined do
      :ets.match_delete(@table, {{tenant_id, group_id, :_}, :_, :_})
    end

    :ok
  end

  @doc "Invalidate all cached app summaries for a tenant (`tenant_id`)."
  @spec invalidate_tenant(String.t()) :: :ok
  def invalidate_tenant(tenant_id) do
    if :ets.whereis(@table) != :undefined do
      :ets.match_delete(@table, {{tenant_id, :_, :_}, :_, :_})
    end

    :ok
  end

  @doc "Current number of cached entries."
  @spec size() :: non_neg_integer()
  def size do
    if :ets.whereis(@table) != :undefined, do: :ets.info(@table, :size), else: 0
  end

  @doc "Clear all cached entries (used by tests)."
  @spec clear() :: :ok
  def clear do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_all_objects(@table)
    end

    :ok
  end

  # ---- Bounded eviction ----

  defp maybe_evict(now, incoming_key) do
    if :ets.info(@table, :size) >= @max_entries and not :ets.member(@table, incoming_key) do
      # Step 1: purge expired entries first
      :ets.select_delete(@table, [{{:_, :"$1", :_}, [{:"=<", :"$1", now}], [true]}])

      # Step 2: if still at capacity, evict the oldest 10% by expires_at
      current_size = :ets.info(@table, :size)

      if current_size >= @max_entries do
        evict_count = max(1, div(@max_entries, 10))

        @table
        |> :ets.tab2list()
        |> Enum.sort_by(fn {_k, expires_at, _snap} -> expires_at end, :asc)
        |> Enum.take(evict_count)
        |> Enum.each(fn {k, _exp, _snap} -> :ets.delete(@table, k) end)
      end
    end
  end

  defp ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  end
end
