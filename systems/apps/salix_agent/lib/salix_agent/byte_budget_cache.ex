defmodule SalixAgent.ByteBudgetCache do
  @moduledoc """
  A node-local cache under a byte budget that drops the least recently used
  entry first. It is for values that never change once they exist, so an entry
  stays correct for as long as it is kept and needs no invalidation.

  The owner names the table and creates it once (the application owns it).
  Two public ETS tables back it: `table` holds `{key, value, bytes, order}` and
  a byte total, and `table.Order` maps each order number to its key. There is
  no timer: newer entries push older ones out.
  """

  @bytes_key :bytes

  @doc "Creates the tables of the cache named `table`."
  @spec create(atom()) :: :ok
  def create(table) do
    SystemsRuntime.ETS.new(table, [:named_table, :public, :set, read_concurrency: true])
    SystemsRuntime.ETS.new(order(table), [:named_table, :public, :ordered_set])
    SystemsRuntime.ETS.insert(table, {@bytes_key, 0})
    :ok
  end

  @doc "The value kept for `key`, which becomes the most recently used."
  @spec lookup(atom(), term()) :: {:ok, term()} | :miss
  def lookup(table, key) do
    key = encode(key)

    case SystemsRuntime.ETS.lookup(table, key) do
      [{^key, value, _bytes, order}] ->
        touch(table, key, order)
        {:ok, value}

      [] ->
        :miss
    end
  end

  @doc """
  Keeps `value` under `key`, counted as `bytes`, then drops the least recently
  used entries until the total is within `max_bytes`. A value larger than a
  quarter of the budget is not kept, so one value cannot empty the cache.
  """
  @spec put(atom(), term(), term(), non_neg_integer(), non_neg_integer()) :: :ok
  def put(table, key, value, bytes, max_bytes) do
    if bytes <= div(max_bytes, 4) do
      key = encode(key)
      order = SystemsRuntime.Proc.unique_integer([:monotonic, :positive])

      if SystemsRuntime.ETS.insert_new(table, {key, value, bytes, order}) do
        SystemsRuntime.ETS.insert(order(table), {order, key})
        total = SystemsRuntime.ETS.update_counter(table, @bytes_key, bytes)
        evict(table, total, max_bytes)
      end
    end

    :ok
  end

  defp order(table), do: Module.concat(table, Order)

  # A literal key keeps match specs indexed, even for terms containing
  # match variables such as :_ or :"$1".
  defp encode(key), do: :erlang.term_to_binary(key, [:deterministic])

  # Publish the index before moving the entry. Cancellation can leave a
  # stale index for eviction to discard, but never an unindexed entry.
  defp touch(table, key, old) do
    new = SystemsRuntime.Proc.unique_integer([:monotonic, :positive])
    index = order(table)
    SystemsRuntime.ETS.insert(index, {new, key})

    moved =
      SystemsRuntime.ETS.select_replace(table, [
        {{key, :"$1", :"$2", old}, [], [{{key, :"$1", :"$2", new}}]}
      ])

    SystemsRuntime.ETS.delete(index, if(moved == 1, do: old, else: new))
  end

  defp evict(table, total, max_bytes) do
    if total > max_bytes do
      case SystemsRuntime.ETS.first(order(table)) do
        :"$end_of_table" ->
          :ok

        order ->
          evict(table, remove(table, order) || current_bytes(table), max_bytes)
      end
    else
      :ok
    end
  end

  # Keep the old index first until eviction or touch wins the same order.
  defp remove(table, order) do
    index = order(table)

    with [{^order, key}] <- SystemsRuntime.ETS.lookup(index, order) do
      bytes = SystemsRuntime.ETS.lookup_element(table, key, 3, 0)
      deleted = SystemsRuntime.ETS.select_delete(table, [{{key, :_, :_, order}, [], [true]}])
      SystemsRuntime.ETS.delete(index, order)
      if deleted == 1, do: SystemsRuntime.ETS.update_counter(table, @bytes_key, -bytes)
    else
      [] -> nil
    end
  end

  defp current_bytes(table), do: SystemsRuntime.ETS.lookup_element(table, @bytes_key, 2)
end
