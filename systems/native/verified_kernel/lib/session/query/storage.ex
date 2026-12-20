defmodule SalixVerifiedKernel.Session.Query.Storage do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, StorageDelta}

  defp status_text(value), do: Data.string_chars!(Data.default(value, ""))

  defp key_of({key, _}), do: key
  defp key_of(_), do: Effect.fail(:invalid_term)

  def terminal_results_from_backup(state) do
    calls = Data.entries(Data.default(Data.field(state, :async_tool_calls), %{}))

    terminal =
      Enum.filter(calls, fn {_id, call} ->
        status = status_text(Data.access!(call, "status"))
        status in ["completed", "failed", "cancelled"]
      end)

    messages = Data.as_list(Data.default(Data.field(state, :messages), []))
    boundary = Data.default(Data.field(state, :compacted_through), 0)

    covered =
      Enum.filter(messages, fn message ->
        id = Data.alias_val(message, :id, "id")
        Data.at_most?(Data.default(id, 0), boundary)
      end)

    events = Data.as_list(Data.default(Data.field(state, :events), []))
    start_seq = length(covered) + length(events) + 1

    keyed =
      Enum.map(terminal, fn {id, call} ->
        when_at = Data.default(Data.access!(call, "completed_at"), 0)
        {{when_at, id}, {id, call}}
      end)

    ordered =
      keyed
      |> Data.sorted_by(&key_of/1)
      |> Enum.flat_map(fn
        {_, value} -> [value]
        _ -> []
      end)

    ordered
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {{id, call}, idx} -> [{id, call, idx + start_seq}]
      _ -> []
    end)
  end

  def window_records(state) do
    messages = collect_window(state, :messages, :seq, "message")
    events = collect_window(state, :events, "seq", "fact")
    results = collect_window(state, :async_results, "seq", "async_result")
    Data.sorted_by(messages ++ events ++ results, fn record -> Data.get_in_map(record, :seq) end)
  end

  defp collect_window(state, field_name, seq_key, default_kind) do
    records = Data.as_list(Data.default(Data.field(state, field_name), []))

    Enum.flat_map(records, fn record ->
      seq = Data.access!(record, seq_key)

      kind =
        if field_name == :async_results do
          Data.default(Data.get_in_map(record, "kind"), default_kind)
        else
          default_kind
        end

      if not is_integer(seq) or not is_binary(kind) do
        []
      else
        data = record |> Data.remove(:seq) |> Data.remove("seq") |> Data.stringify()
        [%{seq: seq, kind: kind, data: data}]
      end
    end)
  end

  def archive_window(state) do
    through = Data.default(Data.field(state, :archived_through), 0)
    ceiling = Data.default(Data.field(state, :last_seq), 0)

    records =
      state
      |> window_records()
      |> Enum.filter(fn record -> Data.greater?(Data.get_in_map(record, :seq), through) end)

    first = Data.add(through, 1)

    checked =
      Enum.reduce_while(records, first, fn record, expected ->
        seq = Data.get_in_map(record, :seq)

        if seq != expected do
          {:halt, {:error, {:window_seq_gap, expected, seq}}}
        else
          {:cont, Data.add(expected, 1)}
        end
      end)

    case checked do
      {:error, _} = err -> err
      _ -> {:ok, records, ceiling}
    end
  end

  def table do
    [
      {"input_identity_keys",
       fn _state, args ->
         args
         |> Data.as_list()
         |> Enum.map(fn event -> StorageDelta.identity_groups(Data.shallow_stringify(event)) end)
         |> List.flatten()
       end},
      {"terminal_results_from_backup", fn state, _ -> terminal_results_from_backup(state) end},
      {"archive_window_records", fn state, _ -> window_records(state) end},
      {"archive_window", fn state, _ -> archive_window(state) end}
    ]
  end
end
