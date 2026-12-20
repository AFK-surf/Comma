defmodule SalixVerifiedKernel.AgentLoop do
  @moduledoc """
  Agent control decisions over explicit data in pure Elixir.
  """

  alias SalixVerifiedKernel.AgentLoop.TerminalReply

  @forbidden_tool_event_types [
    "delivery",
    "queue_append",
    "user_message",
    "runtime_message",
    "queue_ack",
    "queue_consume",
    "archive_advance",
    "session_stamp"
  ]

  @doc """
  `{events, continue?, speculate?}` for a settling background result, given the
  completion owner of that call and of each sibling still in flight in this actor,
  and whether the session is idle in a wait (the session query `waiting?`).
  """
  def completion_wake(own_owner, sibling_owners, events, waiting?)
      when is_boolean(waiting?),
      do: completion_wake_raw(own_owner, sibling_owners, events, waiting?)

  @doc """
  `{:ok, args, binding | nil}` or `{:error, reason}` for one call against the
  terminal-reply scope from the session query `terminal_reply_context`.
  """
  def terminal_reply_admission(call, scope, flags) do
    case invoke(:terminal_reply_admission, {call, scope, flags}) do
      {:ok, result} -> result
      {:error, owner, code} -> raise ArgumentError, "verified kernel #{owner}: #{code}"
    end
  end

  @doc """
  `{:ok, target, params, reply_intent}` or `{:error, reason, target}` for
  the arguments of one `call` envelope.
  """
  def call_envelope(args) do
    case invoke(:call_envelope, args) do
      {:ok, result} -> result
      {:error, owner, code} -> raise ArgumentError, "verified kernel #{owner}: #{code}"
    end
  end

  def terminal_owner(owner_session, owner_call, session, call) do
    case invoke(:terminal_owner, {owner_session, owner_call, session, call}) do
      {:ok, result} -> result
      {:error, owner, code} -> raise ArgumentError, "verified kernel #{owner}: #{code}"
    end
  end

  # The runtime's logical references carry the same opaque identity contract.
  # This pure bridge does not start or depend on the runtime application.
  defguardp reference?(value)
            when is_reference(value) or is_struct(value, SystemsRuntime.Ref)

  def dependency_step({phase, expected}, {observed, event})
      when phase in [:running, :retained] and reference?(expected) and reference?(observed) and
             is_atom(event) do
    {next_phase, command} = dependency_transition({phase, expected}, {observed, event})
    {{next_phase, expected}, command}
  end

  def dependency_step(:retired, {observed, event})
      when reference?(observed) and is_atom(event),
      do: {:retired, :ignore}

  @doc false
  def invoke(:validate_tool_events, payload), do: {:ok, validate_tool_events(payload)}

  def invoke(:terminal_owner, {os, oc, s, c}) do
    if valid_identity?(os) and valid_identity?(oc) and valid_identity?(s) and valid_identity?(c) do
      {:ok, os === s and oc === c}
    else
      {:error, :agent_loop, "expected_identity"}
    end
  end

  def invoke(:dependency_step, {state, {token, event}})
      when is_binary(token) and is_atom(event) do
    case state do
      {phase, expected} when phase in [:running, :retained] and is_binary(expected) ->
        {next_phase, command} = dependency_transition({phase, expected}, {token, event})
        {:ok, {{next_phase, expected}, command}}

      :retired ->
        {:ok, {:retired, :ignore}}

      _ ->
        {:error, :agent_loop, "invalid_dependency_state"}
    end
  end

  def invoke(:terminal_reply_admission, {call, scope, flags}) do
    {:ok, TerminalReply.admit(call, scope, flags)}
  catch
    :schema_error -> {:error, :agent_loop, "invalid_terminal_reply_call"}
  end

  def invoke(:call_envelope, args) do
    {:ok, decode_call_envelope(args)}
  catch
    :schema_error -> {:error, :agent_loop, "invalid_call_envelope"}
  end

  def invoke(:completion_wake, {own, siblings, events, waiting}),
    do: {:ok, completion_wake_raw(own, siblings, events, waiting)}

  def invoke(_operation, _payload),
    do: {:error, :agent_loop, "invalid_agent_loop_request"}

  @doc false
  def validate_tool_events(events) when is_list(events), do: validate_tool_events_list(events)

  def validate_tool_events(_events),
    do: {:error, {:invalid_tool_side_effect_event, :not_a_list}}

  @doc false
  def type_key?(key) do
    TerminalReply.string_chars(key) == "type"
  catch
    :schema_error -> false
  end

  @doc false
  def round_step(:ready, :start), do: {:await_intent, :commit_intent}
  def round_step(:await_intent, :committed), do: {:await_tools, :execute_tools}
  def round_step(:await_tools, :executed), do: {:await_results, :commit_results}
  def round_step(:await_results, :committed), do: {:settled, :continue}

  def round_step(state, :failed) when state in [:await_intent, :await_tools, :await_results],
    do: {:failed, :stop}

  def round_step(state, _event), do: {state, :ignore}

  @doc false
  def classify_turn_outcome([call]) do
    if end_turn_call?(call) do
      case turn_decision(value_any(call, "args")) do
        nil -> :execute_tools
        settled -> {:settle, settled}
      end
    else
      :execute_tools
    end
  end

  def classify_turn_outcome(_calls), do: :execute_tools

  @doc false
  def decide_wait_extension(wait, busy, now_ms, ceiling_ms) do
    if not is_map(wait) or Map.get(wait, "source") != "wait_for" do
      :wake
    else
      timeout =
        case Map.get(wait, "timeout_seconds") do
          n when is_integer(n) and n > 0 -> n * 1000
          _ -> 60_000
        end

      extended = natural(wait, "extended_ms")
      remaining = integer_value(ceiling_ms) - extended
      step = min(timeout, max(remaining, 0))

      if step < 1000 or busy !== true do
        :wake
      else
        count = natural(wait, "extensions") + 1
        base = wait_base_id(wait)

        {:extend,
         wait
         |> Map.put("wait_id", "#{base}-x#{count}")
         |> Map.put("extended_from", base)
         |> Map.put("deadline_ms", integer_value(now_ms) + step)
         |> Map.put("extended_ms", extended + step)
         |> Map.put("extensions", count)}
      end
    end
  end

  @doc false
  def integer_value(n) when is_integer(n), do: n
  def integer_value(f) when is_float(f), do: trunc(f)

  def integer_value(raw) when is_binary(raw) do
    if String.valid?(raw) do
      {negative?, digits} =
        case raw do
          "-" <> rest -> {true, rest}
          "+" <> rest -> {false, rest}
          other -> {false, other}
        end

      if digits != "" and ascii_digits?(digits) do
        magnitude = String.to_integer(digits)
        if negative?, do: -magnitude, else: magnitude
      else
        0
      end
    else
      0
    end
  end

  def integer_value(_value), do: 0

  defp ascii_digits?(<<>>), do: true
  defp ascii_digits?(<<b, rest::binary>>) when b >= ?0 and b <= ?9, do: ascii_digits?(rest)
  defp ascii_digits?(_), do: false

  defp valid_identity?(value), do: is_nil(value) or is_binary(value)

  defp dependency_transition({:running, expected}, {observed, event})
       when expected === observed do
    case event do
      :result -> {:retained, :accept_result}
      :timeout -> {:retained, :accept_timeout}
      :down -> {:retained, :accept_down}
      _ -> {:running, :ignore}
    end
  end

  defp dependency_transition({phase, _expected}, _event), do: {phase, :ignore}

  defp completion_wake_raw(own, siblings, events, waiting) do
    due? = siblings |> wrap() |> Enum.any?(&activates?/1)
    hold? = due? and waiting !== true

    events =
      case events do
        xs when is_list(xs) and hold? -> Enum.map(xs, &hold_runtime_message/1)
        other -> other
      end

    {events, activates?(own), activates?(own) and not due?}
  end

  defp activates?(owner), do: owner != "direct_poll"

  defp hold_runtime_message(event) when is_map(event) do
    if Map.get(event, "type") == "queue_append" and Map.get(event, "kind") == "runtime_message" do
      Map.put(event, "wake", false)
    else
      event
    end
  end

  defp hold_runtime_message(event), do: event

  defp validate_tool_events_list([]), do: :ok

  defp validate_tool_events_list([event | rest]) do
    case validate_tool_event(event) do
      :ok -> validate_tool_events_list(rest)
      error -> error
    end
  end

  defp validate_tool_event(%MapSet{} = set) do
    Enum.reduce_while(MapSet.to_list(set), :ok, fn
      {k, kind}, :ok ->
        if kind in @forbidden_tool_event_types and type_key?(k) do
          {:halt, {:error, {:invalid_tool_side_effect_event, kind}}}
        else
          {:cont, :ok}
        end

      _other, :ok ->
        {:cont, :ok}
    end)
  end

  defp validate_tool_event(event) when is_map(event) and not is_struct(event) do
    Enum.reduce_while(event, :ok, fn {k, kind}, :ok ->
      if kind in @forbidden_tool_event_types and type_key?(k) do
        {:halt, {:error, {:invalid_tool_side_effect_event, kind}}}
      else
        {:cont, :ok}
      end
    end)
  end

  defp validate_tool_event(_event),
    do: {:error, {:invalid_tool_side_effect_event, :not_a_map}}

  defp decode_call_envelope(args) when not is_map(args),
    do: {:error, "call arguments must be an object", ""}

  defp decode_call_envelope(args) do
    intent = Map.take(args, ["reply_mode", "final_outcome"])
    envelope = unwrap_envelope(args)
    target = envelope |> value_any("tool") |> TerminalReply.text() |> TerminalReply.trim()

    cond do
      target == "" ->
        {:error, "'tool' is required", ""}

      target == "call" ->
        {:error,
         "call is the internal LLM tool envelope and cannot be nested; put the target business tool directly in the outer tool field",
         target}

      true ->
        params = value_any(envelope, "params")

        if is_map(params) do
          {:ok, target, params, intent}
        else
          {:error, "'params' is required and must be a JSON object", target}
        end
    end
  end

  defp unwrap_envelope(args) do
    nested = value_any(args, "params")
    tool = value_any(nested, "tool")

    if exact_envelope_keys?(args, ["params"]) and is_map(nested) and
         exact_envelope_keys?(nested, ["params", "tool"]) and
         is_binary(tool) and TerminalReply.trim(tool) != "" and
         is_map(value_any(nested, "params")) do
      nested
    else
      args
    end
  end

  defp exact_envelope_keys?(map, expected) when is_map(map) do
    keys = Enum.map(map, fn {k, _v} -> envelope_key(k) end)

    Enum.all?(keys, &(&1 != nil)) and length(keys) == length(expected) and
      Enum.all?(expected, fn name -> Enum.count(keys, &(&1 == name)) == 1 end)
  end

  defp exact_envelope_keys?(_map, _expected), do: false

  defp envelope_key("params"), do: "params"
  defp envelope_key(:params), do: "params"
  defp envelope_key("tool"), do: "tool"
  defp envelope_key(:tool), do: "tool"
  defp envelope_key(_key), do: nil

  defp end_turn_call?(call) do
    name = value_any(call, "name")
    name == "end_turn" or name == :end_turn
  end

  defp turn_decision(args) do
    with {:ok, carried} <- turn_reply(value_any(args, "reply")) do
      reason =
        case value_any(args, "reason") do
          raw when is_binary(raw) -> TerminalReply.trim(raw)
          _ -> ""
        end

      outcome = value_any(args, "outcome")
      no_reply? = value_any(args, "no_reply") === true

      base =
        cond do
          outcome == "done" ->
            %{outcome: "done", reason: nil}

          outcome == "blocked" and reason != "" ->
            %{outcome: "blocked", reason: reason}

          true ->
            nil
        end

      if is_nil(base) do
        nil
      else
        base =
          if is_nil(carried) and no_reply? and outcome == "done" do
            Map.put(base, :no_reply, true)
          else
            base
          end

        declined =
          case value_any(args, "declined_source_message_ids") do
            ids when is_list(ids) -> ids
            _ -> []
          end
          |> Enum.filter(fn
            raw when is_binary(raw) -> byte_size(raw) > 0
            _ -> false
          end)

        base =
          if is_nil(carried) and no_reply? and declined != [] do
            Map.put(base, :declined, declined)
          else
            base
          end

        if is_nil(carried), do: base, else: Map.put(base, :reply, carried)
      end
    else
      :error -> nil
    end
  end

  defp turn_reply(nil), do: {:ok, nil}

  defp turn_reply(raw) when is_map(raw) do
    tool = value_any(raw, "tool")
    params = value_any(raw, "params")

    if is_binary(tool) and tool != "" and is_map(params) do
      {:ok, %{"tool" => tool, "params" => params}}
    else
      :error
    end
  end

  defp turn_reply(_raw), do: :error

  defp natural(map, key) do
    case Map.get(map, key) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp wait_base_id(wait) do
    case Map.get(wait, "extended_from") do
      raw when is_binary(raw) and byte_size(raw) > 0 ->
        raw

      _ ->
        id = wait_text(Map.get(wait, "wait_id"))
        if id == "", do: "wait", else: id
    end
  end

  defp wait_text(raw) when is_binary(raw), do: raw
  defp wait_text(nil), do: ""
  defp wait_text(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp wait_text(n) when is_integer(n), do: Integer.to_string(n)
  defp wait_text(_value), do: ""

  defp value_any(map, key) when is_map(map) do
    case Map.get(map, key) do
      value when value in [nil, false] ->
        try do
          Map.get(map, String.to_existing_atom(key))
        rescue
          ArgumentError -> nil
        end

      value ->
        value
    end
  end

  defp value_any(_map, _key), do: nil

  defp wrap(list) when is_list(list), do: list
  defp wrap(nil), do: []
  defp wrap(value), do: [value]
end
