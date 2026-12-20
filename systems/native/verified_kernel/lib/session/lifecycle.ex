defmodule SalixVerifiedKernel.Session.Lifecycle do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    Activity,
    Data,
    Effect,
    History,
    Legacy,
    Metadata,
    Ops,
    Queue,
    Records,
    Replies,
    Scope,
    TranscriptCore
  }

  @empty_set %{__struct__: MapSet, map: %{}}

  @defaults [
    {:agent_id, nil},
    {:session_id, nil},
    {:name, "Default"},
    {:hidden, false},
    {:created_at, nil},
    {:last_activity_at, nil},
    {:status, :idle},
    {:activity_status, :paused},
    {:activity_status_updated_at, nil},
    {:activity_revision, nil},
    {:last_ack_message_id, 0},
    {:terminal_reply_ack_hwm, nil},
    {:runtime_failure_reply, nil},
    {:queue_ack_id, 0},
    {:next_queue_id, 1},
    {:input_queue, []},
    {:next_message_id, 1},
    {:input_dedupe, @empty_set},
    {:conversation_sources, %{}},
    {:summary_sequence, 0},
    {:compacted_through, 0},
    {:summary, nil},
    {:provider_compaction, nil},
    {:compaction_failure, nil},
    {:visible_reply_repair, nil},
    {:visible_reply_activation_scope, nil},
    {:visible_reply_intent, nil},
    {:visible_reply_egress_facts, %{}},
    {:activation_sources, %{}},
    {:messages, []},
    {:events, []},
    {:wait, nil},
    {:async_tool_calls, %{}},
    {:storage_revision, nil},
    {:runtime_epoch, 0},
    {:runtime_node, nil},
    {:work_index_token, nil},
    {:work_index_reasons, []},
    {:platform, nil},
    {:billing_context, %{}},
    {:task_origin, nil},
    {:source_agent_id, nil},
    {:source_session_id, nil},
    {:source_schedule_id, nil},
    {:system_prompt, nil},
    {:context_provider_states, %{}},
    {:compacted_provider_states, %{}},
    {:miniskills, %{}},
    {:live_context_bytes, nil},
    {:storage_format, 1},
    {:last_seq, 0},
    {:compacted_seq, 0},
    {:archived_through, 0},
    {:archive_chunks, []},
    {:segment_catalog, []},
    {:archive_refs, nil},
    {:flush_id, nil},
    {:async_results, []},
    {:async_result_refs, %{}},
    {:llm_failure_streak, nil},
    {:context_overflow_recovery, nil},
    {:runaway_unsettled_streak, nil},
    {:repeated_tool_result_streak, nil},
    {:input_round_streak, nil},
    {:active_source_message_ids, []},
    {:last_compaction_recovery, nil},
    {:compact_results, %{}},
    {:fork_request_id, nil},
    {:model, nil},
    {:handover, nil},
    {:handover_cold_cache, nil},
    {:clear_floor, 0},
    {:clear_seq, 0}
  ]

  @spec empty_set() :: MapSet.t()
  def empty_set, do: @empty_set

  @spec blank() :: map()
  def blank do
    Enum.reduce(@defaults, %{__struct__: SalixAgent.InternalSession.State}, fn {k, v}, acc ->
      Map.put(acc, k, v)
    end)
  end

  @spec build([{atom(), term()}]) :: map()
  def build(overrides) do
    Enum.reduce(overrides, blank(), fn {k, v}, state -> Map.put(state, k, v) end)
  end

  @spec parse_status(term()) :: :idle | :active
  def parse_status(value) do
    cond do
      value === "idle" or value === :idle or value === nil -> :idle
      value === "active" or value === :active -> :active
      true -> Metadata.inspected_error("invalid internal session status ", value)
    end
  end

  @spec stored_activity(term()) :: atom()
  def stored_activity(value) do
    names = [:thinking, :execution, :messaging, :waiting, :failed, :paused]

    case Enum.find(names, fn name -> value === name or value === Atom.to_string(name) end) do
      nil -> :paused
      name -> name
    end
  end

  @spec optional_map(term()) :: term()
  def optional_map(value), do: if(is_map(value), do: value, else: nil)

  @spec required_map(term()) :: map()
  def required_map(value), do: if(is_map(value), do: value, else: %{})

  @spec activation_scope(term()) :: term()
  def activation_scope(value) do
    if not is_map(value) do
      nil
    else
      scope = Data.stringify(value)
      if Replies.valid_scope?(scope), do: scope, else: nil
    end
  end

  @spec work_reasons(term()) :: [binary()]
  def work_reasons(value) when is_list(value) do
    work_reasons_list(value, [])
  end

  def work_reasons(_value), do: []

  defp work_reasons_list([], acc) do
    acc
    |> Enum.reverse()
    |> Enum.reject(&(&1 == ""))
    |> Data.uniq()
  end

  defp work_reasons_list([item | rest], acc) do
    case Data.string_chars!(item) do
      raw when is_binary(raw) -> work_reasons_list(rest, [Data.trim(raw) | acc])
      _ -> Effect.fail(:schema, ["work index reasons must be text"])
    end
  end

  defp work_reasons_list(_improper, _acc), do: Effect.fail(:enum_map_tail, [])

  @spec runtime_epoch(term()) :: integer()
  def runtime_epoch(value), do: if(is_integer(value) and value >= 0, do: value, else: 0)

  @spec archive_chunks(term()) :: [list()]
  def archive_chunks(value) do
    value
    |> Data.enum_fold([], fn
      acc, item when is_list(item) ->
        if length(item) == 5 and Enum.all?(item, &is_integer/1), do: [item | acc], else: acc

      acc, _item ->
        acc
    end)
    |> Enum.reverse()
  end

  @spec segment_catalog(term()) :: [list()]
  def segment_catalog(value) do
    value
    |> Data.enum_fold([], fn acc, entry ->
      if History.valid_segment?(entry), do: [entry | acc], else: acc
    end)
    |> Enum.reverse()
  end

  defp stamped_max(records, key, highest) do
    Data.enum_fold(records, highest, fn current, record ->
      stamp = Data.default(Data.access!(record, key), 0)

      case current do
        nil -> stamp
        previous -> if Data.greater?(previous, stamp), do: previous, else: stamp
      end
    end)
  end

  @spec max_stamped(term(), term(), term()) :: term()
  def max_stamped(messages, events, results) do
    ms = stamped_max(messages, :seq, nil)
    es = stamped_max(events, "seq", ms)
    rs = stamped_max(results, "seq", es)
    if rs === nil, do: 0, else: rs
  end

  @spec normalize_last_seq(map()) :: term()
  def normalize_last_seq(state) do
    stored = Data.default(Data.field(state, :last_seq), 0)

    stamped =
      max_stamped(
        Data.default(Data.field(state, :messages), []),
        Data.default(Data.field(state, :events), []),
        Data.default(Data.field(state, :async_results), [])
      )

    Records.kmax(stored, stamped)
  end

  @spec next_queue_id([map()], term()) :: term()
  def next_queue_id(items, stored) do
    ids = Enum.map(items, &Queue.queue_item_id/1)
    highest = Records.largest(ids, 0)
    Records.kmax(Data.add(highest, 1), Records.kmax(Data.integer_value(stored), 1))
  end

  @spec prune_queue(term(), term()) :: [map()]
  def prune_queue(queue, ack) do
    queue
    |> Queue.normalize_queue()
    |> Enum.filter(fn item -> Data.greater?(Queue.queue_item_id(item), ack) end)
  end

  @spec runaway_streak(map()) :: term()
  def runaway_streak(state) do
    stored = Data.field(state, :runaway_unsettled_streak)

    if stored === nil do
      nil
    else
      streak = Data.default(optional_map(stored), %{})
      legacy = Data.alias_val(streak, "key", "activation_key")
      count = Activity.unsettled_count(state)

      if legacy !== nil do
        scope = Scope.normalize_scope(legacy)

        if scope == [] or scope !== Scope.activation_key(state) do
          %{"count" => 0}
        else
          %{"count" => count}
        end
      else
        %{"count" => count}
      end
    end
  end

  @spec dedupe_members(term()) :: [term()]
  def dedupe_members(value) do
    if is_map(value) and Map.get(value, :__struct__) === MapSet do
      case Map.get(value, :map) do
        inner when is_map(inner) -> inner |> Data.entries() |> Enum.map(&elem(&1, 0))
        _ -> Effect.fail(:schema, ["expected MapSet data"])
      end
    else
      case value do
        xs when is_list(xs) ->
          if improper_list?(xs), do: Effect.fail(:enum_reduce_tail, []), else: xs

        _ ->
          []
      end
    end
  end

  defp improper_list?([]), do: false
  defp improper_list?([_ | rest]), do: improper_list?(rest)
  defp improper_list?(_tail), do: true

  @spec obligation_table(term()) :: map()
  def obligation_table(value) when is_map(value) do
    Enum.reduce(Data.entries(value), %{}, fn {_k, v}, acc ->
      target = Replies.normalize_obligation(v)

      if is_map(target) and Map.has_key?(target, "key"),
        do: Data.put(acc, Map.get(target, "key"), target),
        else: acc
    end)
  end

  def obligation_table(_value), do: %{}

  @spec legacy_ledger(map()) :: map()
  def legacy_ledger(state) do
    if not (Map.has_key?(state, :provider_reply_obligations) or
              Map.has_key?(state, "provider_reply_obligations")) do
      state
    else
      old =
        Data.default(
          Map.get(state, :provider_reply_obligations),
          Map.get(state, "provider_reply_obligations")
        )

      pairs = Data.entries(if is_map(old), do: old, else: %{})

      cards =
        Enum.reduce(pairs, %{}, fn {_k, v}, acc ->
          target = Replies.normalize_obligation(v)

          if is_map(target) and Map.get(target, "kind") === "task_card" do
            Data.put(acc, Map.get(target, "key"), target)
          else
            acc
          end
        end)

      ack = Data.default(Map.get(state, :last_ack_message_id), 0)

      table =
        Enum.reduce(Data.wrap(Map.get(state, :messages)), cards, fn message, tbl ->
          id = Data.default(Replies.obligation_value(message, "id"), 0)

          if is_integer(id) and id > Data.integer_value(ack) do
            view = Map.put(state, :activation_sources, tbl)

            view
            |> Replies.add_obligation(Replies.source_entry(view, message))
            |> Replies.obligation_map()
          else
            tbl
          end
        end)

      state
      |> Data.remove(:provider_reply_obligations)
      |> Data.remove("provider_reply_obligations")
      |> Data.write!(activation_sources: table)
    end
  end

  @spec normalize_dedupe(term()) :: MapSet.t()
  def normalize_dedupe(value) do
    if is_map(value) and Map.get(value, :__struct__) === MapSet do
      case Map.get(value, :map) do
        inner when is_map(inner) ->
          pairs = Enum.map(Data.entries(inner), fn {k, _v} -> {k, []} end)
          %{__struct__: MapSet, map: Map.new(pairs)}

        _ ->
          Effect.fail(:schema, ["expected MapSet data"])
      end
    else
      members = value |> dedupe_members() |> Data.uniq()
      %{__struct__: MapSet, map: Map.new(members, fn key -> {key, []} end)}
    end
  end

  @spec queue_dedupe_keys(term()) :: [term()]
  def queue_dedupe_keys(item) when is_map(item) do
    raw = Data.alias_val(item, "payload", :payload)
    payload = Data.stringify(Data.default(raw, %{}))

    payload_keys =
      if is_map(payload) do
        [Data.access!(payload, "source_message_id"), Data.access!(payload, "runtime_message_id")]
      else
        []
      end

    [
      Data.access!(item, "dedupe_key"),
      Data.access!(item, :dedupe_key),
      Data.access!(item, "source_message_id"),
      Data.access!(item, :source_message_id)
    ] ++ payload_keys
  end

  def queue_dedupe_keys(_item), do: []

  @spec preserve_dedupe(map()) :: MapSet.t()
  def preserve_dedupe(state) do
    queue = Data.wrap(Data.field(state, :input_queue))
    queue_keys = Enum.reduce(queue, [], fn item, acc -> acc ++ queue_dedupe_keys(item) end)
    dedupe = Data.field(state, :input_dedupe)

    inner =
      if is_map(dedupe) and is_map(Map.get(dedupe, :map)) do
        Map.get(dedupe, :map)
      else
        Effect.fail(:schema, ["expected MapSet data"])
      end

    members =
      inner
      |> Data.entries()
      |> Enum.reject(fn {k, _v} -> Data.missing?(k) end)
      |> Map.new()

    members =
      Enum.reduce(queue_keys, members, fn key, acc ->
        if Data.missing?(key), do: acc, else: Data.put(acc, key, [])
      end)

    %{__struct__: MapSet, map: members}
  end

  defp assistant_map?(message) do
    is_map(message) and
      (Map.get(message, :role) === "assistant" or Map.get(message, "role") === "assistant")
  end

  defp lacks_states?(metadata) when is_map(metadata) do
    Enum.all?(metadata, fn
      {key, _v} when is_atom(key) -> key !== :context_provider_states and key !== :__struct__
      {key, _v} when is_binary(key) -> key !== "context_provider_states"
      _ -> false
    end)
  end

  defp lacks_states?(_metadata), do: true

  @spec message_provider_states(term()) :: map()
  def message_provider_states(message) do
    if not assistant_map?(message) do
      %{}
    else
      metadata = Data.alias_val(message, :do_not_send_to_llm, "do_not_send_to_llm")

      if not is_map(metadata) or lacks_states?(metadata) do
        %{}
      else
        normalized = Data.shallow_stringify(metadata)
        TranscriptCore.provider_states(Map.get(normalized, "context_provider_states"))
      end
    end
  end

  @spec boundary_provider_states(map()) :: map()
  def boundary_provider_states(state) do
    compacted = Data.default(Data.field(state, :compacted_through), 0)
    messages = Data.wrap(Data.field(state, :messages))

    found =
      Enum.reduce(messages, nil, fn message, acc ->
        if not assistant_map?(message) do
          acc
        else
          id = Data.integer_value(Data.alias_val(message, :id, "id"))

          cond do
            not Data.greater?(id, compacted) ->
              acc

            acc !== nil and id <= elem(acc, 0) ->
              acc

            true ->
              states = message_provider_states(message)
              if is_map(states) and map_size(states) > 0, do: {id, states}, else: acc
          end
        end
      end)

    case found do
      {_id, states} -> states
      nil -> %{}
    end
  end

  @spec migration_states(map()) :: map()
  def migration_states(state) do
    messages = Data.default(Map.get(state, :messages), nil)

    adopted? =
      if is_list(messages) do
        Enum.any?(messages, fn message ->
          is_map(message) and
            Data.default(Map.get(message, :role), Map.get(message, "role")) in [
              "assistant",
              "tool"
            ]
        end)
      else
        false
      end

    compaction = Data.default(Map.get(state, :provider_compaction), nil)
    nonempty? = is_map(compaction) and map_size(compaction) > 0
    summary = Data.default(Map.get(state, :summary), nil)

    if adopted? or nonempty? or not Data.missing?(summary) do
      %{"migration_notice" => %{"version" => 0}}
    else
      %{}
    end
  end

  @spec compacted_provider_states(map()) :: map()
  def compacted_provider_states(state) do
    if is_map(Map.get(state, :handover)) do
      %{}
    else
      compacted = Data.default(Data.field(state, :compacted_through), 0)
      messages = Data.wrap(Data.field(state, :messages))

      found =
        Enum.reduce(messages, nil, fn message, acc ->
          if not assistant_map?(message) do
            acc
          else
            id = Data.integer_value(Data.alias_val(message, :id, "id"))

            cond do
              Data.greater?(id, compacted) ->
                acc

              acc !== nil and id <= elem(acc, 0) ->
                acc

              true ->
                states = message_provider_states(message)
                if is_map(states) and map_size(states) > 0, do: {id, states}, else: acc
            end
          end
        end)

      case found do
        {_id, states} -> states
        nil -> Data.default(Data.field(state, :compacted_provider_states), %{})
      end
    end
  end

  @spec retained_provider_states(map(), map()) :: map()
  def retained_provider_states(state, migration) do
    boundaries = boundary_provider_states(state)

    cond do
      is_map(boundaries) and map_size(boundaries) > 0 ->
        boundaries

      is_map(Map.get(state, :handover)) ->
        %{}

      true ->
        compacted = TranscriptCore.provider_states(compacted_provider_states(state))
        if is_map(compacted) and map_size(compacted) > 0, do: compacted, else: migration
    end
  end

  @spec fill_defaults(map()) :: map()
  def fill_defaults(state) do
    Enum.reduce(@defaults, state, fn {k, v}, s ->
      if Map.has_key?(s, k), do: s, else: Map.put(s, k, v)
    end)
  end

  @spec normalize(map()) :: map()
  def normalize(state) do
    raw_clear_floor = Map.get(state, :clear_floor)
    raw_clear_seq = Map.get(state, :clear_seq)
    state = fill_defaults(state)
    raw_handover = optional_map(Map.get(state, :handover))

    clear_handover? =
      is_map(raw_handover) and
        (Map.get(raw_handover, "mode") === "clear" or Map.get(raw_handover, :mode) === "clear")

    init_through = Data.default(Map.get(state, :compacted_through), 0)
    init_seq = Data.default(Map.get(state, :compacted_seq), 0)
    migration = migration_states(state)
    ack = Data.default(Data.field(state, :queue_ack_id), 0)
    queue = prune_queue(Data.field(state, :input_queue), ack)
    scope = Scope.activation_key(state)
    streak = runaway_streak(state)

    normalized =
      Data.write!(state,
        created_at: Ops.metadata_seconds(Data.field(state, :created_at)),
        last_activity_at: Ops.metadata_seconds(Data.field(state, :last_activity_at)),
        status: parse_status(Data.field(state, :status)),
        activity_status: stored_activity(Data.field(state, :activity_status)),
        last_ack_message_id: Data.default(Data.field(state, :last_ack_message_id), 0),
        queue_ack_id: ack,
        next_queue_id: next_queue_id(queue, Data.field(state, :next_queue_id)),
        input_queue: queue,
        next_message_id: Records.kmax(Data.default(Data.field(state, :next_message_id), 1), 1),
        input_dedupe: normalize_dedupe(Data.field(state, :input_dedupe)),
        summary_sequence: Data.default(Data.field(state, :summary_sequence), 0),
        compacted_through: Data.default(Data.field(state, :compacted_through), 0),
        provider_compaction: optional_map(Data.field(state, :provider_compaction)),
        compaction_failure: optional_map(Data.field(state, :compaction_failure)),
        visible_reply_repair: optional_map(Data.field(state, :visible_reply_repair)),
        visible_reply_activation_scope:
          activation_scope(Data.field(state, :visible_reply_activation_scope)),
        visible_reply_intent: optional_map(Data.field(state, :visible_reply_intent)),
        visible_reply_egress_facts: required_map(Data.field(state, :visible_reply_egress_facts)),
        activation_sources: obligation_table(Data.field(state, :activation_sources)),
        messages: Data.default(Data.field(state, :messages), []),
        events: Data.default(Data.field(state, :events), []),
        async_tool_calls: Data.default(Data.field(state, :async_tool_calls), %{}),
        work_index_reasons: work_reasons(Data.field(state, :work_index_reasons)),
        billing_context: Data.default(Data.field(state, :billing_context), %{}),
        context_provider_states: %{},
        miniskills: required_map(Data.field(state, :miniskills)),
        storage_format: Data.default(Data.field(state, :storage_format), 1),
        last_seq: normalize_last_seq(state),
        compacted_seq: Data.default(Data.field(state, :compacted_seq), 0),
        archived_through: Data.default(Data.field(state, :archived_through), 0),
        archive_chunks: archive_chunks(Data.default(Data.field(state, :archive_chunks), [])),
        segment_catalog: segment_catalog(Data.default(Data.field(state, :segment_catalog), [])),
        async_results: Data.default(Data.field(state, :async_results), []),
        async_result_refs: Data.default(Data.field(state, :async_result_refs), %{}),
        runtime_epoch: runtime_epoch(Data.field(state, :runtime_epoch)),
        llm_failure_streak: optional_map(Data.field(state, :llm_failure_streak)),
        runaway_unsettled_streak: streak,
        repeated_tool_result_streak:
          optional_map(Data.field(state, :repeated_tool_result_streak)),
        input_round_streak: optional_map(Data.field(state, :input_round_streak)),
        active_source_message_ids: scope,
        last_compaction_recovery: optional_map(Data.field(state, :last_compaction_recovery)),
        compact_results: Data.default(Data.field(state, :compact_results), %{}),
        fork_request_id: Data.field(state, :fork_request_id),
        handover: optional_map(Data.field(state, :handover)),
        clear_floor:
          if(raw_clear_floor === nil and clear_handover? and is_integer(init_through),
            do: init_through,
            else: Data.default(Map.get(state, :clear_floor), 0)
          ),
        clear_seq:
          if(raw_clear_seq === nil and clear_handover? and is_integer(init_seq),
            do: init_seq,
            else: Data.default(Map.get(state, :clear_seq), 0)
          )
      )

    normalized = Data.write!(normalized, activity_status: Activity.activity(normalized))
    providers = retained_provider_states(normalized, migration)
    normalized = Data.write!(normalized, context_provider_states: providers)
    Data.write!(normalized, input_dedupe: preserve_dedupe(normalized))
  end

  @spec create(term(), term()) :: map()
  def create(_state, args) do
    case args do
      {agent, session, attrs} ->
        pick = fn name -> Data.alias_string_first(attrs, name) end
        now = pick.("created_at")
        hidden = Data.access!(attrs, "hidden") === true or Data.access!(attrs, :hidden) === true

        build(
          agent_id: agent,
          session_id: session,
          storage_format: 3,
          name: Data.default(pick.("name"), "Default"),
          hidden: hidden,
          created_at: now,
          last_activity_at: now,
          activity_status: :paused,
          activity_status_updated_at: now,
          platform: pick.("platform"),
          billing_context: Data.default(pick.("billing_context"), %{}),
          task_origin: pick.("task_origin"),
          source_agent_id: pick.("source_agent_id"),
          source_session_id: pick.("source_session_id"),
          conversation_sources: Data.default(pick.("conversation_sources"), %{}),
          source_schedule_id: pick.("source_schedule_id"),
          system_prompt: pick.("system_prompt"),
          model: optional_map(pick.("model"))
        )
        |> normalize()

      _ ->
        Effect.fail(:function_clause, [])
    end
  end

  @spec persistable(map()) :: map()
  def persistable(state), do: Data.put(state, :context_provider_states, %{})

  @spec prepare_write(map()) :: {:ok, map()} | {:error, :unsupported_storage_format}
  def prepare_write(state) do
    state = normalize(state)
    format = Data.field(state, :storage_format)

    cond do
      format === 1 -> Legacy.migrate_format1(state)
      format === 2 or format === 3 -> {:ok, Data.write!(state, storage_format: 3)}
      true -> {:error, :unsupported_storage_format}
    end
  end

  @spec restore_pg(map()) :: map()
  def restore_pg(state) do
    state
    |> normalize()
    |> legacy_ledger()
    |> Queue.prune_result_refs()
    |> History.recompute_context()
  end

  @spec table() :: Ops.op_table()
  def table do
    [
      {"normalize", fn state, _args -> normalize(state) end},
      {"restore_pg", fn state, _args -> restore_pg(state) end},
      {"new", &create/2},
      {"prepare_write", fn state, _args -> prepare_write(state) end}
    ]
  end
end
