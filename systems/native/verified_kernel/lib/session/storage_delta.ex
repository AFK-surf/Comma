defmodule SalixVerifiedKernel.Session.StorageDelta do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Lifecycle, Progress, Queue, Transcript}

  @column_fields [
    "name",
    "hidden",
    "created_at",
    "last_activity_at",
    "storage_revision",
    "runtime_epoch",
    "last_seq",
    "compacted_seq",
    "archived_through",
    "queue_ack_id",
    "next_queue_id",
    "next_message_id"
  ]

  @context_fields [
    "summary_sequence",
    "compacted_through",
    "summary",
    "provider_compaction",
    "compaction_failure",
    "system_prompt",
    "miniskills",
    "compact_results",
    "platform",
    "billing_context",
    "task_origin",
    "source_agent_id",
    "source_session_id",
    "source_schedule_id",
    "compacted_provider_states",
    "handover",
    "handover_cold_cache",
    "clear_floor",
    "clear_seq"
  ]

  @control_fields [
    "status",
    "activity_status",
    "activity_status_updated_at",
    "activity_revision",
    "last_ack_message_id",
    "terminal_reply_ack_hwm",
    "runtime_failure_reply",
    "visible_reply_repair",
    "visible_reply_activation_scope",
    "visible_reply_intent",
    "visible_reply_egress_facts",
    "activation_sources",
    "wait",
    "async_tool_calls",
    "async_result_refs",
    "llm_failure_streak",
    "context_overflow_recovery",
    "runaway_unsettled_streak",
    "repeated_tool_result_streak",
    "input_round_streak",
    "active_source_message_ids",
    "last_compaction_recovery",
    "fork_request_id",
    "model",
    "runtime_node"
  ]

  @column_atoms ~w(
    name
    hidden
    created_at
    last_activity_at
    storage_revision
    runtime_epoch
    last_seq
    compacted_seq
    archived_through
    queue_ack_id
    next_queue_id
    next_message_id
  )a

  @context_atoms ~w(
    summary_sequence
    compacted_through
    summary
    provider_compaction
    compaction_failure
    system_prompt
    miniskills
    compact_results
    platform
    billing_context
    task_origin
    source_agent_id
    source_session_id
    source_schedule_id
    compacted_provider_states
    handover
    handover_cold_cache
    clear_floor
    clear_seq
  )a

  @control_atoms ~w(
    status
    activity_status
    activity_status_updated_at
    activity_revision
    last_ack_message_id
    terminal_reply_ack_hwm
    runtime_failure_reply
    visible_reply_repair
    visible_reply_activation_scope
    visible_reply_intent
    visible_reply_egress_facts
    activation_sources
    wait
    async_tool_calls
    async_result_refs
    llm_failure_streak
    context_overflow_recovery
    runaway_unsettled_streak
    repeated_tool_result_streak
    input_round_streak
    active_source_message_ids
    last_compaction_recovery
    fork_request_id
    model
    runtime_node
  )a

  @pending_fields [
    "completion_mode",
    "capability_request_id",
    "capability_deadline_ms",
    "capability_retry_at_ms",
    "capability_sync_failed",
    "capability_error_since_ms"
  ]

  def column_fields, do: @column_fields
  def context_fields, do: @context_fields
  def control_fields, do: @control_fields

  def selected(state, names) do
    Map.new(names, fn name -> {name, Data.get_in_map(state, Data.to_existing_atom!(name))} end)
  end

  def changed(before_state, after_state, names, all?) do
    Enum.reduce(names, %{}, fn name, acc ->
      atom_key = Data.to_existing_atom!(name)
      value = Data.get_in_map(after_state, atom_key)

      if all? or Data.get_in_map(before_state, atom_key) != value do
        Map.put(acc, name, value)
      else
        acc
      end
    end)
  end

  def calls(state) do
    raw_calls = Data.default(Data.field(state, :async_tool_calls), %{})
    refs = Data.default(Data.field(state, :async_result_refs), %{})

    raw_calls
    |> Data.entries()
    |> Map.new(fn {key, call} ->
      seq = Data.get_in_map(refs, key)

      if Progress.terminal?(call) and is_integer(seq) do
        pending = Data.select(call, @pending_fields)
        {key, %{"record_seq" => seq, "pending" => pending}}
      else
        {key, call}
      end
    end)
  end

  def control(state) do
    projected = selected(state, @control_fields)
    Map.put(projected, "async_tool_calls", calls(state))
  end

  def control_changes(before_state, after_state, all?) do
    Enum.reduce(Enum.zip(@control_fields, @control_atoms), %{}, fn {name, atom_key}, acc ->
      if name == "async_tool_calls" do
        before_raw = Data.default(Data.field(before_state, :async_tool_calls), %{})
        after_raw = Data.default(Data.field(after_state, :async_tool_calls), %{})
        before_refs = Data.default(Data.field(before_state, :async_result_refs), %{})
        after_refs = Data.default(Data.field(after_state, :async_result_refs), %{})

        cond do
          not all? and before_raw == after_raw and before_refs == after_refs ->
            acc

          all? ->
            Map.put(acc, name, calls(after_state))

          true ->
            after_calls = calls(after_state)
            before_calls = calls(before_state)
            if before_calls != after_calls, do: Map.put(acc, name, after_calls), else: acc
        end
      else
        value = Data.get_in_map(after_state, atom_key)

        if all? or Data.get_in_map(before_state, atom_key) != value do
          Map.put(acc, name, value)
        else
          acc
        end
      end
    end)
  end

  def map_changes(before_map, after_map, all?) do
    after_map
    |> Data.entries()
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      if all? or not Map.has_key?(before_map, key) or Data.get_in_map(before_map, key) != value do
        Map.put(acc, key, value)
      else
        acc
      end
    end)
  end

  def identity_groups(event) do
    kind = Data.get_in_map(event, "type")

    cond do
      kind === "queue_append" ->
        payload = Data.stringify(Data.default(Data.get_in_map(event, "payload"), %{}))
        [Queue.queue_keys(event, payload, Data.get_in_map(event, "kind"))]

      kind === "runtime_message" ->
        if Data.get_in_map(event, "from_queue") !== true and
             Data.get_in_map(event, "from_context_provider") !== true do
          []
        else
          [Transcript.runtime_keys(event)]
        end

      kind === "delivery" ->
        if Data.get_in_map(event, "from_queue") !== true do
          []
        else
          keys =
            [Data.get_in_map(event, "source_message_id"), Data.get_in_map(event, "dedupe_key")]
            |> Enum.reject(&is_nil/1)
            |> Data.uniq()

          [keys]
        end

      kind === "session_log_message" ->
        keys =
          [Data.get_in_map(event, "source_message_id"), Data.get_in_map(event, "dedupe_key")]
          |> Enum.reject(&Data.missing?/1)
          |> Data.uniq()

        [keys]

      kind === "transcript_seed" ->
        entries = Data.as_list(Data.default(Data.get_in_map(event, "entries"), []))
        Enum.map(entries, fn entry -> Transcript.seed_keys(Data.stringify(entry)) end)

      true ->
        []
    end
  end

  def capture_dedupe(before_state, after_state, event) do
    keys = event |> identity_groups() |> List.flatten() |> Data.uniq()
    previous = Data.default(Data.field(before_state, :input_dedupe), Lifecycle.empty_set())
    current = Data.default(Data.field(after_state, :input_dedupe), Lifecycle.empty_set())

    added =
      Enum.filter(keys, fn key ->
        not Data.set_member?(previous, key) and Data.set_member?(current, key)
      end)

    queue_id =
      if Data.get_in_map(event, "type") === "queue_append" do
        Data.default(Data.get_in_map(before_state, :next_queue_id), 1)
      else
        case Data.get_in_map(event, "accepted_input") do
          {qid, _, _, _} -> qid
          _ -> nil
        end
      end

    Enum.map(added, fn key -> {key, queue_id} end)
  end

  def queue_puts(before_state, after_state, all?) do
    current = Queue.normalize_queue(Data.default(Data.field(after_state, :input_queue), []))

    if all? do
      current
    else
      previous = Queue.normalize_queue(Data.default(Data.field(before_state, :input_queue), []))

      {by_int, other_prev} =
        Enum.reduce(previous, {%{}, []}, fn row, {ints, others} ->
          case Queue.queue_item_id(row) do
            k when is_integer(k) ->
              {Map.put_new(ints, k, row), others}

            k ->
              {ints, [{k, row} | others]}
          end
        end)

      other_prev = Enum.reverse(other_prev)

      Enum.filter(current, fn row ->
        old =
          case Queue.queue_item_id(row) do
            k when is_integer(k) ->
              Map.get(by_int, k)

            k ->
              case Enum.find(other_prev, fn {ok, _} -> ok == k end) do
                {_, r} -> r
                nil -> nil
              end
          end

        old != row
      end)
    end
  end

  def queue_removes(before_state, after_state) do
    previous = Queue.normalize_queue(Data.default(Data.field(before_state, :input_queue), []))
    current = Queue.normalize_queue(Data.default(Data.field(after_state, :input_queue), []))

    {present_int, present_other} =
      Enum.reduce(current, {MapSet.new(), []}, fn row, {ints, others} ->
        case Queue.queue_item_id(row) do
          k when is_integer(k) -> {MapSet.put(ints, k), others}
          k -> {ints, [k | others]}
        end
      end)

    previous
    |> Enum.filter(fn row ->
      case Queue.queue_item_id(row) do
        k when is_integer(k) -> not MapSet.member?(present_int, k)
        k -> not Enum.member?(present_other, k)
      end
    end)
    |> Enum.map(&Queue.queue_item_id/1)
  end

  def records(state, after_seq) do
    messages = collect_records(state, :messages, "message", :seq, after_seq)
    facts = collect_records(state, :events, "fact", "seq", after_seq)
    results = collect_records(state, :async_results, "async_result", "seq", after_seq)

    Enum.sort_by(messages ++ facts ++ results, fn row -> Data.get_in_map(row, "seq") end, fn a,
                                                                                             b ->
      Data.at_most?(a, b)
    end)
  end

  defp collect_records(state, field_name, default_kind, seq_key, after_seq) do
    rows = Data.as_list(Data.default(Data.field(state, field_name), []))

    Enum.flat_map(rows, fn row ->
      seq = Data.get_in_map(row, seq_key)

      if not is_integer(seq) or seq <= after_seq do
        []
      else
        kind =
          if field_name == :async_results do
            Data.default(Data.get_in_map(row, "kind"), default_kind)
          else
            default_kind
          end

        payload = row |> Data.remove(:seq) |> Data.remove("seq")

        identity =
          cond do
            kind === "message" ->
              Data.default(Data.get_in_map(row, :id), Data.get_in_map(row, "id"))

            kind === "tool_result" ->
              Data.get_in_map(row, "result_ref")

            kind === "async_result" ->
              Data.get_in_map(row, "tool_call_id")

            true ->
              nil
          end

        [%{"seq" => seq, "kind" => kind, "record_id" => identity, "payload" => payload}]
      end
    end)
  end

  def after_shared([x | xs], [y | ys]) do
    if x == y, do: after_shared(xs, ys), else: [y | ys]
  end

  def after_shared(_previous, current), do: current

  def archive_adds(before_state, after_state, all?) do
    previous = Data.wrap(Data.default(Data.field(before_state, :segment_catalog), []))
    current = Data.wrap(Data.default(Data.field(after_state, :segment_catalog), []))

    if all? do
      current
    else
      prev_set = MapSet.new(previous)
      current |> then(&after_shared(previous, &1)) |> Enum.reject(&MapSet.member?(prev_set, &1))
    end
  end

  def with_compacted_states(state) do
    Data.write!(state, [{:compacted_provider_states, Lifecycle.compacted_provider_states(state)}])
  end

  def committed_view(state) do
    state = with_compacted_states(state)
    queue = Data.wrap(Data.default(Data.field(state, :input_queue), []))

    keys =
      Enum.reduce(queue, [], fn item, acc ->
        acc ++ Lifecycle.queue_dedupe_keys(item)
      end)

    cache = Data.add_dedupe(Lifecycle.empty_set(), Data.uniq(Enum.reject(keys, &Data.missing?/1)))
    migration = Lifecycle.migration_states(state)
    providers = Lifecycle.retained_provider_states(state, migration)
    Data.write!(state, [{:input_dedupe, cache}, {:context_provider_states, providers}])
  end

  def project(before_state, after_state, all?, dedupe_add, archive_changed? \\ true) do
    after_state = with_compacted_states(after_state)
    control_put = control_changes(before_state, after_state, all?)

    context_changed? =
      all? or
        Enum.any?(@context_atoms, fn atom_key ->
          Data.get_in_map(before_state, atom_key) != Data.get_in_map(after_state, atom_key)
        end)

    context = if context_changed?, do: selected(after_state, @context_fields), else: nil
    sources = Data.default(Data.field(after_state, :conversation_sources), %{})
    previous_sources = Data.default(Data.field(before_state, :conversation_sources), %{})

    initial_dedupe =
      if all? do
        before_state
        |> Data.field(:input_dedupe)
        |> Lifecycle.dedupe_members()
        |> Enum.map(fn key -> {key, nil} end)
      else
        []
      end

    removed = if all?, do: [], else: queue_removes(before_state, after_state)
    baseline_seq = Data.field(before_state, :last_seq)
    appended = records(after_state, if(all?, do: 0, else: Data.integer_value(baseline_seq)))

    archives_add =
      if not all? and not archive_changed?,
        do: [],
        else: archive_adds(before_state, after_state, all?)

    _ = @column_atoms

    %{
      "kind" => if(all?, do: "create", else: "update"),
      "columns" => changed(before_state, after_state, @column_fields, all?),
      "control_put" => control_put,
      "context" => context,
      "inputs_put" => queue_puts(before_state, after_state, all?),
      "inputs_remove" => removed,
      "dedupe_add" => initial_dedupe ++ dedupe_add,
      "sources_put" => map_changes(previous_sources, sources, all?),
      "records" => appended,
      "archives_add" => archives_add
    }
  end
end
