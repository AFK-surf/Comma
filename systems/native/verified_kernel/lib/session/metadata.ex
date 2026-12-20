defmodule SalixVerifiedKernel.Session.Metadata do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, Inspect, Ops}

  @spec argument_error(binary()) :: no_return()
  def argument_error(message), do: Effect.fail(:argument, [message])

  @spec inspected_error(binary(), term()) :: no_return()
  def inspected_error(prefix, value),
    do: Effect.fail(:argument, [prefix <> Inspect.render(value)])

  @spec status_transition(map(), map()) :: map()
  def status_transition(state, event) do
    if not Map.has_key?(event, "status") do
      state
    else
      status = Map.get(event, "status")

      cond do
        status === nil or status === :idle or status === "idle" ->
          Data.write!(state, status: :idle)

        status === :active or status === "active" ->
          Data.write!(state, status: :active, activity_status: :thinking)

        true ->
          inspected_error("invalid internal session status ", status)
      end
    end
  end

  @spec activity_transition(map(), map()) :: map()
  def activity_transition(state, event) do
    if Map.get(state, :status) !== :active or not Map.has_key?(event, "activity_status") do
      state
    else
      status = Map.get(event, "activity_status")

      case Enum.find([:thinking, :execution, :messaging], fn name ->
             status === name or status === Atom.to_string(name)
           end) do
        nil -> inspected_error("invalid internal session activity status ", status)
        name -> Data.write!(state, activity_status: name)
      end
    end
  end

  @spec session_model(term()) :: term()
  def session_model(value), do: if(is_map(value), do: value, else: nil)

  @spec metadata_created(map(), map()) :: map()
  def metadata_created(state, event) do
    name =
      Data.default(
        Map.get(event, "name"),
        Data.default(Data.field(state, :name), "Default")
      )

    ev_hidden = Map.get(event, "hidden")
    hidden = if is_boolean(ev_hidden), do: ev_hidden, else: Data.field(state, :hidden)
    created = Data.default(Data.field(state, :created_at), Map.get(event, "created_at"))
    activity = Data.default(Data.field(state, :last_activity_at), Map.get(event, "created_at"))
    _ = Data.field(state, :status)

    activity_at =
      Data.default(Data.field(state, :activity_status_updated_at), Map.get(event, "created_at"))

    platform = Data.default(Map.get(event, "platform"), Data.field(state, :platform))

    billing =
      Data.default(
        Map.get(event, "billing_context"),
        Data.default(Data.field(state, :billing_context), %{})
      )

    origin = Data.default(Map.get(event, "task_origin"), Data.field(state, :task_origin))

    source =
      Data.default(Map.get(event, "source_session_id"), Data.field(state, :source_session_id))

    schedule =
      Data.default(Map.get(event, "source_schedule_id"), Data.field(state, :source_schedule_id))

    model = Data.default(session_model(Map.get(event, "model")), Map.get(state, :model))

    Data.write!(state,
      name: name,
      hidden: hidden,
      created_at: Ops.metadata_seconds(created),
      last_activity_at: Ops.metadata_seconds(activity),
      activity_status_updated_at: activity_at,
      platform: platform,
      billing_context: billing,
      task_origin: origin,
      source_session_id: source,
      source_schedule_id: schedule,
      model: model
    )
  end

  @spec conversation_source_before(map(), map()) :: term()
  def conversation_source_before(previous, next) do
    floor = Data.default(Map.get(next, "start_seq"), 0)
    prior = Data.default(Map.get(previous, "seq"), floor)
    if Data.integer_value(prior) < Data.integer_value(floor), do: floor, else: prior
  end

  @spec conversation_source_advance(map(), map()) :: map()
  def conversation_source_advance(state, event) do
    next = Map.get(event, "source")
    sources = Data.default(Data.field(state, :conversation_sources), %{})
    key = if is_map(next), do: Map.get(next, "participant_id"), else: nil
    previous = Data.default(Map.get(sources, key), %{})
    seq = if is_map(next), do: Map.get(next, "seq"), else: nil
    before = if is_map(next), do: conversation_source_before(previous, next), else: 0

    if not is_map(next) or not is_binary(key) or not is_binary(Map.get(next, "conversation_id")) or
         Map.get(next, "generation") !== Data.field(state, :session_id) or
         not is_integer(before) or before < 0 or
         not is_integer(seq) or seq != before + 1 do
      argument_error("conversation source must advance one contiguous position")
    end

    if previous !== %{} and
         Map.get(previous, "conversation_id") !== Map.get(next, "conversation_id") do
      argument_error("conversation source binding changed")
    end

    next =
      if Map.has_key?(next, "last_rejection") do
        next
      else
        Map.put(next, "last_rejection", Map.get(previous, "last_rejection"))
      end

    Data.write!(state, conversation_sources: Map.put(sources, key, next))
  end

  @spec metadata_prompt(map(), map()) :: map()
  def metadata_prompt(state, event) do
    prompt =
      Data.default(
        Map.get(event, "system_prompt"),
        Data.default(Map.get(event, "prompt"), "")
      )

    Data.write!(state, system_prompt: prompt)
  end

  @spec metadata_placeholder?(term()) :: boolean()
  def metadata_placeholder?(name) do
    cond do
      not Data.truthy?(name) ->
        true

      name in ["", "Chat", "Default", "Untitled", :"", :Chat, :Default, :Untitled] ->
        true

      is_binary(name) or is_atom(name) ->
        false

      true ->
        Data.string_chars!(name) in ["", "Chat", "Default", "Untitled"]
    end
  end

  @spec metadata_update(map(), map()) :: map()
  def metadata_update(state, event) do
    supplied = Map.get(event, "name")
    previous = Data.field(state, :name)

    name =
      cond do
        supplied === nil ->
          previous

        Map.get(event, "if_unnamed") === true ->
          if(metadata_placeholder?(previous), do: supplied, else: previous)

        true ->
          supplied
      end

    ev_hidden = Map.get(event, "hidden")
    hidden = if is_boolean(ev_hidden), do: ev_hidden, else: Data.field(state, :hidden)

    activity =
      Data.default(Map.get(event, "updated_at"), Data.field(state, :last_activity_at))

    model =
      if Map.has_key?(event, "model") do
        session_model(Map.get(event, "model"))
      else
        Map.get(state, :model)
      end

    cold =
      if Map.has_key?(event, "handover_cold_cache") do
        choice = Map.get(event, "handover_cold_cache")
        if is_boolean(choice), do: choice, else: nil
      else
        Map.get(state, :handover_cold_cache)
      end

    Data.write!(state,
      name: name,
      hidden: hidden,
      last_activity_at: Ops.metadata_seconds(activity),
      model: model,
      handover_cold_cache: cold
    )
  end

  @spec compaction_failure(map(), map()) :: map()
  def compaction_failure(state, event) do
    failure =
      Data.select(
        event,
        [
          "category",
          "retryable",
          "reason",
          "attempts",
          "live_context_watermark",
          "config_fingerprint",
          "failed_at",
          "next_retry_at",
          "recovery_summary_written"
        ],
        true
      )

    activity = Data.default(Map.get(event, "failed_at"), Data.field(state, :last_activity_at))

    Data.write!(state,
      compaction_failure: failure,
      last_activity_at: Ops.metadata_seconds(activity)
    )
  end

  @spec compaction_recovery(map(), map()) :: map()
  def compaction_recovery(state, event) do
    event =
      if Map.has_key?(event, "kind"),
        do: event,
        else: Map.put(event, "kind", "compaction_recovery")

    base =
      Data.select(
        event,
        ["kind", "category", "reason", "compacted_through", "summary_sequence", "created_at"],
        true
      )

    seq = Data.add(Data.default(Data.field(state, :last_seq), 0), 1)
    fact = Map.put(base, "seq", seq)
    events = Data.append(Data.default(Data.field(state, :events), []), [fact])
    activity = Data.default(Map.get(event, "created_at"), Data.field(state, :last_activity_at))

    Data.write!(state,
      events: events,
      last_seq: seq,
      llm_failure_streak: nil,
      last_compaction_recovery: fact,
      last_activity_at: Ops.metadata_seconds(activity)
    )
  end

  @spec stamp_work_reasons(map(), map()) :: map()
  def stamp_work_reasons(state, event) do
    if not Map.has_key?(event, "work_index_reasons") do
      state
    else
      reasons =
        case Data.event(event, "work_index_reasons") do
          items when is_list(items) ->
            Enum.map(items, fn item ->
              case Data.string_chars!(item) do
                raw when is_binary(raw) -> Data.trim(raw)
                _ -> Effect.fail(:schema, ["work index reasons must be text"])
              end
            end)

          _ ->
            []
        end

      Data.write!(state, work_index_reasons: Data.uniq(Enum.reject(reasons, &Data.missing?/1)))
    end
  end

  @spec stamp_agent_id(map(), map()) :: map()
  def stamp_agent_id(state, event) do
    if Map.has_key?(event, "agent_id"),
      do: Data.write!(state, agent_id: Data.event(event, "agent_id")),
      else: state
  end

  @spec stamp_runtime_epoch(map(), map()) :: map()
  def stamp_runtime_epoch(state, event) do
    if Map.has_key?(event, "runtime_epoch"),
      do: Data.write!(state, runtime_epoch: Data.event(event, "runtime_epoch")),
      else: state
  end

  @spec stamp_runtime_node(map(), map()) :: map()
  def stamp_runtime_node(state, event) do
    if Map.has_key?(event, "runtime_node"),
      do: Data.write!(state, runtime_node: Data.event(event, "runtime_node")),
      else: state
  end

  @spec stamp_activity_revision(map(), map()) :: map()
  def stamp_activity_revision(state, event) do
    if Map.has_key?(event, "activity_revision"),
      do: Data.write!(state, activity_revision: Data.event(event, "activity_revision")),
      else: state
  end

  @spec stamp_storage_revision(map(), map()) :: map()
  def stamp_storage_revision(state, event) do
    if Map.has_key?(event, "storage_revision"),
      do: Data.write!(state, storage_revision: Data.event(event, "storage_revision")),
      else: state
  end

  @spec stamp_flush_id(map(), map()) :: map()
  def stamp_flush_id(state, event) do
    if Map.has_key?(event, "flush_id"),
      do: Data.write!(state, flush_id: Data.event(event, "flush_id")),
      else: state
  end

  @spec stamp_work_index_token(map(), map()) :: map()
  def stamp_work_index_token(state, event) do
    if Map.has_key?(event, "work_index_token"),
      do: Data.write!(state, work_index_token: Data.event(event, "work_index_token")),
      else: state
  end

  @spec session_stamp(map(), map()) :: map()
  def session_stamp(state, event) do
    state
    |> stamp_agent_id(event)
    |> stamp_runtime_epoch(event)
    |> stamp_runtime_node(event)
    |> stamp_activity_revision(event)
    |> stamp_storage_revision(event)
    |> stamp_flush_id(event)
    |> stamp_work_index_token(event)
    |> stamp_work_reasons(event)
  end
end
