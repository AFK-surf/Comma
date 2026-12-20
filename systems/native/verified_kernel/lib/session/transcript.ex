defmodule SalixVerifiedKernel.Session.Transcript do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    Async,
    Data,
    Metadata,
    Ops,
    Replies,
    Scope,
    TranscriptCore
  }

  @spec transcript_tool_result(map(), map()) :: map()
  def transcript_tool_result(state, event) do
    base =
      TranscriptCore.trace_fields(event, [
        "message_id",
        "tool_call_id",
        "content",
        "repair_outcome",
        "created_at"
      ])

    base =
      base
      |> Map.put(:id, Map.get(base, :message_id))
      |> Map.put(:role, "tool")
      |> Data.remove(:message_id)

    message = Data.present(Data.merge(base, TranscriptCore.tool_trace(event)))
    appended = TranscriptCore.append_message(state, event, message)
    tool = Data.event(event, "tool_name")
    input = Data.event(event, "input")
    status = Data.event(event, "status")
    error_class = Data.event(event, "error_class")
    error_message = Data.event(event, "error_message")
    content = Data.event(event, "content")
    output = Data.event(event, "output")

    Async.note_result(
      appended,
      tool,
      input,
      status,
      error_class,
      error_message,
      Async.business_output(content, output)
    )
  end

  @spec transcript_assistant(map(), map()) :: map()
  def transcript_assistant(state, event) do
    private_fields = TranscriptCore.private_metadata(Data.event(event, "do_not_send_to_llm"))
    id = Data.event(event, "message_id")
    content = Data.event(event, "content")
    calls = Data.default(Data.event(event, "tool_calls"), [])
    created = Data.event(event, "created_at")

    base = %{
      id: id,
      role: "assistant",
      content: content,
      tool_calls: calls,
      created_at: created
    }

    traced = Data.merge(base, TranscriptCore.message_trace(event))

    with_private =
      if private_fields === %{},
        do: traced,
        else: Map.put(traced, :do_not_send_to_llm, private_fields)

    with_provider =
      Data.truthy_put(with_private, :provider_meta, Data.event(event, "provider_meta"))

    with_phase =
      Data.truthy_put(
        with_provider,
        :visible_reply_phase,
        Data.event(event, "visible_reply_phase")
      )

    appended = TranscriptCore.append_message(state, event, with_phase)

    count =
      SalixVerifiedKernel.Session.Activity.streak_count(Data.field(appended, :input_round_streak))

    Data.write!(appended, input_round_streak: %{"count" => Data.add(count, 1)})
  end

  @spec transcript_log(map(), map()) :: map()
  def transcript_log(state, event) do
    source = Data.event(event, "source_message_id")
    dedupe_key = Data.event(event, "dedupe_key")
    keys = Enum.reject([source, dedupe_key], &Data.missing?/1)
    dedupe = Data.field(state, :input_dedupe)

    if Data.dedupe_hit?(dedupe, keys) do
      state
    else
      supplied = Data.event(event, "message_id")

      id =
        if Data.truthy?(supplied),
          do: supplied,
          else: Data.default(Data.field(state, :next_message_id), 1)

      content = Data.event(event, "content")
      created = Data.event(event, "created_at")

      base = %{
        id: id,
        role: "event",
        content: content,
        source_message_id: source,
        dedupe_key: dedupe_key,
        created_at: created
      }

      message = Data.present(Data.merge(base, TranscriptCore.message_trace(event)))
      appended = TranscriptCore.append_fields(state, event, message)
      updated = Data.write!(appended, input_dedupe: Data.add_dedupe(dedupe, keys))
      TranscriptCore.bump_hwm(updated, id)
    end
  end

  @spec seed_tool_id(map()) :: term()
  def seed_tool_id(entry) do
    Data.aliases(entry, ["tool_call_id", "tool_use_id", "call_id"])
  end

  @spec seed_keys(map()) :: [term()]
  def seed_keys(entry) do
    keys = [
      Data.event(entry, "dedupe_key"),
      Data.event(entry, "source_message_id"),
      Data.event(entry, "runtime_message_id"),
      seed_tool_id(entry)
    ]

    Data.uniq(Enum.reject(keys, &Data.missing?/1))
  end

  @spec seed_role(term(), map()) :: map()
  def seed_role(role, entry) do
    cond do
      role === "runtime" ->
        runtime_id =
          Data.aliases(entry, ["runtime_message_id", "source_message_id", "dedupe_key"])

        kind = Data.default(Data.event(entry, "type"), "eval_seed")
        summary = Data.alias_val(entry, "summary", "content")
        source = Data.event(entry, "source")
        refs = Data.default(Data.event(entry, "source_refs"), %{})

        %{
          kind: "runtime_message",
          runtime_message_id: runtime_id,
          type: kind,
          summary: summary,
          source: source,
          source_refs: refs
        }

      role === "assistant" ->
        model = Data.event(entry, "model")
        calls = Data.default(Data.event(entry, "tool_calls"), [])
        provider_metadata = Data.event(entry, "provider_meta")

        Data.merge(
          %{model: model, tool_calls: calls, provider_meta: provider_metadata},
          TranscriptCore.message_trace(entry)
        )

      role === "tool" ->
        tool = seed_tool_id(entry)
        Data.merge(%{tool_call_id: tool}, TranscriptCore.tool_trace(entry))

      true ->
        %{}
    end
  end

  @spec seed_message(map(), map(), term()) :: map()
  def seed_message(event, entry, id) do
    role = Data.event(entry, "role")

    content =
      if Map.get(entry, "role") === "runtime",
        do: Data.alias_val(entry, "content", "summary"),
        else: Data.event(entry, "content")

    source = Data.event(entry, "source_message_id")
    dedupe = Data.event(entry, "dedupe_key")
    ev_created = Data.event(entry, "created_at")
    created = if Data.truthy?(ev_created), do: ev_created, else: Data.event(event, "created_at")

    base = %{
      id: id,
      role: role,
      content: content,
      source_message_id: source,
      dedupe_key: dedupe,
      no_wake: true,
      created_at: created
    }

    Data.present(Data.merge(base, seed_role(role, entry)))
  end

  @spec transcript_seed(map(), map()) :: map()
  def transcript_seed(state, event) do
    input = Data.default(Data.event(event, "entries"), [])
    next = Data.default(Data.field(state, :next_message_id), 1)
    seen = Data.default(Data.field(state, :input_dedupe), %{__struct__: MapSet, map: %{}})
    seq = Data.default(Data.field(state, :last_seq), 0)

    {appended, next_id, dedupe, any?, last_seq} =
      Data.enum_fold(input, {[], next, seen, false, seq}, fn {msgs, n, s, found?, sq}, raw ->
        entry = Data.stringify(raw)
        keys = seed_keys(entry)

        if Data.dedupe_hit?(s, keys) do
          {msgs, n, s, found?, sq}
        else
          unstamped = seed_message(event, entry, n)
          sequence = Data.add(sq, 1)
          message = Map.put(unstamped, :seq, sequence)
          {[message | msgs], Data.add(n, 1), Data.add_dedupe(s, keys), true, sequence}
        end
      end)

    messages = Data.append(Data.default(Data.field(state, :messages), []), Enum.reverse(appended))
    st_created = Data.field(state, :created_at)
    created = if Data.truthy?(st_created), do: st_created, else: Data.event(event, "created_at")
    timestamp = if any?, do: Data.event(event, "created_at"), else: nil

    activity =
      if Data.truthy?(timestamp), do: timestamp, else: Data.field(state, :last_activity_at)

    seeded =
      Data.write!(state,
        created_at: Ops.metadata_seconds(created),
        last_activity_at: Ops.metadata_seconds(activity),
        messages: messages,
        next_message_id:
          Data.maximum(next_id, Data.default(Data.field(state, :next_message_id), 1)),
        last_seq: last_seq,
        input_dedupe: dedupe
      )

    Data.write!(seeded, live_context_bytes: TranscriptCore.recompute_bytes(seeded))
  end

  @spec runtime_keys(map()) :: [term()]
  def runtime_keys(event) do
    keys = [
      Data.event(event, "dedupe_key"),
      Data.event(event, "source_message_id"),
      Data.event(event, "runtime_message_id")
    ]

    Data.uniq(Enum.reject(keys, &Data.missing?/1))
  end

  @spec runtime_append(map(), map()) :: map()
  def runtime_append(state, event) do
    keys = runtime_keys(event)
    no_wake? = Data.event(event, "no_wake") === true
    id = Data.event(event, "message_id")
    runtime_id = Data.event(event, "runtime_message_id")
    runtime_type = Data.event(event, "runtime_message_type")
    dedupe_key = Data.event(event, "dedupe_key")
    source = Data.event(event, "source_message_id")
    summary = Data.event(event, "summary")
    content = Data.alias_val(event, "content", "summary")
    provider? = Data.event(event, "from_context_provider") === true
    content_kind = if provider?, do: Data.event(event, "content_kind"), else: nil

    fields =
      TranscriptCore.trace_fields(event, [
        "source_tool_call_id",
        "wait_id",
        "reason",
        "timeout_seconds",
        "deadline_ms",
        "source",
        "elapsed_ms",
        "overdue_ms",
        "tool_call_id",
        "tool_call_ids",
        "failed_tool_calls",
        "pending_external_callback_tool_calls",
        "failed_llm_call",
        "diagnostic_visibility",
        "public_summary",
        "visible_reply_origin",
        "trusted_origin",
        "trusted_origins",
        "trusted_origin_source_message_ids"
      ])

    source_refs = Data.default(Data.event(event, "source_refs"), %{})
    created = Data.event(event, "created_at")

    base = %{
      id: id,
      role: "runtime",
      kind: "runtime_message",
      runtime_message_id: runtime_id,
      type: runtime_type,
      dedupe_key: dedupe_key,
      source_message_id: source,
      summary: summary,
      content: content,
      accepted_input: Map.get(event, "accepted_input"),
      content_kind: content_kind,
      source_refs: source_refs,
      no_wake: if(no_wake?, do: true, else: nil),
      created_at: created
    }

    message = Data.present(Data.merge(base, fields))
    refs = Data.default(Data.field(state, :async_result_refs), %{})
    ref_key = Data.alias_val(event, "tool_call_id", "source_tool_call_id")
    ref = Data.get_in_map!(refs, ref_key)
    message = if ref === nil, do: message, else: Map.put(message, :result_seq, ref)
    appended = TranscriptCore.append_fields(state, event, message)
    dedupe = Data.add_dedupe(Data.field(state, :input_dedupe), keys)
    wait = if no_wake?, do: Data.field(state, :wait), else: nil
    updated = Data.write!(appended, input_dedupe: dedupe, wait: wait)

    updated
    |> TranscriptCore.bump_hwm(Data.event(event, "message_id"))
    |> Scope.reset_fresh(message)
  end

  @spec transcript_runtime(map(), map()) :: map()
  def transcript_runtime(state, event) do
    provider? = Map.get(event, "from_context_provider") === true

    cond do
      not provider? and Map.get(event, "from_queue") !== true ->
        state

      runtime_keys(event) == [] ->
        if provider? do
          Metadata.argument_error(
            "context provider runtime_message invalid: :runtime_message_identity_required"
          )
        else
          Metadata.argument_error(
            "runtime_message requires runtime_message_id, source_message_id, or dedupe_key"
          )
        end

      provider? and Data.event(event, "no_wake") !== true ->
        Metadata.argument_error(
          "context provider runtime_message invalid: :context_provider_runtime_message_must_be_no_wake"
        )

      true ->
        runtime_append(state, event)
    end
  end

  @spec delivery_dedupe(term(), term()) :: term()
  def delivery_dedupe(dedupe, nil), do: dedupe
  def delivery_dedupe(dedupe, id), do: Data.set_put(dedupe, id)

  @spec transcript_delivery(map(), map()) :: map()
  def transcript_delivery(state, event) do
    if Map.get(event, "from_queue") !== true do
      state
    else
      source = Data.event(event, "source_message_id")
      dedupe_key = Data.event(event, "dedupe_key")
      no_wake? = Data.event(event, "no_wake") === true
      id = Data.event(event, "message_id")
      role = Data.default(Data.event(event, "role"), "user")
      content = Data.event(event, "content")
      attachments = Data.event(event, "trusted_attachment_refs")
      origin = Data.event(event, "trusted_origin")
      created = Data.event(event, "created_at")
      delivered = Data.event(event, "delivered_at_ms")
      input_time = Data.event(event, "input_time")

      base = %{
        id: id,
        role: role,
        content: content,
        accepted_input: Map.get(event, "accepted_input"),
        trusted_attachment_refs: attachments,
        trusted_origin: origin,
        source_message_id: source,
        dedupe_key: dedupe_key,
        no_wake: if(no_wake?, do: true, else: nil),
        created_at: created,
        delivered_at_ms: delivered,
        input_time: input_time
      }

      message = Data.present(Data.merge(base, TranscriptCore.message_trace(event)))
      appended = TranscriptCore.append_fields(state, event, message)
      context = Map.get(event, "billing_context")

      billing =
        if is_map(context) and map_size(context) > 0,
          do: context,
          else: Data.default(Data.field(state, :billing_context), %{})

      dedupe =
        state
        |> Data.field(:input_dedupe)
        |> delivery_dedupe(source)
        |> delivery_dedupe(dedupe_key)

      wait = if no_wake?, do: Data.field(state, :wait), else: nil

      repair =
        if no_wake? or Map.get(message, :role) !== "user",
          do: Data.field(state, :visible_reply_repair),
          else: nil

      updated =
        Data.write!(appended,
          billing_context: billing,
          input_dedupe: dedupe,
          wait: wait,
          visible_reply_repair: repair
        )

      obligated = Replies.add_obligation(updated, Replies.source_entry(updated, message))

      obligated
      |> TranscriptCore.bump_hwm(Data.event(event, "message_id"))
      |> Scope.reset_fresh(message)
    end
  end
end
