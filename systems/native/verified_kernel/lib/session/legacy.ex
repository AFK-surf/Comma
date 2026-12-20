defmodule SalixVerifiedKernel.Session.Legacy do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Activity, Data, Effect, Records}

  @spec timestamp_of(term()) :: term()
  def timestamp_of(value), do: if(is_integer(value), do: value, else: 0)

  defp lookups(stamped, refs) do
    messages =
      Enum.reduce(stamped, [], fn {_seq, entry}, acc ->
        case entry do
          {:message, record} ->
            atom_seq = Data.access!(record, :result_seq)
            text_seq = Data.access!(record, "result_seq")
            acc = if is_integer(atom_seq), do: acc ++ [atom_seq], else: acc
            if is_integer(text_seq), do: acc ++ [text_seq], else: acc

          _ ->
            acc
        end
      end)

    messages ++ refs
  end

  @spec migrate_format1(map()) :: {:ok, map()} | {:error, {:legacy_normalization_failed, term()}}
  def migrate_format1(state) do
    if Data.field(state, :storage_format) !== 1, do: Effect.fail(:function_clause, [])
    messages = Data.as_list(Data.default(Data.field(state, :messages), []))
    events = Data.as_list(Data.default(Data.field(state, :events), []))
    boundary = Data.default(Data.field(state, :compacted_through), 0)

    covered =
      Enum.filter(messages, fn m ->
        Data.at_most?(Data.default(Data.access!(m, :id), 0), boundary)
      end)

    live =
      Enum.filter(messages, fn m ->
        not Data.at_most?(Data.default(Data.access!(m, :id), 0), boundary)
      end)

    covered_keyed =
      Enum.map(Records.indexed(covered), fn {idx, m} ->
        {{timestamp_of(Data.access!(m, :created_at)), 0, idx}, {:message, m}}
      end)

    fact_keyed =
      Enum.map(Records.indexed(events), fn {idx, e} ->
        {{timestamp_of(Data.access!(e, "created_at")), 1, idx}, {:fact, e}}
      end)

    first =
      (covered_keyed ++ fact_keyed)
      |> Enum.sort_by(&elem(&1, 0), &Data.at_most?/2)
      |> Enum.map(&elem(&1, 1))

    calls = Data.entries(Data.default(Data.field(state, :async_tool_calls), %{}))

    terminal? = fn {_k, v} ->
      Data.access!(v, "status") in ["completed", "failed", "cancelled"]
    end

    terminated = Enum.filter(calls, terminal?)
    running = Enum.reject(calls, terminal?)

    legacy_results =
      Enum.map(terminated, fn {k, v} ->
        v |> Data.put("tool_call_id", k) |> Data.put("kind", "async_result")
      end)

    stored = Data.as_list(Data.default(Data.field(state, :async_results), []))

    result_keyed =
      Enum.map(Records.indexed(stored ++ legacy_results), fn {idx, r} ->
        when_ts =
          Data.default(
            Data.access!(r, "completed_at"),
            Data.default(Data.access!(r, "stored_at_ms"), 0)
          )

        owner = Data.default(Data.access!(r, "tool_call_id"), "")
        {{when_ts, owner, idx}, r}
      end)

    results =
      result_keyed
      |> Enum.sort_by(&elem(&1, 0), &Data.at_most?/2)
      |> Enum.map(fn {_, r} -> {:result, r} end)

    live_sorted = Enum.sort_by(live, &Data.default(Data.access!(&1, :id), 0), &Data.at_most?/2)
    ordered = first ++ results ++ Enum.map(live_sorted, &{:message, &1})
    stamped = Enum.map(Records.indexed(ordered), fn {idx, item} -> {idx + 1, item} end)

    old_seqs =
      Enum.reduce(stamped, [], fn {_seq, {_kind, record}}, acc ->
        old = Data.alias_val(record, :seq, "seq")
        if is_integer(old), do: acc ++ [old], else: acc
      end)

    if length(Data.uniq(old_seqs)) != length(old_seqs) do
      {:error, {:legacy_normalization_failed, :duplicate_legacy_seq}}
    else
      remap =
        Enum.reduce(stamped, %{}, fn {new_seq, {_kind, record}}, acc ->
          old = Data.alias_val(record, :seq, "seq")
          if is_integer(old), do: Data.put(acc, old, new_seq), else: acc
        end)

      stored_refs = Data.entries(Data.default(Data.field(state, :async_result_refs), %{}))
      pending = lookups(stamped, Enum.map(stored_refs, &elem(&1, 1)))

      case Enum.find(pending, fn seq -> not Map.has_key?(remap, seq) end) do
        seq when seq !== nil ->
          {:error, {:legacy_normalization_failed, {:missing_legacy_reference, seq}}}

        nil ->
          finish_migration(
            state,
            events,
            boundary,
            first,
            results,
            ordered,
            stamped,
            remap,
            stored_refs,
            running
          )
      end
    end
  end

  defp finish_migration(
         state,
         events,
         boundary,
         first,
         results,
         ordered,
         stamped,
         remap,
         stored_refs,
         running
       ) do
    {msgs, facts, records} =
      Enum.reduce(stamped, {[], [], []}, fn {new_seq, item}, {ms, fs, rs} ->
        case item do
          {:message, record} ->
            record = Data.put(record, :seq, new_seq)
            atom_seq = Data.access!(record, :result_seq)

            record =
              if is_integer(atom_seq),
                do: Data.put(record, :result_seq, Map.get(remap, atom_seq)),
                else: record

            text_seq = Data.access!(record, "result_seq")

            record =
              if is_integer(text_seq),
                do: Data.put(record, "result_seq", Map.get(remap, text_seq)),
                else: record

            {ms ++ [record], fs, rs}

          {:fact, record} ->
            {ms, fs ++ [Data.put(record, "seq", new_seq)], rs}

          {:result, record} ->
            {ms, fs, rs ++ [Data.put(record, "seq", new_seq)]}
        end
      end)

    refs = Map.new(stored_refs, fn {k, old} -> {k, Map.get(remap, old)} end)

    derived =
      Enum.reduce(events, %{}, fn fact, acc ->
        if Data.access!(fact, "kind") !== "session_compact_result" do
          acc
        else
          owner = Data.access!(fact, "source_message_id")
          if owner === nil, do: acc, else: Data.put(acc, owner, fact)
        end
      end)

    stored_streak = Data.field(state, :llm_failure_streak)

    streak =
      if Data.truthy?(stored_streak) do
        stored_streak
      else
        count = Activity.failure_count(state)
        hwm = Data.sub(Data.default(Data.field(state, :next_message_id), 1), 1)
        term? = Activity.terminal_failure?(state)
        %{"count" => count, "hwm" => hwm, "terminal" => term?}
      end

    stored_recovery = Data.field(state, :last_compaction_recovery)

    recovery =
      if Data.truthy?(stored_recovery) do
        stored_recovery
      else
        Records.first_where(Enum.reverse(events), fn fact ->
          Data.access!(fact, "kind") === "compaction_recovery"
        end)
      end

    merged = Data.merge(derived, Data.default(Data.field(state, :compact_results), %{}))
    new_compacted_seq = length(first) + length(results)
    stored_clear_floor = Data.default(Map.get(state, :clear_floor), 0)
    handover = Map.get(state, :handover)

    clear_handover? =
      is_map(handover) and
        (Map.get(handover, "mode") === "clear" or Map.get(handover, :mode) === "clear")

    eff_clear_floor =
      cond do
        is_integer(stored_clear_floor) and stored_clear_floor > 0 -> stored_clear_floor
        clear_handover? and is_integer(boundary) and boundary > 0 -> boundary
        true -> 0
      end

    new_clear_seq =
      cond do
        eff_clear_floor <= 0 ->
          0

        is_integer(boundary) and eff_clear_floor >= boundary ->
          new_compacted_seq

        true ->
          Enum.reduce(msgs, 0, fn m, acc ->
            mid = Map.get(m, :id)
            mseq = Map.get(m, :seq)

            if is_integer(mid) and is_integer(mseq) and mid <= eff_clear_floor do
              max(acc, mseq)
            else
              acc
            end
          end)
      end

    next =
      Data.write!(state,
        storage_format: 3,
        messages: msgs,
        events: facts,
        async_results: records,
        async_tool_calls: Map.new(running),
        async_result_refs: refs,
        last_seq: length(ordered),
        compacted_seq: new_compacted_seq,
        clear_floor: eff_clear_floor,
        clear_seq: new_clear_seq,
        archived_through: 0,
        archive_chunks: [],
        segment_catalog: [],
        llm_failure_streak: streak,
        last_compaction_recovery: recovery,
        compact_results: merged
      )

    {:ok, Records.rebuild_refs(next)}
  end
end
