defmodule SalixVerifiedKernel.Session.History do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Async, Data, Effect, Ops, Queue, TranscriptCore}

  @stored_result_fields [
    "result_ref",
    "tool_call_id",
    "tool_name",
    "result_json",
    "result_sha256",
    "result_bytes",
    "result_chars",
    "status",
    "is_error",
    "stored_at_ms"
  ]

  @spec compacted_sequence(map(), term(), term()) :: number()
  def compacted_sequence(state, through, pinned) do
    candidate =
      if is_integer(pinned) do
        pinned
      else
        found =
          Data.enum_find(Data.default(Data.field(state, :messages), []), fn message ->
            if Data.greater?(Data.default(Data.access!(message, :id), 0), through) do
              is_integer(Data.access!(message, :seq))
            else
              false
            end
          end)

        cond do
          is_map(found) and Map.has_key?(found, :seq) ->
            Data.sub(Map.get(found, :seq), 1)

          found === nil ->
            Data.default(Data.field(state, :last_seq), 0)

          true ->
            Effect.fail(:case_clause, [found])
        end
      end

    floored = Data.maximum(candidate, Data.default(Data.field(state, :compacted_seq), 0))
    Data.minimum(floored, Data.default(Data.field(state, :last_seq), 0))
  end

  @spec prune_compact_results(map()) :: map()
  def prune_compact_results(state) do
    results = Data.default(Data.field(state, :compact_results), %{})
    pairs = Data.entries(results)

    if pairs == [] do
      state
    else
      manual = Enum.reject(pairs, fn {k, _v} -> is_integer(k) end)
      keyed = Enum.filter(pairs, fn {k, _v} -> is_integer(k) end)
      through = Data.default(Data.field(state, :compacted_through), 0)
      kept = Enum.filter(keyed, fn {k, _v} -> Data.greater?(k, through) end)

      sorted =
        manual
        |> Enum.map(fn {k, v} -> {k, v} end)
        |> Enum.sort_by(
          fn {_k, fact} ->
            seq = Data.event(fact, "seq")
            created = Data.event(fact, "created_at")
            Data.default(seq, Data.default(created, 0))
          end,
          fn a, b -> Data.at_most?(b, a) end
        )

      recent = Enum.take(sorted, 8)
      result = Enum.reduce(kept ++ recent, %{}, fn {k, v}, acc -> Map.put(acc, k, v) end)
      Data.write!(state, compact_results: result)
    end
  end

  @spec recompute_context(map()) :: map()
  def recompute_context(state) do
    Data.write!(state, live_context_bytes: TranscriptCore.recompute_bytes(state))
  end

  @spec history_compaction(map(), map(), boolean()) :: map()
  def history_compaction(state, event, provider?) do
    baseline = Data.event(event, "summary_sequence")

    if is_integer(baseline) and
         Data.at_most?(baseline, Data.default(Data.field(state, :summary_sequence), 0)) do
      state
    else
      through =
        Data.default(
          Data.event(event, "compacted_through"),
          Data.field(state, :compacted_through)
        )

      provider_record =
        if provider? do
          selected =
            Data.select(event, [
              "provider",
              "protocol",
              "strategy",
              "items",
              "compacted_through",
              "created_at"
            ])

          selected =
            if Map.has_key?(selected, "strategy"),
              do: selected,
              else: Map.put(selected, "strategy", "openai_responses")

          Data.present(selected)
        else
          nil
        end

      summary =
        if provider?,
          do: nil,
          else: Data.default(Data.event(event, "summary"), Data.field(state, :summary))

      sequence =
        if Data.truthy?(baseline),
          do: baseline,
          else: Data.add(Data.field(state, :summary_sequence), 1)

      compacted =
        Data.write!(state,
          summary_sequence: sequence,
          compacted_through: through,
          compacted_seq: compacted_sequence(state, through, Data.event(event, "compacted_seq")),
          summary: summary,
          provider_compaction: provider_record,
          compaction_failure: nil,
          handover: nil
        )

      timed =
        if provider? do
          activity =
            Data.default(Data.event(event, "created_at"), Data.field(state, :last_activity_at))

          Data.write!(compacted, last_activity_at: Ops.metadata_seconds(activity))
        else
          compacted
        end

      timed
      |> Queue.prune_result_refs()
      |> prune_compact_results()
      |> recompute_context()
    end
  end

  @spec clear_preamble?(term()) :: boolean()
  def clear_preamble?(preamble) when is_map(preamble) do
    Map.get(preamble, "mode") === "clear" or Map.get(preamble, :mode) === "clear"
  end

  def clear_preamble?(_preamble), do: false

  @spec next_clear_watermark(term(), term(), boolean()) :: integer() | term()
  def next_clear_watermark(current, candidate, clear?) do
    base = Data.default(current, 0)

    if clear? and is_integer(candidate) do
      floor = if is_integer(base), do: base, else: 0
      max(floor, candidate)
    else
      base
    end
  end

  @spec history_handover(map(), map()) :: map()
  def history_handover(state, event) do
    generation = Data.event(event, "summary_sequence")
    prev_through = Data.default(Data.field(state, :compacted_through), 0)
    raw_through = Data.event(event, "compacted_through")
    raw_seq = Data.event(event, "compacted_seq")

    cond do
      not is_integer(generation) ->
        state

      Data.at_most?(generation, Data.default(Data.field(state, :summary_sequence), 0)) ->
        state

      not is_integer(raw_through) or not is_integer(raw_seq) ->
        state

      not is_integer(prev_through) or not (raw_through > prev_through) ->
        state

      true ->
        found =
          Data.enum_find(Data.default(Data.field(state, :messages), []), fn message ->
            id = Data.access!(message, :id)
            is_integer(id) and id == raw_through
          end)

        prev_seq = Data.default(Data.field(state, :compacted_seq), 0)
        expected_seq = compacted_sequence(state, raw_through, nil)

        cond do
          found === nil ->
            state

          not is_integer(expected_seq) or raw_seq != expected_seq ->
            state

          is_integer(prev_seq) and raw_seq < prev_seq ->
            state

          true ->
            preamble = Data.event(event, "handover")
            clear? = clear_preamble?(preamble)
            cur_clear_floor = Data.default(Data.field(state, :clear_floor), 0)
            cur_clear_seq = Data.default(Data.field(state, :clear_seq), 0)

            handed =
              Data.write!(state,
                summary_sequence: generation,
                compacted_through: raw_through,
                compacted_seq: raw_seq,
                clear_floor: next_clear_watermark(cur_clear_floor, raw_through, clear?),
                clear_seq: next_clear_watermark(cur_clear_seq, raw_seq, clear?),
                summary: nil,
                provider_compaction: nil,
                compaction_failure: nil,
                handover: if(is_map(preamble), do: preamble, else: %{})
              )

            handed
            |> Queue.prune_result_refs()
            |> prune_compact_results()
            |> recompute_context()
        end
    end
  end

  @spec compact_result(map(), map()) :: map()
  def compact_result(state, event) do
    base =
      event
      |> Data.select(["source_message_id", "status", "reason", "created_at"])
      |> Map.put("kind", "session_compact_result")
      |> Data.present()

    seq = Data.add(Data.default(Data.field(state, :last_seq), 0), 1)
    fact = Map.put(base, "seq", seq)
    results = Data.default(Data.field(state, :compact_results), %{})
    id = Data.event(fact, "source_message_id")
    next_results = if id === nil, do: results, else: Data.put(results, id, fact)
    events = Data.append(Data.default(Data.field(state, :events), []), [fact])
    activity = Data.default(Data.event(event, "created_at"), Data.field(state, :last_activity_at))

    state
    |> Data.write!(
      events: events,
      last_seq: seq,
      llm_failure_streak: nil,
      compact_results: next_results,
      last_activity_at: Ops.metadata_seconds(activity)
    )
    |> prune_compact_results()
  end

  @spec valid_segment?(term()) :: boolean()
  def valid_segment?([first, last, messages, uncomp])
      when is_integer(first) and is_integer(last) and is_integer(messages) and is_integer(uncomp) do
    first > 0 and last >= first and messages >= 0 and messages <= last - first + 1 and uncomp > 0
  end

  def valid_segment?(_entry), do: false

  @spec archive_advance(map(), map()) :: map()
  def archive_advance(state, event) do
    through = Data.event(event, "archived_through")
    segments = Data.event(event, "segments")

    cond do
      not is_list(segments) or not is_integer(through) ->
        state

      not Data.greater?(through, Data.default(Data.field(state, :archived_through), 0)) ->
        state

      not Data.at_most?(through, Data.default(Data.field(state, :last_seq), 0)) ->
        state

      true ->
        released =
          min(through, Data.integer_value(Data.default(Map.get(state, :compacted_seq), 0)))

        catalog =
          segments
          |> Enum.filter(&valid_segment?/1)
          |> Enum.sort_by(&List.first(Data.wrap(&1)), &Data.at_most?/2)

        messages =
          state
          |> Data.field(:messages)
          |> Data.default([])
          |> Data.enum_map(& &1)
          |> Enum.filter(fn message ->
            seq = Data.access!(message, :seq)
            if is_integer(seq), do: Data.greater?(seq, released), else: true
          end)

        events =
          state
          |> Data.field(:events)
          |> Data.default([])
          |> Data.enum_map(& &1)
          |> Enum.filter(fn fact ->
            seq = Data.event(fact, "seq")
            if is_integer(seq), do: Data.greater?(seq, released), else: true
          end)

        results =
          state
          |> Data.field(:async_results)
          |> Data.default([])
          |> Data.enum_map(& &1)
          |> Enum.filter(fn record -> Data.greater?(Data.event(record, "seq"), released) end)

        state
        |> Data.write!(
          archived_through: through,
          segment_catalog: catalog,
          messages: messages,
          events: events,
          async_results: results
        )
        |> Queue.prune_result_refs()
        |> recompute_context()
    end
  end

  @spec valid_stored_result?(map()) :: boolean()
  def valid_stored_result?(event) do
    json = Data.event(event, "result_json")
    bytes = Data.event(event, "result_bytes")
    chars = Data.event(event, "result_chars")
    hash = Data.event(event, "result_sha256")
    time = Data.event(event, "stored_at_ms")
    status = Data.event(event, "status")
    call_id = Data.event(event, "tool_call_id")
    tool_name = Data.event(event, "tool_name")

    Data.valid_id?(Data.event(event, "session_id"), "ses1") and
      Data.valid_id?(Data.event(event, "result_ref"), "trf1") and
      is_binary(call_id) and not Data.missing?(call_id) and String.valid?(call_id) and
      is_binary(tool_name) and not Data.missing?(tool_name) and String.valid?(tool_name) and
      is_binary(json) and String.valid?(json) and
      bytes === byte_size(json) and
      chars === String.length(json) and
      is_binary(hash) and byte_size(hash) == 64 and
      hash === Data.hex(Data.sha256(json)) and
      is_binary(status) and String.valid?(status) and not Data.missing?(status) and
      is_boolean(Data.event(event, "is_error")) and
      is_integer(time) and time >= 0
  end

  @spec stored_result(map(), map()) :: map()
  def stored_result(state, event) do
    if not valid_stored_result?(event) do
      state
    else
      ref = Data.event(event, "result_ref")

      if Async.resolve_result(state, ref) !== :not_found do
        state
      else
        base = Data.select(event, @stored_result_fields)
        seq = Data.add(Data.default(Data.field(state, :last_seq), 0), 1)
        record = base |> Map.put("kind", "tool_result") |> Map.put("seq", seq)
        results = Data.append(Data.default(Data.field(state, :async_results), []), [record])
        refs = Data.put(Data.default(Data.field(state, :async_result_refs), %{}), ref, seq)

        Data.write!(state,
          async_results: results,
          async_result_refs: refs,
          last_seq: seq,
          last_activity_at: div(Data.integer_value(Data.event(event, "stored_at_ms")), 1000)
        )
      end
    end
  end

  @spec stored_result_requests(map(), [term()]) :: [term()]
  def stored_result_requests(state, events) do
    events
    |> Enum.reduce([], fn raw, requests ->
      event = Data.shallow_stringify(raw)

      if Map.get(event, "type") !== "tool_result_stored" do
        requests
      else
        ref = Map.get(event, "result_ref")

        case Async.resolve_result(state, ref) do
          {:archived, seq} -> [{ref, seq} | requests]
          _ -> requests
        end
      end
    end)
    |> Enum.reverse()
    |> Data.uniq()
  end

  @spec validate_stored_results(map(), term(), [term()], map()) :: :ok | {:error, atom()}
  def validate_stored_results(state, facts, events, seen \\ %{})
  def validate_stored_results(_state, _facts, [], _seen), do: :ok

  def validate_stored_results(state, facts, [raw | rest], seen) do
    event = Data.shallow_stringify(raw)
    kind = Map.get(event, "type")

    cond do
      kind in ["tool_result_stored", :tool_result_stored] and
          Map.get(event, "session_id") !== Data.field(state, :session_id) ->
        {:error, :session_id_mismatch}

      kind !== "tool_result_stored" ->
        validate_stored_results(state, facts, rest, seen)

      true ->
        ref = Map.get(event, "result_ref")

        resolved =
          if Map.has_key?(seen, ref),
            do: {:seen, Map.get(seen, ref)},
            else: Async.resolve_result(state, ref)

        existing =
          case resolved do
            {:ok, record} ->
              if Map.get(record, "kind") !== "tool_result",
                do: {:error, :tool_result_ref_conflict},
                else: record

            {:archived, seq} ->
              found =
                facts
                |> Data.wrap()
                |> Enum.find(fn
                  {key, position, _rec} -> key === ref and position === seq
                  _ -> false
                end)

              case found do
                {_, _, record} ->
                  if Map.get(record, "kind") === "tool_result",
                    do: record,
                    else: {:error, :tool_result_ref_conflict}

                nil ->
                  {:error, :not_found}
              end

            {:seen, record} ->
              record

            _ ->
              nil
          end

        case existing do
          {:error, _} = err ->
            err

          nil ->
            validate_stored_results(state, facts, rest, Map.put(seen, ref, event))

          record ->
            if Data.select(Data.shallow_stringify(record), @stored_result_fields) !==
                 Data.select(event, @stored_result_fields) do
              {:error, :tool_result_ref_conflict}
            else
              validate_stored_results(state, facts, rest, Map.put(seen, ref, record))
            end
        end
    end
  end

  @spec record_admission_table() :: SalixVerifiedKernel.Session.Ops.op_table()
  def record_admission_table do
    [
      {"stored_result_requests",
       fn state, args -> stored_result_requests(state, Data.as_list(args)) end},
      {"validate_stored_results",
       fn state, args ->
         case args do
           {events, facts} when is_list(events) -> validate_stored_results(state, facts, events)
           _ -> Effect.fail(:function_clause, [])
         end
       end}
    ]
  end
end
