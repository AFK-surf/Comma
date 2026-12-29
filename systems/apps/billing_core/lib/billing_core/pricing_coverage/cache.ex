defmodule BillingCore.PricingCoverage.Cache do
  @moduledoc """
  Bounded ETS cache for `BillingCore.PricingCoverage` active catalog lookups.

  Uses `SystemsClock.monotonic_time(:millisecond)` for deterministic TTL expiry
  and bounds memory to `@max_entries` entries.
  """

  use SystemsRuntime.Server

  @table __MODULE__
  @max_entries 2_048

  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)
  end

  @spec get(term(), integer()) :: {:ok, term()} | :miss
  def get(key, now_ms \\ SystemsClock.monotonic_time(:millisecond)) when is_integer(now_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        :miss

      _ref ->
        case :ets.lookup(@table, key) do
          [{^key, value, expires_at}] when expires_at > now_ms ->
            {:ok, value}

          [{^key, _value, _expires_at}] ->
            :ets.delete(@table, key)
            :miss

          [] ->
            :miss
        end
    end
  rescue
    ArgumentError -> :miss
  end

  @spec put(term(), term(), integer()) :: :ok
  def put(key, value, ttl_ms) when is_integer(ttl_ms) and ttl_ms > 0 do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _ref ->
        if :ets.info(@table, :size) >= @max_entries do
          :ets.delete_all_objects(@table)
        end

        expires_at = SystemsClock.monotonic_time(:millisecond) + ttl_ms
        :ets.insert(@table, {key, value, expires_at})
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  def put(_key, _value, _ttl_ms), do: :ok

  @spec delete(term()) :: :ok
  def delete(key) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _ref ->
        :ets.delete(@table, key)
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @spec clear() :: :ok
  def clear do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _ref ->
        :ets.delete_all_objects(@table)
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(_opts) do
    table =
      case :ets.whereis(@table) do
        :undefined -> :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
        ref -> ref
      end

    {:ok, %{table: table}}
  end
end
