defmodule SalixAgent.SessionHistory.Source do
  @moduledoc "Bounded original-history reads from one PG body-location snapshot."
  alias SalixAgent.InternalSessionStore.PG

  def read(agent, session), do: PG.history_info(agent, session)

  def page(agent, %{session_id: session, last_seq: target}, after_seq) do
    with {:ok, records} <- PG.history_page(agent, session, after_seq, target) do
      seqs = Enum.map(records, & &1.seq)
      expected = if records == [], do: [], else: Enum.to_list((after_seq + 1)..List.last(seqs))

      if seqs == expected and (records != [] or after_seq >= target),
        do: {:ok, records},
        else: {:error, :source_gap}
    end
  end

  @doc """
  Newest-first scan of the records in (low, high] that sort below `before`
  ({seq, part}). `select` turns one record into its
  documents, newest part first. The scan stops
  at `limit` documents or, once it has read one page, at `deadline`. Returns
  {:ok, documents, resume}: resume is the {seq, 0} to continue below when the
  deadline stopped it, else nil.
  """
  def scan(agent, state, {low, high}, {seq, part} = before, select, limit, deadline) do
    top = min(high, if(part > 0, do: seq, else: seq - 1))
    scan_down(agent, state, low, top, before, {select, limit, deadline}, [])
  end

  defp scan_down(_agent, _state, low, top, _before, _scope, acc) when top <= low,
    do: {:ok, acc, nil}

  defp scan_down(agent, state, low, top, before, {select, limit, deadline} = scope, acc) do
    with {:ok, [_ | _] = records} <- tail_page(agent, state, low, top) do
      {acc, full} =
        Enum.reduce_while(records, {acc, false}, fn record, {acc, _} ->
          acc = acc ++ Enum.filter(select.(record), &({&1["seq"], &1["part"]} < before))
          if length(acc) >= limit, do: {:halt, {acc, true}}, else: {:cont, {acc, false}}
        end)

      next = List.last(records).seq - 1

      cond do
        full or next <= low -> {:ok, acc, nil}
        SystemsClock.monotonic_time(:millisecond) >= deadline -> {:ok, acc, {next + 1, 0}}
        true -> scan_down(agent, state, low, next, before, scope, acc)
      end
    else
      {:ok, []} -> {:ok, acc, nil}
      error -> error
    end
  end

  # One newest-first page that must hold every seq from its top down.
  def tail_page(agent, %{session_id: session}, low, top) do
    with {:ok, {ceiling, records}} <- PG.history_tail_page(agent, session, low, top) do
      seqs = Enum.map(records, & &1.seq)
      expected = if records == [], do: [], else: Enum.to_list(ceiling..List.last(seqs)//-1)

      if seqs == expected and (records != [] or ceiling <= low),
        do: {:ok, records},
        else: {:error, :source_gap}
    end
  end

  def record(agent, %{session_id: session}, seq) when is_integer(seq) and seq > 0 do
    with {:ok, records} <- PG.history_page(agent, session, seq - 1, seq) do
      case records do
        [%{seq: ^seq} = record] -> {:ok, record}
        [] -> {:error, :not_found}
      end
    end
  end
end
