defmodule SalixVerifiedKernel.Session.Fork do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, Legacy, Lifecycle, Ops, Queue, Records}

  defp private_standing_memory?(message) do
    mtype = Data.alias_val(message, :type, "type")
    rtype = Data.alias_val(message, :runtime_message_type, "runtime_message_type")

    cond do
      mtype === "private_standing_memory" ->
        true

      rtype === "private_standing_memory" ->
        true

      true ->
        hidden = Data.alias_val(message, :do_not_send_to_llm, "do_not_send_to_llm")

        is_map(hidden) and
          Data.alias_val(hidden, :runtime_message_type, "runtime_message_type") ===
            "private_standing_memory"
    end
  end

  @spec window_messages(map(), term()) :: [map()]
  def window_messages(source, max_id) do
    compacted = Data.default(Data.field(source, :compacted_seq), 0)
    messages = Data.as_list(Data.default(Data.field(source, :messages), []))

    Enum.filter(messages, fn message ->
      seq = Data.access!(message, :seq)

      cond do
        private_standing_memory?(message) -> false
        not is_integer(seq) -> false
        not Data.greater?(seq, compacted) -> false
        not is_integer(max_id) -> true
        true -> Data.at_most?(Data.default(Data.access!(message, :id), 0), max_id)
      end
    end)
  end

  @spec copy_compaction?(map(), term()) :: boolean()
  def copy_compaction?(source, max_id) do
    through = Data.default(Data.field(source, :compacted_through), 0)

    cond do
      not Data.greater?(through, 0) -> false
      is_integer(max_id) and Data.greater?(through, max_id) -> false
      true -> true
    end
  end

  @spec fork_last_ack(term(), term()) :: term()
  def fork_last_ack(last_ack, max_id) do
    base = Data.default(last_ack, 0)
    if is_integer(max_id), do: Data.minimum(base, max_id), else: base
  end

  @spec next_message_id([term()]) :: term()
  def next_message_id(messages) do
    ids =
      Enum.map(messages, fn message ->
        Data.default(Data.access!(message, :id), Data.default(Data.access!(message, "id"), 0))
      end)

    Records.kmax(Data.add(Records.largest(ids, 0), 1), 1)
  end

  @spec fork_dedupe([term()]) :: MapSet.t()
  def fork_dedupe(messages) do
    keys =
      Enum.reduce(messages, [], fn message, acc ->
        if not is_map(message) do
          acc
        else
          acc ++
            [
              Data.access!(message, :source_message_id),
              Data.access!(message, "source_message_id"),
              Data.access!(message, :dedupe_key),
              Data.access!(message, "dedupe_key"),
              Data.access!(message, :runtime_message_id),
              Data.access!(message, "runtime_message_id")
            ]
        end
      end)

    kept = keys |> Enum.reject(&Data.missing?/1) |> Data.uniq()
    %{__struct__: MapSet, map: Map.new(kept, fn k -> {k, []} end)}
  end

  @spec selected_refs(map(), [map()], boolean(), [term()]) :: [term()]
  def selected_refs(source, window_msgs, copy?, known) do
    message_refs =
      Enum.reduce(window_msgs, [], fn message, acc ->
        Enum.reverse(Queue.refs_in_message(message)) ++ acc
      end)

    summary = Data.field(source, :summary)

    summary_refs =
      if not copy? do
        []
      else
        case summary do
          bytes when is_binary(bytes) ->
            Enum.filter(known, fn
              needle when is_binary(needle) -> Data.contains_bytes?(bytes, needle)
              _ -> false
            end)

          _ ->
            []
        end
      end

    Data.uniq(Enum.reverse(message_refs) ++ summary_refs)
  end

  @spec carried_results(map(), map(), term(), [map()], boolean()) :: [map()]
  def carried_results(source, attrs, compacted, window_msgs, copy?) do
    inline =
      Data.as_list(Data.default(Data.alias_val(attrs, :inline_results, "inline_results"), []))

    stored = Data.as_list(Data.default(Data.field(source, :async_results), []))

    by_seq =
      Enum.reduce(stored ++ inline, %{}, fn record, acc ->
        seq = Data.access!(record, "seq")
        if is_integer(seq), do: Data.put(acc, seq, record), else: acc
      end)

    records = Data.entries(by_seq)

    tool_records =
      records |> Enum.map(&elem(&1, 1)) |> Enum.filter(&Records.tool_result_record?/1)

    known =
      tool_records |> Enum.map(&Queue.record_ref/1) |> Enum.filter(&Queue.valid_id?(&1, "trf1"))

    selected = selected_refs(source, window_msgs, copy?, known)
    stamps = Data.entries(Data.default(Data.field(source, :async_result_refs), %{}))

    legacy_seqs =
      stamps
      |> Enum.filter(fn {k, seq} ->
        not Queue.valid_id?(k, "trf1") and not Records.tool_result_record?(Map.get(by_seq, seq))
      end)
      |> Enum.map(&elem(&1, 1))

    selected_seqs =
      records
      |> Enum.reduce([], fn {seq, record}, acc ->
        if not Records.tool_result_record?(record) do
          acc
        else
          ref = Queue.record_ref(record)
          if Enum.any?(selected, &(&1 === ref)), do: [seq | acc], else: acc
        end
      end)
      |> Enum.reverse()

    runtime_seqs = Enum.map(window_msgs, &Data.alias_val(&1, :result_seq, "result_seq"))

    filtered =
      (legacy_seqs ++ selected_seqs ++ runtime_seqs)
      |> Enum.filter(fn seq -> is_integer(seq) and Data.at_most?(seq, compacted) end)
      |> Data.uniq()

    filtered |> Enum.map(&Map.get(by_seq, &1)) |> Enum.filter(&is_map/1)
  end

  @spec renumber([{atom(), term(), map()}]) :: {[map()], [map()], [map()], map(), integer()}
  def renumber(items) do
    Enum.reduce(items, {[], [], [], %{}, 0}, fn {kind, original, record},
                                                {msgs, facts, res, remap, n} ->
      seq = Data.add(n, 1)
      remap = Data.put(remap, original, seq)

      case kind do
        :message -> {msgs ++ [Data.put(record, :seq, seq)], facts, res, remap, seq}
        :fact -> {msgs, facts ++ [Data.put(record, "seq", seq)], res, remap, seq}
        _ -> {msgs, facts, res ++ [Data.put(record, "seq", seq)], remap, seq}
      end
    end)
  end

  @spec remap_runtime_seq(map(), map()) :: map()
  def remap_runtime_seq(message, remap) do
    atom_seq = Data.access!(message, :result_seq)

    if is_integer(atom_seq) do
      if Map.has_key?(remap, atom_seq),
        do: Data.put(message, :result_seq, Map.get(remap, atom_seq)),
        else: Data.remove(message, :result_seq)
    else
      text_seq = Data.access!(message, "result_seq")

      if is_integer(text_seq) do
        if Map.has_key?(remap, text_seq),
          do: Data.put(message, "result_seq", Map.get(remap, text_seq)),
          else: Data.remove(message, "result_seq")
      else
        message
      end
    end
  end

  @spec current_fork(map(), term(), map(), term()) :: map()
  def current_fork(source, session_id, attrs, max_id) do
    compacted = Data.default(Data.field(source, :compacted_seq), 0)
    window_msgs = window_messages(source, max_id)

    cutoff =
      cond do
        not is_integer(max_id) -> Data.default(Data.field(source, :last_seq), 0)
        window_msgs == [] -> compacted
        true -> Records.largest(Enum.map(window_msgs, &Data.access!(&1, :seq)), 0)
      end

    in_window? = fn record, key ->
      seq = Data.access!(record, key)
      Data.greater?(seq, compacted) and Data.at_most?(seq, cutoff)
    end

    window_events =
      source
      |> Data.field(:events)
      |> Data.default([])
      |> Data.as_list()
      |> Enum.filter(&in_window?.(&1, "seq"))

    window_results =
      source
      |> Data.field(:async_results)
      |> Data.default([])
      |> Data.as_list()
      |> Enum.filter(&in_window?.(&1, "seq"))

    copy? = copy_compaction?(source, max_id)
    carried = carried_results(source, attrs, compacted, window_msgs, copy?)

    window =
      Enum.map(window_msgs, fn m -> {:message, Map.get(m, :seq), m} end) ++
        Enum.map(window_events, fn e -> {:fact, Map.get(e, "seq"), e} end) ++
        Enum.map(window_results, fn r -> {:async_result, Map.get(r, "seq"), r} end)

    ordered = Enum.sort_by(window, &elem(&1, 1), &Data.at_most?/2)
    carried_sorted = Enum.sort_by(carried, &Data.access!(&1, "seq"), &Data.at_most?/2)
    tail = Enum.map(carried_sorted, fn r -> {:async_result, Map.get(r, "seq"), r} end)
    {messages, facts, results, remap, last_seq} = renumber(ordered ++ tail)
    messages = Enum.map(messages, &remap_runtime_seq(&1, remap))
    through = Data.default(Data.field(source, :compacted_through), 0)
    last_ack = fork_last_ack(Data.field(source, :last_ack_message_id), max_id)
    fork_through = if copy?, do: through, else: 0

    next_id =
      Records.largest(
        [next_message_id(messages), Data.add(fork_through, 1), Data.add(last_ack, 1)],
        0
      )

    created = Data.alias_val(attrs, "created_at", :created_at)

    child =
      Lifecycle.build(
        agent_id: Data.field(source, :agent_id),
        session_id: session_id,
        storage_format: 3,
        name: Data.default(Data.alias_val(attrs, "name", :name), "Fork"),
        hidden: Data.access!(attrs, "hidden") === true or Data.access!(attrs, :hidden) === true,
        created_at: created,
        last_activity_at: created,
        status: :idle,
        activity_status: :paused,
        activity_status_updated_at: created,
        last_ack_message_id: last_ack,
        queue_ack_id: 0,
        next_queue_id: 1,
        input_queue: [],
        next_message_id: next_id,
        input_dedupe: fork_dedupe(messages),
        summary_sequence: if(copy?, do: Data.field(source, :summary_sequence), else: 0),
        compacted_through: fork_through,
        clear_floor: 0,
        clear_seq: 0,
        summary: if(copy?, do: Data.field(source, :summary), else: nil),
        handover: if(copy?, do: Map.get(source, :handover), else: nil),
        provider_compaction: if(copy?, do: Data.field(source, :provider_compaction), else: nil),
        visible_reply_repair: nil,
        visible_reply_activation_scope: nil,
        visible_reply_intent: nil,
        visible_reply_egress_facts: %{},
        activation_sources: %{},
        messages: messages,
        events: facts,
        async_results: results,
        wait: nil,
        async_tool_calls: %{},
        work_index_token: nil,
        work_index_reasons: [],
        platform: Data.field(source, :platform),
        billing_context: Data.default(Data.field(source, :billing_context), %{}),
        task_origin: Data.field(source, :task_origin),
        source_agent_id: Data.field(source, :agent_id),
        source_session_id: Data.field(source, :session_id),
        source_schedule_id: Data.field(source, :source_schedule_id),
        system_prompt: if(copy?, do: Data.field(source, :system_prompt), else: nil),
        context_provider_states: %{},
        last_seq: last_seq,
        compacted_seq: 0,
        archived_through: 0,
        archive_chunks: [],
        llm_failure_streak: nil,
        context_overflow_recovery: nil,
        fork_request_id: Data.alias_val(attrs, "fork_request_id", :fork_request_id),
        model: Map.get(source, :model)
      )
      |> Lifecycle.normalize()

    Records.rebuild_refs(child)
  end

  @spec legacy_fork(map(), term(), map(), term()) :: map()
  def legacy_fork(source, session_id, attrs, max_id) do
    all = Data.as_list(Data.field(source, :messages))

    messages =
      Enum.filter(all, fn message ->
        cond do
          private_standing_memory?(message) -> false
          is_integer(max_id) -> Data.at_most?(Data.default(Data.access!(message, :id), 0), max_id)
          true -> true
        end
      end)

    copy? = copy_compaction?(source, max_id)
    created = Data.alias_val(attrs, "created_at", :created_at)
    events = Data.default(Data.field(source, :events), [])

    Lifecycle.build(
      agent_id: Data.field(source, :agent_id),
      session_id: session_id,
      name: Data.default(Data.alias_val(attrs, "name", :name), "Fork"),
      hidden: Data.access!(attrs, "hidden") === true or Data.access!(attrs, :hidden) === true,
      created_at: created,
      last_activity_at: created,
      status: :idle,
      activity_status: :paused,
      activity_status_updated_at: created,
      last_ack_message_id: fork_last_ack(Data.field(source, :last_ack_message_id), max_id),
      queue_ack_id: 0,
      next_queue_id: 1,
      input_queue: [],
      next_message_id: next_message_id(messages),
      input_dedupe: fork_dedupe(messages),
      summary_sequence: if(copy?, do: Data.field(source, :summary_sequence), else: 0),
      compacted_through: if(copy?, do: Data.field(source, :compacted_through), else: 0),
      clear_floor: if(copy?, do: Data.default(Map.get(source, :clear_floor), 0), else: 0),
      clear_seq: 0,
      summary: if(copy?, do: Data.field(source, :summary), else: nil),
      handover: if(copy?, do: Map.get(source, :handover), else: nil),
      provider_compaction: if(copy?, do: Data.field(source, :provider_compaction), else: nil),
      visible_reply_repair: nil,
      visible_reply_activation_scope: nil,
      visible_reply_intent: nil,
      visible_reply_egress_facts: %{},
      activation_sources: %{},
      messages: messages,
      events: events,
      wait: nil,
      async_tool_calls: %{},
      work_index_token: nil,
      work_index_reasons: [],
      platform: Data.field(source, :platform),
      billing_context: Data.default(Data.field(source, :billing_context), %{}),
      task_origin: Data.field(source, :task_origin),
      source_agent_id: Data.field(source, :agent_id),
      source_session_id: Data.field(source, :session_id),
      source_schedule_id: Data.field(source, :source_schedule_id),
      system_prompt: if(copy?, do: Data.field(source, :system_prompt), else: nil),
      context_provider_states: %{},
      storage_format: Data.default(Data.field(source, :storage_format), 1),
      last_seq: Lifecycle.max_stamped(messages, events, []),
      compacted_seq: 0,
      archived_through: 0,
      archive_chunks: [],
      async_results: [],
      async_result_refs: %{},
      llm_failure_streak: nil,
      context_overflow_recovery: nil,
      fork_request_id: Data.alias_val(attrs, "fork_request_id", :fork_request_id)
    )
    |> Lifecycle.normalize()
  end

  @spec fork(map(), term()) :: {:ok, map()} | {:error, term()}
  def fork(source, args) do
    case args do
      {session_id, attrs} ->
        max_id = Data.alias_val(attrs, "message_id", :message_id)
        format = Data.field(source, :storage_format)

        if is_integer(format) and format >= 2 do
          if is_integer(max_id) and
               Data.greater?(Data.default(Data.field(source, :compacted_through), 0), max_id) do
            {:error, :fork_cutoff_below_compaction}
          else
            {:ok, current_fork(source, session_id, attrs, max_id)}
          end
        else
          child = legacy_fork(source, session_id, attrs, max_id)
          messages = Data.as_list(Data.field(child, :messages))

          dropped =
            Enum.map(messages, fn message ->
              message |> Data.remove(:result_seq) |> Data.remove("result_seq")
            end)

          Legacy.migrate_format1(Data.write!(child, messages: dropped))
        end

      _ ->
        Effect.fail(:function_clause, [])
    end
  end

  @spec inline_result_seqs(map(), term()) :: [integer()]
  def inline_result_seqs(source, args) do
    format = Data.field(source, :storage_format)

    if not (is_integer(format) and format >= 2 and is_map(args)) do
      []
    else
      max_id = Data.alias_val(args, "message_id", :message_id)

      if is_integer(max_id) and
           Data.greater?(Data.default(Data.field(source, :compacted_through), 0), max_id) do
        []
      else
        archived = Data.default(Data.field(source, :archived_through), 0)
        window_msgs = window_messages(source, max_id)
        copy? = copy_compaction?(source, max_id)
        stamps = Data.entries(Data.default(Data.field(source, :async_result_refs), %{}))
        known = stamps |> Enum.map(&elem(&1, 0)) |> Enum.filter(&Queue.valid_id?(&1, "trf1"))
        selected = selected_refs(source, window_msgs, copy?, known)

        legacy_seqs =
          stamps
          |> Enum.filter(fn {k, _seq} -> not Queue.valid_id?(k, "trf1") end)
          |> Enum.map(&elem(&1, 1))

        selected_seqs =
          stamps
          |> Enum.filter(fn {k, _seq} -> Enum.any?(selected, &(&1 === k)) end)
          |> Enum.map(&elem(&1, 1))

        runtime_seqs = Enum.map(window_msgs, &Data.alias_val(&1, :result_seq, "result_seq"))
        resident = Data.as_list(Data.default(Data.field(source, :async_results), []))
        resident_seqs = Enum.map(resident, &Data.access!(&1, "seq"))

        (legacy_seqs ++ selected_seqs ++ runtime_seqs)
        |> Enum.filter(fn seq ->
          is_integer(seq) and Data.greater?(seq, 0) and Data.at_most?(seq, archived) and
            not Enum.any?(resident_seqs, &(&1 === seq))
        end)
        |> Data.uniq()
        |> Data.sorted()
      end
    end
  end

  @spec lifecycle_table() :: Ops.op_table()
  def lifecycle_table, do: [{"fork", &fork/2}]

  @spec query_table() :: Ops.op_table()
  def query_table, do: [{"fork_inline_result_seqs", &inline_result_seqs/2}]
end
