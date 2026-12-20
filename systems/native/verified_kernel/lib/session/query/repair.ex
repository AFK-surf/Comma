defmodule SalixVerifiedKernel.Session.Query.Repair do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Activity, Async, Data, Effect, Json}
  alias SalixVerifiedKernel.Session.Query.Reply, as: ReplyQuery

  @scheduled_request_prefix "scheduled-task-safe-failure:"
  @scheduled_call_prefix "sched_fail_"

  def decode_args(raw) when is_binary(raw) do
    case Json.decode(raw) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  def decode_args(args) when is_map(args), do: args
  def decode_args(_), do: %{}

  def unwrap_call_envelope("call", args) do
    decoded = decode_args(args)
    tool = Data.default(Map.get(decoded, "tool"), Map.get(decoded, :tool))

    params =
      cond do
        Map.has_key?(decoded, "params") -> Map.get(decoded, "params")
        Map.has_key?(decoded, :params) -> Map.get(decoded, :params)
        true -> %{}
      end

    {Data.default(tool, "call"), decode_args(params)}
  end

  def unwrap_call_envelope(name, args), do: {name, decode_args(args)}

  def normalize_tool_call(call) when not is_map(call) do
    %{id: nil, name: nil, args: %{}}
  end

  def normalize_tool_call(call) do
    raw_args =
      call
      |> Map.get("args")
      |> Data.default(Map.get(call, :args))
      |> Data.default(%{})

    raw_name = Data.default(Map.get(call, "name"), Map.get(call, :name))
    {name, args} = unwrap_call_envelope(raw_name, raw_args)

    %{
      id: Data.default(Map.get(call, "id"), Map.get(call, :id)),
      name: name,
      args: args,
      source_call: call
    }
  end

  def tool_result_call_id(message) do
    Data.aliases(message, [:tool_call_id, "tool_call_id", :tool_use_id, "tool_use_id"])
  end

  def answered_ids(messages) do
    Data.enum_fold(messages, [], fn acc, message ->
      if Data.access!(message, :role) !== "tool" do
        acc
      else
        id = tool_result_call_id(message)
        if id === nil, do: acc, else: acc ++ [id]
      end
    end)
  end

  def async_answered_ids(calls) when not is_map(calls), do: []

  def async_answered_ids(calls) do
    calls
    |> Data.entries()
    |> Enum.reduce([], fn {_k, v}, acc ->
      if not is_map(v) do
        acc
      else
        id = Data.default(Map.get(v, "tool_call_id"), Map.get(v, :tool_call_id))
        if id === nil, do: acc, else: acc ++ [id]
      end
    end)
  end

  def running_async_calls(calls) when not is_map(calls), do: []

  def running_async_calls(calls) do
    calls
    |> Data.entries()
    |> Enum.map(&elem(&1, 1))
    |> Enum.filter(fn record ->
      is_map(record) and
        (Map.get(record, "completion_mode") === "external_callback" or
           Map.get(record, "status") in ["running", :running] or
           Map.get(record, :status) in ["running", :running])
    end)
    |> Enum.map(&Data.shallow_stringify/1)
  end

  def last_message_role(messages) do
    case List.last(Data.wrap(messages)) do
      message when is_map(message) -> Data.alias_val(message, :role, "role")
      _ -> nil
    end
  end

  def last_message_id(messages) do
    ids =
      messages
      |> Data.wrap()
      |> Enum.map(&Data.alias_val(&1, :id, "id"))
      |> Enum.filter(&is_integer/1)

    case ids do
      [] -> nil
      [first | rest] -> Enum.reduce(rest, first, &max/2)
    end
  end

  def repair_scan(state) do
    messages = Data.default(Map.get(state, :messages), [])
    answered = answered_ids(messages)
    async_calls = Data.default(Map.get(state, :async_tool_calls), %{})
    async_answered = async_answered_ids(async_calls)

    calls =
      Data.enum_fold(messages, [], fn acc, message ->
        if Data.access!(message, :role) !== "assistant" do
          acc
        else
          acc ++ Data.as_list(Data.default(Data.access!(message, :tool_calls), []))
        end
      end)

    missing =
      calls
      |> Enum.map(&normalize_tool_call/1)
      |> Enum.filter(fn call ->
        id = Map.get(call, :id)
        id !== nil and id not in answered and id not in async_answered
      end)
      |> Enum.reduce([], fn call, acc ->
        id = Map.get(call, :id)
        if Enum.any?(acc, &(Map.get(&1, :id) === id)), do: acc, else: acc ++ [call]
      end)

    %{
      "missing_calls" => missing,
      "running_async" => running_async_calls(async_calls),
      "last_message_role" => last_message_role(messages),
      "last_message_id" => last_message_id(messages),
      "visible_reply_intent?" => is_map(Map.get(state, :visible_reply_intent))
    }
  end

  # --- Scheduled-Task failure containment ---

  def present_string(raw) when is_binary(raw) do
    bytes = Data.trim(raw)
    if bytes == "", do: nil, else: bytes
  end

  def present_string(_), do: nil

  def string_value(value, key), do: Data.string_chars!(ReplyQuery.policy_value(value, key))

  def scheduled_call_id_for(request_id) when is_binary(request_id) do
    encoded =
      request_id
      |> Data.sha256()
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 22)

    @scheduled_call_prefix <> encoded
  end

  def scheduled_call_id?(raw) when is_binary(raw) do
    String.starts_with?(raw, @scheduled_call_prefix) or
      String.starts_with?(raw, @scheduled_request_prefix)
  end

  def scheduled_call_id?(_), do: false

  def pending_result?(result) do
    string_value(result, "status") in ["async_running", "running"]
  end

  def failure_result?(result) when is_map(result) do
    cond do
      ReplyQuery.policy_value(result, "error") === true -> true
      present_string(ReplyQuery.policy_value(result, "error_class")) !== nil -> true
      true -> string_value(result, "status") in ["error", "guidance"]
    end
  end

  def failure_result?(_), do: false

  def result_state(result) do
    cond do
      pending_result?(result) ->
        :pending

      failure_result?(result) or string_value(result, "status") === "cancelled" ->
        :failed

      string_value(result, "status") === "completed" ->
        :completed

      true ->
        :failed
    end
  end

  def message_state(messages, tool_call_id) do
    found =
      messages
      |> Data.wrap()
      |> Enum.reverse()
      |> Enum.reduce(nil, fn message, acc ->
        cond do
          acc !== nil ->
            acc

          string_value(message, "role") !== "tool" ->
            nil

          ReplyQuery.policy_value(message, "tool_call_id") !== tool_call_id ->
            nil

          true ->
            case string_value(message, "repair_outcome") do
              "contained_scheduled_task_failure" -> :completed
              "scheduled_task_failure_failed" -> :failed
              _ -> :pending
            end
        end
      end)

    if found === nil, do: :pending, else: found
  end

  def batch_ids(messages, current_id) do
    found =
      messages
      |> Data.wrap()
      |> Enum.reverse()
      |> Enum.reduce(nil, fn
        _message, acc when is_list(acc) ->
          acc

        message, nil ->
          calls = ReplyQuery.policy_value(message, "tool_calls")

          ids =
            if string_value(message, "role") === "assistant" and is_list(calls) do
              calls
              |> Data.wrap()
              |> Enum.map(fn call -> present_string(ReplyQuery.policy_value(call, "id")) end)
              |> Enum.filter(&scheduled_call_id?/1)
              |> Data.uniq()
            else
              []
            end

          if current_id in ids, do: ids, else: nil
      end)

    found || []
  end

  def scheduled_state(state, result) do
    current_id = present_string(ReplyQuery.policy_value(result, "id"))

    if not scheduled_call_id?(current_id) do
      :not_scheduled
    else
      messages = Data.default(Map.get(state, :messages), [])
      ids = batch_ids(messages, current_id)

      if ids == [] do
        :not_scheduled
      else
        states =
          Enum.map(ids, fn id ->
            if id === current_id do
              result_state(result)
            else
              case Async.resolve_result(state, id) do
                {:ok, record} -> result_state(record)
                _ -> message_state(messages, id)
              end
            end
          end)

        cond do
          :failed in states -> {:scheduled, :failed}
          Enum.all?(states, &(&1 === :completed)) -> {:scheduled, :completed}
          true -> {:scheduled, :pending}
        end
      end
    end
  end

  def async_completion_facts(state, result) do
    next_message_id = Data.default(Map.get(state, :next_message_id), 1)
    if not is_integer(next_message_id), do: Effect.fail(:badarith)
    repair = Map.get(state, :visible_reply_repair)

    %{
      "exhausted?" => Activity.repair_exhausted?(state),
      "phase" => ReplyQuery.phase(state),
      "scheduled" => scheduled_state(state, result),
      "next_hwm" => max(Data.integer_value(next_message_id) - 1, 0),
      "repair_revision" => ReplyQuery.non_neg_int(ReplyQuery.policy_value(repair, "revision")),
      "repair_diagnostic_hwm" =>
        ReplyQuery.non_neg_int(ReplyQuery.policy_value(repair, "diagnostic_hwm"))
    }
  end

  def table do
    [
      {"repair_scan", fn state, _ -> repair_scan(state) end},
      {"visible_reply_async_completion_facts", &async_completion_facts/2}
    ]
  end
end
