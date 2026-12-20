defmodule SalixVerifiedKernel.Session.Activity do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect}

  @spec failure_hwm(term()) :: integer() | nil
  def failure_hwm(fact) do
    payload = Data.get_in_map(fact, "event")

    if not is_map(payload) do
      nil
    else
      value = Data.alias_val(payload, "transcript_hwm", :transcript_hwm)
      if value === nil, do: nil, else: Data.integer_value(value)
    end
  end

  @spec failure_terminal?(term()) :: boolean()
  def failure_terminal?(fact) do
    payload = Data.get_in_map(fact, "event")

    cond do
      not is_map(payload) -> false
      Map.has_key?(payload, "retryable") -> Map.get(payload, "retryable") === false
      true -> Map.get(payload, :retryable) === false
    end
  end

  @spec high_watermark(map()) :: number()
  def high_watermark(state) do
    Data.sub(Data.default(Data.field(state, :next_message_id), 1), 1)
  end

  @spec failure_count(map()) :: number()
  def failure_count(state) do
    hwm = high_watermark(state)
    format = Map.get(state, :storage_format)

    if is_integer(format) and format >= 2 do
      streak = Data.field(state, :llm_failure_streak)
      count = if is_map(streak), do: Map.get(streak, "count"), else: nil

      if is_integer(count) and is_map(streak) and Map.get(streak, "hwm") === hwm,
        do: count,
        else: 0
    else
      facts = state |> Data.field(:events) |> Data.wrap() |> Enum.reverse()

      Data.enum_until(facts, 0, fn count, fact ->
        if is_map(fact) and Map.get(fact, "kind") === "llm_call_failed" and
             Data.numeric_eq?(failure_hwm(fact), hwm) do
          {true, Data.add(count, 1)}
        else
          {false, count}
        end
      end)
    end
  end

  @spec terminal_failure?(map()) :: boolean()
  def terminal_failure?(state) do
    format = Map.get(state, :storage_format)

    if is_integer(format) and format >= 2 do
      streak = Data.field(state, :llm_failure_streak)

      if is_map(streak) and Map.get(streak, "terminal") === true and Map.has_key?(streak, "hwm") do
        Data.numeric_eq?(Map.get(streak, "hwm"), high_watermark(state))
      else
        false
      end
    else
      hwm = high_watermark(state)
      fact = state |> Data.field(:events) |> Data.wrap() |> List.last()

      if is_map(fact) and Map.get(fact, "kind") === "llm_call_failed" and
           Data.numeric_eq?(failure_hwm(fact), hwm) do
        failure_terminal?(fact)
      else
        false
      end
    end
  end

  @spec model_notification_parked?(map()) :: boolean()
  def model_notification_parked?(state) do
    attempt = Data.field(state, :runtime_failure_reply)

    if not is_map(attempt) or
         Map.get(attempt, "failure_reason") !== "model" or
         not is_binary(Map.get(attempt, "notification_outcome")) or
         Map.get(attempt, "resume_requested") === true do
      false
    else
      hwm = Map.get(attempt, "notification_hwm")

      if not is_integer(hwm) do
        false
      else
        messages = state |> Data.field(:messages) |> Data.default([]) |> Data.wrap()

        not Enum.any?(messages, fn message ->
          if is_map(message) do
            id = Data.default(Map.get(message, :id), Map.get(message, "id"))
            no_wake = Data.default(Map.get(message, :no_wake), Map.get(message, "no_wake"))
            role = Data.default(Map.get(message, :role), Map.get(message, "role"))

            Data.integer_value(id) > hwm and no_wake !== true and
              role in ["user", "runtime", "assistant"]
          else
            false
          end
        end)
      end
    end
  end

  @spec billing_failure_reason(map()) :: term()
  def billing_failure_reason(state) do
    cond do
      terminal_failure?(state) ->
        reason = state |> Data.field(:llm_failure_streak) |> Data.get_in_map("billing_reason")
        if is_binary(reason), do: reason, else: parked_billing_reason(state)

      true ->
        parked_billing_reason(state)
    end
  end

  defp parked_billing_reason(state) do
    if model_notification_parked?(state) do
      state |> Data.field(:runtime_failure_reply) |> Data.get_in_map("billing_reason")
    else
      nil
    end
  end

  @spec repair_exhausted?(map()) :: boolean()
  def repair_exhausted?(state) do
    repair = Map.get(state, :visible_reply_repair)
    if is_map(repair), do: Data.alias_val(repair, "status", :status) === "exhausted", else: false
  end

  @spec streak_count(term()) :: integer()
  def streak_count(value) do
    count = if is_map(value), do: Map.get(value, "count"), else: nil
    if is_integer(count) and count > 0, do: count, else: 0
  end

  @spec unsettled_count(map(), atom()) :: integer()
  def unsettled_count(state, field_name \\ :runaway_unsettled_streak) do
    ack = Data.default(Data.field(state, :last_ack_message_id), 0)
    hwm = high_watermark(state)
    if Data.greater?(hwm, ack), do: streak_count(Data.field(state, field_name)), else: 0
  end

  @spec retry_scheduled?(map()) :: boolean()
  def retry_scheduled?(state) do
    hwm = high_watermark(state)
    modern? = Data.at_most?(2, Data.field(state, :storage_format))

    retry =
      if modern? do
        Data.field(state, :llm_failure_streak)
      else
        facts = state |> Data.field(:events) |> Data.default([]) |> Data.as_list()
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

    is_map(retry) and Map.get(retry, "hwm") === hwm and is_integer(Map.get(retry, "retry_at_ms"))
  end

  @spec configuration(atom(), integer()) :: term()
  def configuration(name, fallback) when is_atom(name) and is_integer(fallback) do
    Effect.observe({:config, :salix_agent, name, fallback})
  end

  @spec activity(map()) :: atom()
  def activity(state) do
    cond do
      Map.get(state, :status) === :active ->
        current = Map.get(state, :activity_status)
        if current in [:thinking, :execution, :messaging], do: current, else: :thinking

      Map.get(state, :status) === :idle and is_map(Map.get(state, :wait)) ->
        :waiting

      true ->
        activity_idle(state)
    end
  end

  defp activity_idle(state) do
    cond do
      cap_exhausted?(configuration(:llm_failure_activation_cap, 3), fn -> failure_count(state) end) ->
        :failed

      terminal_failure?(state) or model_notification_parked?(state) ->
        :failed

      repair_exhausted?(state) ->
        :failed

      cap_exhausted?(configuration(:runaway_unsettled_round_cap, 2), fn ->
        unsettled_count(state)
      end) ->
        :failed

      cap_exhausted?(configuration(:repeated_tool_result_cap, 5), fn ->
        unsettled_count(state, :repeated_tool_result_streak)
      end) ->
        :failed

      cap_exhausted?(configuration(:input_round_cap, 120), fn ->
        unsettled_count(state, :input_round_streak)
      end) ->
        :failed

      retry_scheduled?(state) ->
        :waiting

      true ->
        :paused
    end
  end

  defp cap_exhausted?(cap, count_fun) do
    is_integer(cap) and cap > 0 and Data.at_most?(cap, count_fun.())
  end

  @spec after_event(map(), map(), map()) :: map()
  def after_event(previous, next, event) do
    derived = Data.write!(next, activity_status: activity(next))
    before = activity(previous)
    after_status = activity(derived)

    if before === after_status do
      derived
    else
      timestamp =
        Data.aliases(event, [
          "created_at",
          "updated_at",
          "activity_status_updated_at",
          "status_updated_at"
        ])

      if is_integer(timestamp) do
        Data.write!(derived, activity_status_updated_at: timestamp)
      else
        derived
      end
    end
  end
end
