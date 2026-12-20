defmodule SalixVerifiedKernel.Session.Records do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Queue}

  @spec kmax(term(), term()) :: term()
  def kmax(left, right), do: if(Data.greater?(right, left), do: right, else: left)

  @spec largest([term()], term()) :: term()
  def largest([], fallback), do: fallback

  def largest([first | rest], _fallback) do
    Enum.reduce(rest, first, fn y, acc -> if Data.greater?(acc, y), do: acc, else: y end)
  end

  @spec first_where([term()], (term() -> boolean())) :: term()
  def first_where([], _pred), do: nil

  def first_where([first | rest], pred) do
    if pred.(first), do: first, else: first_where(rest, pred)
  end

  @spec indexed([term()]) :: [{non_neg_integer(), term()}]
  def indexed(xs), do: Enum.with_index(xs, fn x, i -> {i, x} end)

  @spec tool_result_record?(term()) :: boolean()
  def tool_result_record?(record) when is_map(record) do
    Map.get(record, "kind") === "tool_result" or Map.get(record, :kind) === "tool_result"
  end

  def tool_result_record?(_record), do: false

  @spec rebuild_refs(map()) :: map()
  def rebuild_refs(state) do
    live = Queue.protected_refs(state)
    results = Data.as_list(Data.default(Data.field(state, :async_results), []))

    hot =
      Enum.reduce(results, %{}, fn record, acc ->
        ref = Queue.record_ref(record)

        if is_binary(ref) and Enum.any?(live, &(&1 === ref)) do
          Data.put(acc, ref, Map.get(record, "seq"))
        else
          acc
        end
      end)

    stored = Data.entries(Data.default(Data.field(state, :async_result_refs), %{}))

    archived =
      Enum.filter(stored, fn {k, seq} ->
        Enum.any?(live, &(&1 === k)) and is_integer(seq) and seq > 0
      end)

    Data.write!(state, async_result_refs: Data.merge(Map.new(archived), hot))
  end
end
