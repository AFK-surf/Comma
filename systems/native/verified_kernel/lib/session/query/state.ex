defmodule SalixVerifiedKernel.Session.Query.State do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    Activity,
    Async,
    Data,
    Effect,
    Queue,
    Replies,
    Scope,
    TranscriptCore
  }

  alias SalixVerifiedKernel.Session.Query.{Materialize, Round}

  defdelegate materialize(state, limit), to: Materialize

  # --- Field readers (StateCore.lean) ---

  def dual(value, key) when is_map(value) and is_binary(key) do
    Data.default(Data.get_in_map(value, key), Data.get_atom_key(value, key))
  end

  def dual(_value, _key), do: nil

  def pick(value, key) when is_binary(key) do
    Data.alias_atom_first(value, key)
  end

  def pick_text(value, key) when is_binary(key) do
    Data.alias_string_first(value, key)
  end

  def int_of(value), do: Data.integer_value(value)

  def message_id(message), do: int_of(pick(message, "id"))

  def enum_any(value, fun) do
    Data.enum_until(value, false, fn _acc, item ->
      if fun.(item), do: {false, true}, else: {true, false}
    end)
  end

  def take_up_to(_xs, limit) when limit <= 0, do: []
  def take_up_to(xs, limit), do: Enum.take(xs, limit)

  def split_while(fun, xs), do: split_while_loop(fun, [], xs)

  defp split_while_loop(_fun, acc, []), do: {Enum.reverse(acc), []}

  defp split_while_loop(fun, acc, [x | rest]) do
    if fun.(x), do: split_while_loop(fun, [x | acc], rest), else: {Enum.reverse(acc), [x | rest]}
  end

  def proper_list(value) when is_list(value) do
    if proper_list?(value), do: value, else: Effect.fail(:function_clause)
  end

  def proper_list(_value), do: Effect.fail(:function_clause)

  defp proper_list?([]), do: true
  defp proper_list?([_ | rest]), do: proper_list?(rest)
  defp proper_list?(_), do: false

  # --- Guards and streaks (StateCore.lean) ---

  def waiting?(state) do
    Data.field(state, :status) === :idle and is_map(Data.field(state, :wait))
  end

  def cap_reached?(name, fallback, count) do
    cap = Activity.configuration(name, fallback)
    if is_integer(cap) and Data.integer_value(cap) > 0, do: Data.at_most?(cap, count), else: false
  end

  def failures_exhausted?(state) do
    cap_reached?(:llm_failure_activation_cap, 3, Activity.failure_count(state))
  end

  def runaway_exhausted?(state) do
    cap_reached?(:runaway_unsettled_round_cap, 2, Activity.unsettled_count(state))
  end

  def repeated_exhausted?(state) do
    cap_reached?(
      :repeated_tool_result_cap,
      5,
      Activity.unsettled_count(state, :repeated_tool_result_streak)
    )
  end

  def round_budget_exhausted?(state) do
    cap_reached?(:input_round_cap, 120, Activity.unsettled_count(state, :input_round_streak))
  end

  def model_guard_exhausted?(state) do
    runaway_exhausted?(state) or repeated_exhausted?(state) or round_budget_exhausted?(state)
  end

  def retry_record(state) do
    if Data.at_most?(2, Data.field(state, :storage_format)) do
      Data.field(state, :llm_failure_streak)
    else
      facts = Data.as_list(Data.default(Data.field(state, :events), []))
      fact = List.last(facts)
      payload = if is_map(fact), do: Map.get(fact, "event"), else: nil

      if is_map(fact) and Map.get(fact, "kind") === "llm_call_failed" and is_map(payload) do
        %{
          "hwm" => Map.get(payload, "transcript_hwm"),
          "retry_at_ms" => Map.get(payload, "retry_at_ms")
        }
      else
        nil
      end
    end
  end

  def retry_at(state) do
    hwm = Activity.high_watermark(state)
    retry = retry_record(state)
    deadline = if is_map(retry), do: Map.get(retry, "retry_at_ms"), else: nil

    if is_map(retry) and Map.get(retry, "hwm") === hwm and is_integer(deadline) do
      if failures_exhausted?(state) or Activity.terminal_failure?(state),
        do: nil,
        else: deadline
    else
      nil
    end
  end

  def repair_required?(state) do
    repair = Data.field(state, :visible_reply_repair)
    is_map(repair) and Data.alias_val(repair, "status", :status) === "required"
  end

  def pending_visible_reply?(state) do
    intent = Data.field(state, :visible_reply_intent)

    if is_map(intent) do
      key = Data.alias_val(intent, "idempotency_key", :idempotency_key)
      scope = Data.alias_val(intent, "scope", :scope)
      is_binary(key) and is_map(scope)
    else
      false
    end
  end

  def phase_clean?(state) do
    repair = Data.field(state, :visible_reply_repair)

    if is_map(repair) do
      Data.string_chars!(dual(repair, "status")) !== "required"
    else
      true
    end
  end

  def obligation_pending?(state) do
    Data.entries(Replies.obligation_map(state)) != []
  end

  def has_running_async_tool?(state) do
    raw = Data.field(state, :async_tool_calls)
    calls = if is_map(raw), do: raw, else: %{}

    calls
    |> Data.entries()
    |> Enum.any?(fn {_k, v} ->
      status = if is_map(v), do: Map.get(v, "status"), else: nil
      status === "running" or status === :running
    end)
  end

  def terminal_reply_tail?(state) do
    hwm = Data.field(state, :terminal_reply_ack_hwm)

    if is_integer(hwm) and Data.integer_value(hwm) > 0 do
      expected = Data.sub(Data.field(state, :next_message_id), 1)

      if Data.numeric_eq?(hwm, expected) do
        Data.at_most?(hwm, Data.field(state, :last_ack_message_id))
      else
        false
      end
    else
      false
    end
  end

  # --- Transcript readers (StateCore.lean) ---

  def pending_assistant_id(state) do
    trailing =
      case Data.default(dual(state, "messages"), []) do
        messages when is_list(messages) -> Enum.reverse(messages)
        messages -> messages |> Data.enum_map(& &1) |> Enum.reverse()
      end

    ignorable? = fn message ->
      dual(message, "no_wake") === true and
        dual(message, "role") in ["user", "runtime", "summary"]
    end

    message =
      trailing
      |> Enum.drop_while(ignorable?)
      |> List.first()

    id = Data.default(dual(message, "id"), 0)
    phase = dual(message, "visible_reply_phase")

    if is_map(message) and dual(message, "role") === "assistant" and
         dual(message, "no_wake") !== true and
         Data.greater?(id, Data.default(dual(state, "last_ack_message_id"), 0)) and
         dual(message, "tool_calls") === [] and
         (phase === nil or phase === :clean or phase === "clean") do
      id
    else
      nil
    end
  end

  def decision_required?(state), do: is_integer(pending_assistant_id(state))

  def continuation_runnable?(state) do
    Data.field(state, :status) === :idle and
      retry_at(state) === nil and
      not terminal_reply_tail?(state) and
      not has_running_async_tool?(state) and
      not is_binary(Activity.billing_failure_reason(state)) and
      not (failures_exhausted?(state) or Activity.model_notification_parked?(state)) and
      not Activity.repair_exhausted?(state) and
      not model_guard_exhausted?(state)
  end

  def needs_continuation?(state) do
    if decision_required?(state) do
      continuation_runnable?(state)
    else
      messages = proper_list(Data.default(Data.field(state, :messages), []))
      last = List.last(messages)

      cond do
        not is_map(last) ->
          false

        Map.get(last, :role) === "tool" and Map.get(last, :no_wake) === true ->
          false

        Map.get(last, "role") === "tool" and Map.get(last, "no_wake") === true ->
          false

        Map.get(last, :role) === "tool" or Map.get(last, "role") === "tool" ->
          continuation_runnable?(state)

        true ->
          false
      end
    end
  end

  def has_pending_stable_input?(state) do
    ack = Data.default(Data.field(state, :last_ack_message_id), 0)

    enum_any(Data.default(Data.field(state, :messages), []), fn message ->
      if Data.greater?(message_id(message), ack),
        do: Scope.pending_input?(message),
        else: false
    end)
  end

  def repair_notice_owed?(state) do
    if is_map(Data.field(state, :runtime_failure_reply)) do
      false
    else
      people =
        state
        |> Replies.ledger_open()
        |> Enum.reject(fn entry -> is_map(entry) and Map.get(entry, "kind") === "task_card" end)

      if people == [] do
        false
      else
        Data.integer_value(Data.field(state, :next_message_id)) - 1 >
          Data.integer_value(Data.field(state, :last_ack_message_id))
      end
    end
  end

  def has_unprocessed_stable_work?(state) do
    cond do
      waiting?(state) -> false
      is_binary(Activity.billing_failure_reason(state)) -> false
      failures_exhausted?(state) or Activity.model_notification_parked?(state) -> false
      model_guard_exhausted?(state) -> false
      Activity.repair_exhausted?(state) -> repair_notice_owed?(state)
      is_integer(retry_at(state)) -> true
      has_pending_stable_input?(state) -> true
      needs_continuation?(state) -> true
      repair_required?(state) -> true
      true -> obligation_pending?(state)
    end
  end

  # --- Queue readers (StateCore.lean) ---

  def queue_wake?(item) when is_map(item) do
    value =
      cond do
        Map.has_key?(item, "wake") -> Map.get(item, "wake")
        Map.has_key?(item, :wake) -> Map.get(item, :wake)
        true -> true
      end

    value !== false
  end

  def queue_wake?(item), do: Effect.fail(:badmap, [item])

  def unacked_items(state) do
    ack = Data.default(Data.field(state, :queue_ack_id), 0)

    state
    |> Data.field(:input_queue)
    |> Data.wrap()
    |> Enum.filter(fn item -> Data.greater?(Queue.queue_item_id(item), ack) end)
    |> Data.sorted_by(&Queue.queue_item_id/1)
  end

  def has_unacked_wakeable?(state) do
    state |> unacked_items() |> Enum.any?(&queue_wake?/1)
  end

  def present_external_provider?(provider) do
    case Data.string_chars!(provider) do
      raw when is_binary(raw) ->
        text = Data.trim(raw)
        text != "" and text != "internal"

      _ ->
        Effect.fail(:badarg, [provider])
    end
  end

  def human_source_origin?(origin) when is_map(origin) do
    provider = pick_text(origin, "provider")
    actor_type = pick_text(origin, "source_actor_type")

    if present_external_provider?(provider) do
      true
    else
      provider === "internal" and actor_type === "user"
    end
  end

  def human_source_origin?(_origin), do: false

  def origin_thread(origin) when is_map(origin) do
    provider = pick_text(origin, "provider")

    if provider === "internal" do
      if pick_text(origin, "conversation_kind") !== "user_chat" do
        nil
      else
        conversation = pick_text(origin, "conversation_id")
        root = pick_text(origin, "thread_root_message_id")

        if is_binary(conversation) and conversation != "" and is_binary(root) and root != "" do
          ["internal", "user_chat", conversation, root]
        else
          nil
        end
      end
    else
      context = pick_text(origin, "provider_context")

      if not is_map(context) do
        nil
      else
        first = fn keys ->
          keys
          |> Enum.map(&pick_text(context, &1))
          |> Enum.find(&(is_binary(&1) and &1 != ""))
        end

        connect = first.(["connect_id"])
        place = first.(["channel_id", "chat_id", "wechat_id"])
        thread = first.(["thread_ts", "message_thread_id", "root_message_id"])

        cond do
          connect === nil or place === nil ->
            nil

          thread !== nil ->
            [provider, connect, place, thread]

          true ->
            chat_type = pick_text(context, "chat_type")

            if ((provider === "imessage" or provider === "wechat") and chat_type !== "group") or
                 chat_type in ["private", "p2p", "c2c"] do
              [provider, connect, place, "dm"]
            else
              nil
            end
        end
      end
    end
  end

  def origin_thread(_origin), do: nil

  def human_source_queue_item?(item) do
    payload = Data.stringify(Data.default(pick_text(item, "payload"), %{}))
    origin = Data.access!(payload, "trusted_origin")
    obligation = Data.access!(payload, "provider_reply_obligation")

    cond do
      pick_text(item, "kind") !== "user_message" -> false
      human_source_origin?(origin) -> true
      not is_map(obligation) -> false
      true -> present_external_provider?(Data.access!(obligation, "provider"))
    end
  end

  def human_source_wakeable?(item) do
    if queue_wake?(item), do: human_source_queue_item?(item), else: false
  end

  # --- Wait identity (StateCore.lean) ---

  def wait_fingerprint(wait) do
    payload = {
      Map.get(wait, "reason"),
      Map.get(wait, "deadline_ms"),
      Map.get(wait, "timeout_seconds"),
      Map.get(wait, "source"),
      Map.get(wait, "tool_call_id"),
      Map.get(wait, "tool_call_ids")
    }

    hash = payload |> Data.deterministic() |> Data.sha256()
    encoded = hash |> Base.url_encode64(padding: false) |> binary_part(0, 16)
    "fingerprint-" <> encoded
  end

  def wait_identity(wait) when is_map(wait) do
    stringified = Data.stringify(wait)
    id = Map.get(stringified, "wait_id")

    cond do
      is_binary(id) ->
        if Data.missing?(id), do: {:ok, wait_fingerprint(stringified)}, else: {:ok, id}

      id === nil ->
        {:ok, wait_fingerprint(stringified)}

      true ->
        {:error, :invalid_wait}
    end
  end

  def wait_identity(_wait), do: {:error, :invalid_wait}

  # --- Activation sources (StateCore.lean) ---

  def active_human_source_ids(state) do
    last_ack = Data.default(Data.field(state, :last_ack_message_id), 0)

    state
    |> Data.field(:messages)
    |> Data.wrap()
    |> Enum.reduce([], fn message, acc ->
      origin = pick(message, "trusted_origin")

      if Data.greater?(message_id(message), last_ack) and
           pick(message, "role") === "user" and
           Data.access!(message, :no_wake) !== true and
           Data.access!(message, "no_wake") !== true and
           human_source_origin?(origin) do
        acc ++ [pick(message, "source_message_id"), pick_text(origin, "source_message_id")]
      else
        acc
      end
    end)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Data.uniq()
    |> Data.sorted()
  end

  def activation_key_with(state, ids) do
    current = Scope.normalize_scope(Scope.normalize_scope(ids) ++ Scope.live_scope(state))

    cond do
      current != [] -> current
      Scope.unacked?(state) -> Scope.stored_scope(state)
      true -> []
    end
  end

  # --- Scheduler state (State.lean) ---

  def derived_state(state) do
    cond do
      Data.field(state, :status) === :active -> :active
      has_unacked_wakeable?(state) -> :queued
      waiting?(state) -> :waiting
      is_integer(retry_at(state)) -> :waiting
      has_unprocessed_stable_work?(state) -> :queued
      true -> :paused
    end
  end

  def recovery_wait(state) do
    retry = retry_at(state)
    wait = Data.field(state, :wait)
    calls = Data.default(Data.field(state, :async_tool_calls), %{})

    callback =
      if is_map(calls) do
        calls |> Data.entries() |> Enum.map(fn {_k, v} -> Async.capability_due_at(v) end)
      else
        []
      end

    wait_deadline = if is_map(wait), do: Map.get(wait, "deadline_ms"), else: nil
    deadlines = Enum.filter([retry, wait_deadline | callback], &is_integer/1)

    case deadlines do
      [] ->
        wait

      [first | rest] ->
        deadline =
          Enum.reduce(rest, first, fn value, acc ->
            if Data.integer_value(value) < Data.integer_value(acc), do: value, else: acc
          end)

        if wait_deadline === deadline, do: wait, else: %{"deadline_ms" => deadline}
    end
  end

  def activity_issue(state) do
    if Activity.activity(state) !== :failed do
      nil
    else
      billing = Activity.billing_failure_reason(state)

      cond do
        Activity.repair_exhausted?(state) ->
          "visible_reply_repair_exhausted"

        runaway_exhausted?(state) ->
          "runaway_guard_parked"

        repeated_exhausted?(state) ->
          "repeated_tool_result_parked"

        round_budget_exhausted?(state) ->
          "input_round_budget_parked"

        is_binary(billing) ->
          billing

        Activity.terminal_failure?(state) or failures_exhausted?(state) or
            Activity.model_notification_parked?(state) ->
          "model_connection_failed"

        true ->
          nil
      end
    end
  end

  def monitored_signature(state) do
    case Activity.activity(state) do
      :paused -> :stopped
      :failed -> {:error, Data.default(activity_issue(state), "runtime_failed")}
      _ -> :active
    end
  end

  # --- Context size (State.lean) ---

  def estimated_tokens(state) do
    bytes = TranscriptCore.context_bytes(state)

    if is_integer(bytes) do
      div(Data.integer_value(bytes), 4)
    else
      Effect.fail(:badarith)
    end
  end

  def observed_prompt_tokens(state, model \\ nil) do
    messages = state |> Data.field(:messages) |> Data.wrap() |> Enum.reverse()

    found =
      Materialize.find_first(
        fn message ->
          if pick(message, "role") !== "assistant" do
            false
          else
            tokens = pick(message, "input_tokens")
            is_integer(tokens) and Data.integer_value(tokens) > 0
          end
        end,
        messages
      )

    cond do
      found === nil ->
        0

      model !== nil and pick(found, "model") !== model ->
        0

      true ->
        tokens = pick(found, "input_tokens")
        sequence = pick(found, "request_summary_sequence")
        watermark = pick(found, "request_compacted_through")
        current_seq = Data.default(Data.field(state, :summary_sequence), 0)
        current_wm = Data.default(Data.field(state, :compacted_through), 0)

        cond do
          is_integer(sequence) and is_integer(watermark) and
            Data.numeric_eq?(sequence, current_seq) and
              Data.numeric_eq?(watermark, current_wm) ->
            tokens

          sequence === nil and watermark === nil and
            Data.numeric_eq?(current_seq, 0) and Data.numeric_eq?(current_wm, 0) ->
            tokens

          true ->
            0
        end
    end
  end

  # --- Work index (State.lean) ---

  def async_work_reasons(state) do
    raw = Data.field(state, :async_tool_calls)
    calls = if is_map(raw), do: raw, else: %{}

    calls
    |> Data.entries()
    |> Enum.flat_map(fn {_k, record} ->
      if is_map(record) do
        status = Map.get(record, "status")
        running? = status === "running" or status === :running

        if Map.get(record, "completion_mode") === "external_callback" do
          if(running?, do: ["external_callback_tool_call"], else: []) ++
            if is_integer(Async.capability_due_at(record)),
              do: ["capability_deadline"],
              else: []
        else
          if running?, do: ["process_local_background_tool_run"], else: []
        end
      else
        []
      end
    end)
  end

  def work_reasons(state) do
    parked? =
      cond do
        is_integer(retry_at(state)) ->
          true

        is_binary(Activity.billing_failure_reason(state)) or failures_exhausted?(state) or
            Activity.model_notification_parked?(state) ->
          true

        Activity.repair_exhausted?(state) ->
          true

        true ->
          model_guard_exhausted?(state)
      end

    flag = fn name, cond? -> if cond?, do: [name], else: [] end

    unacked = flag.("unacked_queue_item", has_unacked_wakeable?(state))
    active = flag.("active_round", Data.field(state, :status) === :active)
    deadline = flag.("wait_deadline", is_map(Data.field(state, :wait)))
    stable = flag.("stable_input_pending", has_pending_stable_input?(state) and not parked?)
    obligation = flag.("provider_reply_obligation", obligation_pending?(state) and not parked?)
    continuation = flag.("transcript_continuation", needs_continuation?(state))
    retry = flag.("llm_retry", is_integer(retry_at(state)))
    repair = flag.("visible_reply_repair", repair_required?(state) and not parked?)
    attempt = Data.field(state, :runtime_failure_reply)

    failure =
      flag.(
        "runtime_failure_reply",
        (is_map(attempt) and not is_binary(Map.get(attempt, "notification_outcome"))) or
          (Round.failure_reason(state) !== nil and
             Data.integer_value(Data.field(state, :next_message_id)) - 1 >
               Data.integer_value(Data.field(state, :last_ack_message_id)))
      )

    commit = flag.("visible_reply_commit", pending_visible_reply?(state))

    Data.uniq(
      unacked ++
        active ++
        deadline ++
        stable ++
        obligation ++
        continuation ++
        retry ++
        repair ++
        commit ++
        failure ++
        async_work_reasons(state)
    )
  end

  # --- Transcript projections (State.lean) ---

  def covered_seq(state, compacted_through) do
    messages = Data.default(Data.field(state, :messages), [])

    found =
      Data.enum_find(messages, fn message ->
        if Data.greater?(Data.default(Data.access!(message, :id), 0), compacted_through) do
          is_integer(Data.access!(message, :seq))
        else
          false
        end
      end)

    last_seq = Data.default(Data.field(state, :last_seq), 0)

    candidate =
      if found === nil, do: last_seq, else: Data.sub(Map.get(found, :seq), 1)

    Data.minimum(
      Data.maximum(candidate, Data.default(Data.field(state, :compacted_seq), 0)),
      last_seq
    )
  end

  def total_message_count(state) do
    chunks = Data.as_list(Data.default(Data.field(state, :archive_chunks), []))
    catalog = Data.as_list(Data.default(Data.field(state, :segment_catalog), []))

    archived =
      Enum.reduce(chunks ++ catalog, 0, fn
        [_a, _b, messages | _], acc when is_integer(messages) -> Data.add(acc, messages)
        _, acc -> acc
      end)

    Data.add(archived, length(Data.as_list(Data.default(Data.field(state, :messages), []))))
  end

  # --- Wait timeouts (State.lean) ---

  def consecutive_timeouts(state) do
    messages = proper_list(Data.field(state, :messages))
    timeout_tail(0, Enum.reverse(messages))
  end

  defp timeout_tail(count, []), do: count

  defp timeout_tail(count, [message | rest]) do
    role = pick(message, "role")

    cond do
      role === "assistant" or role === "tool" ->
        timeout_tail(count, rest)

      role !== "runtime" ->
        count

      pick(message, "type") === "wait_expired" ->
        timeout_tail(Data.add(count, 1), rest)

      true ->
        kind = pick(message, "type")

        if kind !== "tool_call_completed" and kind !== "tool_call_failed" do
          count
        else
          refs = Data.default(pick(message, "source_refs"), %{})

          if pick(refs, "tool_name") === "im_api.internal.send_message" do
            timeout_tail(count, rest)
          else
            count
          end
        end
    end
  end

  # --- Registry ---

  def table do
    [
      {"derived_state", fn state, _ -> derived_state(state) end},
      {"waiting?", fn state, _ -> waiting?(state) end},
      {"llm_retry_at_ms", fn state, _ -> retry_at(state) end},
      {"recovery_wait", fn state, _ -> recovery_wait(state) end},
      {"activity_status", fn state, _ -> Activity.activity(state) end},
      {"activity_issue", fn state, _ -> activity_issue(state) end},
      {"monitored_activity_signature", fn state, _ -> monitored_signature(state) end},
      {"context_byte_size", fn state, _ -> TranscriptCore.context_bytes(state) end},
      {"estimated_tokens", fn state, _ -> estimated_tokens(state) end},
      {"observed_prompt_tokens", fn state, _ -> observed_prompt_tokens(state) end},
      {"work_reasons", fn state, _ -> work_reasons(state) end},
      {"has_unacked_wakeable_input?", fn state, _ -> has_unacked_wakeable?(state) end},
      {"unacked_queue_items", fn state, _ -> unacked_items(state) end},
      {"materialize_pending_input_events",
       fn state, args ->
         cond do
           args === nil ->
             Materialize.materialize(state, 100)

           is_integer(args) and Data.integer_value(args) > 0 ->
             Materialize.materialize(state, Data.integer_value(args))

           true ->
             Effect.fail(:function_clause)
         end
       end},
      {"wait_identity",
       fn state, _ ->
         wait = Data.field(state, :wait)
         if is_map(wait), do: wait_identity(wait), else: nil
       end},
      {"active_human_source_ids", fn state, _ -> active_human_source_ids(state) end},
      {"needs_transcript_continuation?", fn state, _ -> needs_continuation?(state) end},
      {"visible_reply_repair_required?", fn state, _ -> repair_required?(state) end},
      {"visible_reply_repair_exhausted?", fn state, _ -> Activity.repair_exhausted?(state) end},
      {"pending_visible_reply?", fn state, _ -> pending_visible_reply?(state) end},
      {"current_activation_key", fn state, args -> activation_key_with(state, args) end},
      {"consecutive_unsettled_rounds", fn state, _ -> Activity.unsettled_count(state) end},
      {"runaway_unsettled_rounds_exhausted?", fn state, _ -> runaway_exhausted?(state) end},
      {"consecutive_repeated_tool_results",
       fn state, _ -> Activity.unsettled_count(state, :repeated_tool_result_streak) end},
      {"repeated_tool_results_exhausted?", fn state, _ -> repeated_exhausted?(state) end},
      {"rounds_since_fresh_input",
       fn state, _ -> Activity.unsettled_count(state, :input_round_streak) end},
      {"input_round_budget_exhausted?", fn state, _ -> round_budget_exhausted?(state) end},
      {"repeated_tool_result_tool",
       fn state, _ ->
         streak = Data.field(state, :repeated_tool_result_streak)
         name = if is_map(streak), do: Map.get(streak, "tool_name"), else: nil
         if is_map(streak) and is_binary(name), do: name, else: nil
       end},
      {"consecutive_llm_failures", fn state, _ -> Activity.failure_count(state) end},
      {"llm_failures_exhausted?", fn state, _ -> failures_exhausted?(state) end},
      {"llm_failure_terminal?", fn state, _ -> Activity.terminal_failure?(state) end},
      {"has_unprocessed_stable_work?", fn state, _ -> has_unprocessed_stable_work?(state) end},
      {"has_pending_stable_input?", fn state, _ -> has_pending_stable_input?(state) end},
      {"lookup_async_call",
       fn state, args ->
         if is_binary(args),
           do: Async.resolve_result(state, args),
           else: Effect.fail(:function_clause)
       end},
      {"covered_seq", &covered_seq/2},
      {"total_message_count", fn state, _ -> total_message_count(state) end},
      {"human_source_origin?", fn _, args -> human_source_origin?(args) end},
      {"origin_thread", fn _, args -> origin_thread(args) end},
      {"pending_assistant_id", fn state, _ -> pending_assistant_id(state) end},
      {"decision_required?", fn state, _ -> decision_required?(state) end},
      {"consecutive_timeouts", fn state, _ -> consecutive_timeouts(state) end},
      {"conversation_sources", fn state, _ -> Data.field(state, :conversation_sources) end}
    ]
  end
end
