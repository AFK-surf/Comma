defmodule SalixVerifiedKernel.Session.ArchivePublication do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{ArchiveMatch, Data, Effect}
  alias SalixVerifiedKernel.Session.Query.Storage, as: StorageQuery

  defp failed(reason), do: {nil, {:error, reason}}

  defp divergence(cursor) do
    first = List.first(cursor.remaining)
    failed({:segment_divergence, Data.get_in_map(first, :seq)})
  end

  defp object_request(cursor, operation, extra \\ []) do
    first = List.first(cursor.remaining)
    List.to_tuple([operation, cursor.agent, cursor.session, Data.get_in_map(first, :seq) | extra])
  end

  defp complete(cursor) do
    case cursor.entries do
      [] ->
        {nil, {:ok, :nothing_to_archive}}

      [last | _] ->
        through = Enum.at(Data.wrap(last), 1)

        event = %{
          "type" => "archive_advance",
          "session_id" => cursor.session,
          "archived_through" => through,
          "segments" => cursor.catalog ++ Enum.reverse(cursor.entries)
        }

        {nil, {:advance, event}}
    end
  end

  defp proceed(cursor) do
    case cursor.remaining do
      [] ->
        complete(cursor)

      [first | _] ->
        if Data.integer_value(Data.get_in_map(first, :seq)) > cursor.ceiling do
          complete(cursor)
        else
          {%{cursor | phase: :read}, object_request(cursor, :read_segment)}
        end
    end
  end

  def validate(records, previous \\ nil)
  def validate([], previous), do: not is_nil(previous)

  def validate([record | rest], previous) do
    case Data.get_in_map(record, :seq) do
      seq when is_integer(seq) ->
        seq > 0 and is_binary(Data.get_in_map(record, :kind)) and
          is_map(Data.get_in_map(record, :data)) and
          (is_nil(previous) or previous == seq - 1) and
          validate(rest, seq)

      _ ->
        false
    end
  end

  def cut(ceiling, line, records, bytes), do: cut_loop(ceiling, line, records, [], bytes)

  defp cut_loop(_ceiling, _line, [], selected, bytes),
    do: {:ok, {Enum.reverse(selected), bytes}}

  defp cut_loop(ceiling, line, [record | rest], selected, bytes) do
    if Data.integer_value(Data.get_in_map(record, :seq)) > ceiling do
      {:ok, {Enum.reverse(selected), bytes}}
    else
      raw = :erlang.term_to_binary(record, minor_version: 2)
      bytes = bytes + byte_size(raw)
      selected = [record | selected]

      if bytes >= line do
        {:ok, {Enum.reverse(selected), bytes}}
      else
        cut_loop(ceiling, line, rest, selected, bytes)
      end
    end
  end

  def entry(records, bytes) do
    first_seq = records |> List.first() |> Data.get_in_map(:seq)
    last_seq = records |> List.last() |> Data.get_in_map(:seq)
    msg_count = Enum.count(records, fn record -> Data.get_in_map(record, :kind) === "message" end)
    [first_seq, last_seq, msg_count, bytes]
  end

  def measured_entry(records) do
    bytes =
      Enum.reduce(records, 0, fn record, count ->
        count + byte_size(:erlang.term_to_binary(record, minor_version: 2))
      end)

    {:ok, entry(records, bytes)}
  end

  defp advance(cursor, records, catalog_entry) do
    proceed(%{
      cursor
      | remaining: Enum.drop(cursor.remaining, length(records)),
        entries: [catalog_entry | cursor.entries],
        phase: :read
    })
  end

  defp propose(cursor) do
    case cut(cursor.ceiling, cursor.line, cursor.remaining, 0) do
      {:error, reason} ->
        failed({:segment_encode_failed, reason})

      {:ok, {[], _}} ->
        complete(cursor)

      {:ok, {records, bytes}} ->
        body = :erlang.term_to_binary(records, minor_version: 2)

        {%{cursor | phase: {:create, records, entry(records, bytes)}},
         object_request(cursor, :create_segment, [body])}
    end
  end

  defp compare(cursor, records) do
    if not validate(records, nil) do
      divergence(cursor)
    else
      expected = Enum.take(cursor.remaining, length(records))
      {%{cursor | phase: {:compare, records}}, ArchiveMatch.request(records, expected)}
    end
  end

  def resume(cursor, result) do
    case cursor.phase do
      :read ->
        case result do
          {:ok, records} when is_list(records) -> compare(cursor, records)
          {:ok, _} -> divergence(cursor)
          {:error, :not_found} -> propose(cursor)
          :invalid_segment -> divergence(cursor)
          {:error, reason} -> failed({:segment_read_failed, reason})
          _ -> failed(:invalid_observation)
        end

      {:create, records, catalog_entry} ->
        case result do
          r when r in [:created, :landed] -> advance(cursor, records, catalog_entry)
          {:exists, landed} when is_list(landed) -> compare(cursor, landed)
          {:exists, _} -> divergence(cursor)
          :invalid_segment -> divergence(cursor)
          {:error, reason} -> failed({:segment_write_failed, reason})
          _ -> failed(:invalid_observation)
        end

      {:compare, records} ->
        expected = Enum.take(cursor.remaining, length(records))

        case Effect.run([{:ok, result}], fn -> ArchiveMatch.check(nil, {records, expected}) end) do
          {:ok, :ok} ->
            {:ok, catalog_entry} = measured_entry(records)
            advance(cursor, records, catalog_entry)

          {:ok, {:error, :segment_divergence}} ->
            divergence(cursor)

          {:ok, {:error, reason}} ->
            failed(reason)

          _ ->
            failed(:invalid_observation)
        end
    end
  end

  def start(state, line) when is_integer(line) do
    if line <= 0 do
      failed(:invalid_term)
    else
      case Effect.run([], fn -> StorageQuery.archive_window(state) end) do
        {:ok, {:ok, records, ceiling}} when is_list(records) and is_integer(ceiling) ->
          proceed(%{
            tag: :session_archive_cursor,
            agent: Data.get_in_map(state, :agent_id),
            session: Data.get_in_map(state, :session_id),
            remaining: records,
            ceiling: ceiling,
            line: line,
            catalog: Data.wrap(Data.default(Data.get_in_map(state, :segment_catalog), [])),
            entries: [],
            phase: :read
          })

        {:ok, {:error, reason}} ->
          failed(reason)

        {:raised, reason} ->
          failed(reason)

        _ ->
          failed(:invalid_term)
      end
    end
  end

  def start(_state, _args), do: failed(:invalid_term)

  def plan(state, {line, bytes}) when is_integer(line) and is_integer(bytes) do
    if line <= 0 or bytes < 0 do
      failed(:invalid_term)
    else
      case Effect.run([], fn -> StorageQuery.archive_window(state) end) do
        {:ok, {:ok, records, ceiling}} when is_list(records) and is_integer(ceiling) ->
          case cut(ceiling, line, records, bytes) do
            {:ok, {selected, total}} -> {nil, {:ok, length(selected), total}}
            {:error, reason} -> failed({:segment_encode_failed, reason})
          end

        {:ok, {:error, reason}} ->
          failed(reason)

        {:raised, reason} ->
          failed(reason)

        _ ->
          failed(:invalid_term)
      end
    end
  end

  def plan(_state, _args), do: failed(:invalid_term)

  def resident(current, operation, args) do
    case {operation, current} do
      {:start, state} when not is_nil(state) ->
        start(state, args)

      {:plan, state} when not is_nil(state) ->
        plan(state, args)

      {:resume, %{tag: :session_archive_cursor, line: line} = cursor} when line > 0 ->
        resume(cursor, args)

      _ ->
        failed(:invalid_term)
    end
  end
end
