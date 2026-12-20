defmodule SalixVerifiedKernel.Session.Fact do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Activity, Data, Ops}

  @spec bump_failure(map(), term(), boolean()) :: map()
  def bump_failure(state, hwm, terminal?) do
    if not is_integer(hwm) do
      %{"count" => 0, "hwm" => nil}
    else
      previous = Map.get(state, :llm_failure_streak)

      count =
        if is_map(previous) and Map.has_key?(previous, "count") and
             Map.get(previous, "hwm") === hwm do
          Data.add(Map.get(previous, "count"), 1)
        else
          1
        end

      %{"count" => count, "hwm" => hwm, "terminal" => terminal?}
    end
  end

  @spec runaway_streak(map(), map()) :: term()
  def runaway_streak(state, fact) do
    case Map.get(fact, "kind") do
      "runaway_unsettled_round" ->
        %{"count" => Data.add(Activity.unsettled_count(state), 1)}

      "runaway_guard_reset" ->
        %{"count" => 0}

      _ ->
        Data.field(state, :runaway_unsettled_streak)
    end
  end

  @spec mark_retry(term(), map()) :: term()
  def mark_retry(items, fact) do
    payload = Map.get(fact, "event")

    if Map.get(fact, "kind") === "provider_activation_retry" and is_map(payload) and
         Map.has_key?(payload, "queue_id") do
      Data.enum_map(items, fn item ->
        id = Data.integer_value(Data.alias_val(item, "queue_id", :queue_id))

        if Data.numeric_eq?(id, Map.get(payload, "queue_id")) do
          Data.put(item, "activation_retry_consumed", true)
        else
          item
        end
      end)
    else
      items
    end
  end

  @spec egress_key(term(), term(), term()) :: binary()
  def egress_key(group, conversation, sources) do
    hash = {1, group, conversation, sources} |> Data.deterministic() |> Data.sha256()
    "visible-reply-egress:" <> Base.url_encode64(hash, padding: false)
  end

  @spec put_egress(map(), map()) :: map()
  def put_egress(state, event) do
    payload = Map.get(event, "event")
    current = Data.default(Data.field(state, :visible_reply_egress_facts), %{})

    if Map.get(event, "kind") === "visible_reply_egress" and
         Map.get(event, "source") === "script_host" and
         Map.get(event, "method") === "im_api.internal.send_message" and
         is_map(payload) do
      key = Data.event(payload, "ownership_key")
      group = Data.event(payload, "agent_group_id")
      conversation = Data.event(payload, "conversation_id")
      sources = Data.event(payload, "source_message_ids")

      valid =
        if is_binary(group) and is_binary(conversation) and is_list(sources) do
          egress_key(group, conversation, sources)
        else
          false
        end

      if is_binary(key) and key === valid, do: Data.put(current, key, payload), else: current
    else
      current
    end
  end

  @spec session_event(map(), map()) :: map()
  def session_event(state, event) do
    selected =
      Data.select(
        event,
        ["event_id", "kind", "source", "method", "event", "stale", "created_at"],
        true
      )

    seq = Data.add(Data.default(Data.field(state, :last_seq), 0), 1)
    fact = Map.put(selected, "seq", seq)
    kind = Data.event(fact, "kind")

    streak =
      if kind === "llm_call_failed" do
        hwm = Activity.failure_hwm(fact)
        s0 = bump_failure(state, hwm, Activity.failure_terminal?(fact))
        payload = Map.get(fact, "event")

        s1 =
          if is_map(payload) and Map.get(payload, "error_class") === "billing_unavailable" do
            Map.put(s0, "billing_reason", Map.get(payload, "reason"))
          else
            s0
          end

        retry = if is_map(payload), do: Map.get(payload, "retry_at_ms"), else: nil
        if is_integer(retry), do: Map.put(s1, "retry_at_ms", retry), else: s1
      else
        nil
      end

    runaway = runaway_streak(state, fact)
    history = Data.append(Data.default(Data.field(state, :events), []), [fact])
    queue = mark_retry(Data.field(state, :input_queue), fact)
    egress = put_egress(state, event)

    state =
      if kind === "context_overflow_recovery_requested" do
        Data.write!(state, context_overflow_recovery: Map.get(fact, "event"))
      else
        state
      end

    terminal_ack =
      if kind in [
           "terminal_reply_delivered",
           "channel_onboarding_settled",
           "runtime_failure_reply_settled",
           "runtime_failure_disposed",
           "runtime_runaway_retired"
         ] do
        Data.event(Data.event(fact, "event"), "settled_ack_hwm")
      else
        Data.field(state, :terminal_reply_ack_hwm)
      end

    previous_attempt = Data.field(state, :runtime_failure_reply)
    failed_hwm = Activity.failure_hwm(fact)

    attempt =
      cond do
        kind in ["runtime_failure_reply_attempted", "runtime_failure_reply_settled"] ->
          Data.event(fact, "event")

        is_map(previous_attempt) and
          Map.get(previous_attempt, "failure_reason") === "model" and
            is_binary(Map.get(previous_attempt, "notification_outcome")) ->
          cond do
            kind === "provider_activation_retry" ->
              Map.put(previous_attempt, "resume_requested", true)

            kind === "llm_call_failed" ->
              previous_attempt
              |> Map.put("notification_hwm", failed_hwm)
              |> Map.put("resume_requested", false)

            true ->
              previous_attempt
          end

        true ->
          previous_attempt
      end

    timestamp = Data.event(event, "created_at")

    activity =
      if Data.truthy?(timestamp), do: timestamp, else: Data.field(state, :last_activity_at)

    Data.write!(state,
      events: history,
      last_seq: seq,
      llm_failure_streak: streak,
      input_queue: queue,
      runaway_unsettled_streak: runaway,
      visible_reply_egress_facts: egress,
      terminal_reply_ack_hwm: terminal_ack,
      runtime_failure_reply: attempt,
      last_activity_at: Ops.metadata_seconds(activity)
    )
  end
end
