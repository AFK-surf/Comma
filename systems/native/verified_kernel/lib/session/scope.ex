defmodule SalixVerifiedKernel.Session.Scope do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Activity, Data}

  @spec normalize_scope(term()) :: [binary()]
  def normalize_scope(values) do
    flat =
      values
      |> Data.wrap()
      |> Enum.flat_map(fn
        xs when is_list(xs) -> xs
        other -> [other]
      end)

    strings = Enum.map(flat, &Data.string_chars!/1)

    strings
    |> Enum.reject(&Data.missing?/1)
    |> Data.uniq()
    |> Data.sorted()
  end

  @spec pending_input?(term()) :: boolean()
  def pending_input?(message) do
    role = Data.alias_val(message, :role, "role")
    if role in ["user", "runtime"], do: Data.access!(message, :no_wake) !== true, else: false
  end

  @spec scope_parts(term()) :: [term()]
  def scope_parts(message) do
    trusted =
      Data.default(
        Data.alias_val(
          message,
          :trusted_origin_source_message_ids,
          "trusted_origin_source_message_ids"
        ),
        []
      )

    case trusted do
      [_ | _] ->
        trusted

      _ ->
        candidates =
          Enum.map(
            [
              :source_message_id,
              "source_message_id",
              :runtime_message_id,
              "runtime_message_id",
              :dedupe_key,
              "dedupe_key",
              :id,
              "id"
            ],
            &Data.access!(message, &1)
          )

        selected =
          Enum.find_value(candidates, fn value ->
            cond do
              is_binary(value) and value != "" -> value
              is_integer(value) -> Integer.to_string(value)
              true -> nil
            end
          end)

        if selected === nil, do: [], else: [selected]
    end
  end

  @spec compacted_scope(map()) :: [binary()]
  def compacted_scope(state) do
    scope = Data.default(Data.field(state, :visible_reply_activation_scope), %{})
    compacted = Data.default(Data.field(state, :compacted_through), 0)
    ack = Data.default(Data.field(state, :last_ack_message_id), 0)

    if Data.greater?(compacted, ack) and is_map(scope) do
      scope
      |> Data.alias_val("source_message_ids", :source_message_ids)
      |> Data.default([])
      |> normalize_scope()
    else
      []
    end
  end

  @spec live_scope(map()) :: [binary()]
  def live_scope(state) do
    compacted = compacted_scope(state)
    messages = state |> Data.field(:messages) |> Data.wrap()
    ack = Data.default(Data.field(state, :last_ack_message_id), 0)

    selected =
      Enum.filter(messages, fn message ->
        id = Data.integer_value(Data.alias_val(message, :id, "id"))
        if Data.greater?(id, ack), do: pending_input?(message), else: false
      end)

    parts =
      Enum.reduce(selected, [], fn message, acc ->
        Enum.reverse(scope_parts(message)) ++ acc
      end)

    live = normalize_scope(parts)
    normalize_scope(compacted ++ live)
  end

  @spec unacked?(map()) :: boolean()
  def unacked?(state) do
    ack = Data.default(Data.field(state, :last_ack_message_id), 0)
    Data.greater?(Activity.high_watermark(state), ack)
  end

  @spec stored_scope(map()) :: [binary()]
  def stored_scope(state) do
    current =
      if Map.has_key?(state, :active_source_message_ids),
        do: Map.get(state, :active_source_message_ids),
        else: []

    if current !== [] do
      normalize_scope(current)
    else
      value = Data.field(state, :runaway_unsettled_streak)
      legacy = if is_map(value), do: value, else: %{}

      legacy
      |> Data.alias_val("key", "activation_key")
      |> Data.default([])
      |> normalize_scope()
    end
  end

  @spec activation_key(map()) :: [binary()]
  def activation_key(state) do
    current = normalize_scope(live_scope(state))

    cond do
      current != [] -> current
      unacked?(state) -> stored_scope(state)
      true -> []
    end
  end

  @spec reset_fresh(map(), map()) :: map()
  def reset_fresh(state, message) do
    if not pending_input?(message) do
      state
    else
      source = Data.alias_val(message, :source_tool_call_id, "source_tool_call_id")
      kind = Data.alias_val(message, :type, "type")

      repeated =
        if is_binary(source), do: Data.field(state, :repeated_tool_result_streak), else: nil

      rounds =
        if is_binary(source) or kind === "wait_expired",
          do: Data.field(state, :input_round_streak),
          else: nil

      current = activation_key(state)

      Data.write!(state,
        runaway_unsettled_streak: %{"count" => 0},
        repeated_tool_result_streak: repeated,
        input_round_streak: rounds,
        active_source_message_ids: current
      )
    end
  end
end
