defmodule SalixVerifiedKernel.Session.RepairHost do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Async, Data, Effect, Json, Settlement}
  alias SalixVerifiedKernel.Session.Query.Round

  @unavailable_text "The external request result could not be confirmed. Please try again."

  defp call_id(record) do
    Data.default(Map.get(record, "tool_call_id"), Map.get(record, :tool_call_id))
  end

  def execution_result(record) do
    status = Map.get(record, "status")

    result =
      record
      |> Map.get("result")
      |> Data.default(%{})
      |> Data.put("status", status)
      |> Map.put("error", status != "completed")

    keep = fn acc, key ->
      if Map.has_key?(acc, key), do: acc, else: Map.put(acc, key, Map.get(record, key))
    end

    result |> then(&keep.(&1, "error_class")) |> then(&keep.(&1, "error_message"))
  end

  def callback_handoff?(result) when not is_map(result), do: false

  def callback_handoff?(result) do
    status = Data.default(Map.get(result, "status"), Map.get(result, :status))

    events =
      case Data.default(Map.get(result, :events), Map.get(result, "events")) do
        xs when is_list(xs) -> xs
        _ -> []
      end

    status == "async_running" and
      Enum.any?(events, fn event ->
        is_map(event) and Map.get(event, "type") == "async_tool_call_started"
      end)
  end

  defp clock, do: Data.integer_value(Effect.observe(:clock))

  defp failure_reply_result(state, attempt) do
    id = Map.get(attempt, "tool_call_id")

    record =
      case Async.resolve_result(state, id) do
        {:ok, rec} -> rec
        {:archived, seq} -> Effect.observe({:archived_record, seq})
        _ -> nil
      end

    if is_map(record) and Round.terminal_async_status?(Map.get(record, "status")) do
      Map.put(execution_result(record), "id", id)
    else
      case Effect.observe({:staged_result, attempt}) do
        {:ok, result} ->
          if callback_handoff?(result), do: nil, else: Data.put(result, :id, id)

        _ ->
          nil
      end
    end
  end

  def guard_recovery(state, live) do
    attempt = Data.field(state, :runtime_failure_reply)

    cond do
      is_map(attempt) and is_binary(Map.get(attempt, "notification_outcome")) ->
        []

      is_map(attempt) and is_binary(Map.get(attempt, "tool_call_id")) ->
        ids = Settlement.notice_ids(attempt)
        live_list = Data.wrap(live)

        if Enum.any?(ids, &(&1 in live_list)) do
          []
        else
          results =
            Enum.flat_map(ids, fn id ->
              case failure_reply_result(state, Map.put(attempt, "tool_call_id", id)) do
                result when is_map(result) -> [result]
                _ -> []
              end
            end)

          now = clock()

          cleanup =
            state
            |> Settlement.guard_cleanup_events({results, now})
            |> Data.default([])
            |> Data.as_list()

          Data.default(Settlement.guard_settlement(state, results, cleanup), [])
        end

      true ->
        Data.default(Settlement.guard_local_settlement(state), [])
    end
  end

  def execution_fields(request) do
    settlement = Map.get(request, "settlement_deadline_ms")
    expires = Map.get(request, "expires_at")

    deadline =
      cond do
        not is_map(Map.get(request, "result")) and is_integer(settlement) -> settlement
        is_integer(expires) -> expires * 1000
        true -> 1
      end

    %{
      "capability_request_id" => Map.get(request, "request_id"),
      "capability_deadline_ms" => deadline
    }
  end

  defp sync_event(sid, record, fields) do
    Data.merge(fields, %{
      "type" => "capability_request_sync",
      "session_id" => sid,
      "tool_call_id" => call_id(record)
    })
  end

  def capability_observation(state, record) do
    sid = Data.field(state, :session_id)
    id = call_id(record)
    terminal = Round.terminal_async_status?(Map.get(record, "status"))
    result = if terminal, do: execution_result(record), else: nil

    case Effect.observe({:reconcile_capability, id, result}) do
      {:ok, :not_found} ->
        events =
          if Map.get(record, "completion_mode") == "external_callback" or
               is_integer(Map.get(record, "capability_retry_at_ms")) do
            [sync_event(sid, record, %{"settled" => true})]
          else
            []
          end

        {%{"state" => "absent", "events" => events}, nil}

      {:ok, request} ->
        if not is_map(request), do: Effect.fail(:function_clause)
        settled = is_map(Map.get(request, "result"))
        fields = Map.put(execution_fields(request), "completion_mode", "external_callback")

        sync =
          sync_event(
            sid,
            record,
            Data.merge(fields, %{
              "settled" => settled,
              "capability_retry_at_ms" =>
                if(terminal and not settled,
                  do: Map.get(fields, "capability_deadline_ms"),
                  else: nil
                ),
              "capability_sync_failed" => false,
              "capability_error_since_ms" => nil
            })
          )

        kind =
          cond do
            terminal -> "settled"
            settled -> "terminal"
            true -> "pending"
          end

        {%{
           "state" => kind,
           "record" => Data.merge(record, fields),
           "result" => Map.get(request, "result"),
           "events" => [sync]
         }, nil}

      {:error, reason} ->
        now = clock()
        since = Data.default(Map.get(record, "capability_error_since_ms"), now)
        exhausted = now - Data.integer_value(since) >= 30_000

        fields = %{
          "completion_mode" => "external_callback",
          "capability_error_since_ms" => since,
          "capability_retry_at_ms" => now + 5_000,
          "capability_sync_failed" => exhausted
        }

        err_result = %{
          "id" => id,
          "name" => Map.get(record, "tool_name"),
          "status" => "error",
          "error" => true,
          "error_class" => "capability_request_unavailable",
          "content" => @unavailable_text,
          "public_summary" => @unavailable_text,
          "error_message" => "Capability request reconciliation exceeded its retry budget",
          "diagnostic_visibility" => "user_reportable"
        }

        {%{
           "state" => if(exhausted, do: "unknown", else: "unavailable"),
           "record" => Data.merge(record, fields),
           "result" => err_result,
           "events" => [sync_event(sid, record, fields)]
         }, if(exhausted, do: reason, else: nil)}

      _ ->
        Effect.fail(:invalid_observation)
    end
  end

  defp flat_order(value, depth \\ 0)
  defp flat_order(_value, depth) when depth > 64, do: Effect.fail(:invalid_term_depth)

  defp flat_order(xs, depth) when is_list(xs) do
    Enum.map(xs, &flat_order(&1, depth + 1))
  end

  defp flat_order(map, depth) when is_map(map) do
    pairs = Enum.map(:maps.to_list(map), fn {k, v} -> {k, flat_order(v, depth + 1)} end)

    if length(pairs) > 32 do
      Map.new(pairs)
    else
      ordered = Map.new(pairs)
      keys = Data.sorted_keys(Enum.map(pairs, &elem(&1, 0)))
      Enum.map(keys, fn k -> {k, Map.get(ordered, k)} end)
    end
  end

  defp flat_order(value, _depth), do: value

  defp encode_ordered(value) do
    case encode_ordered_json(flat_order(value)) do
      bytes when is_binary(bytes) -> bytes
      nil -> Effect.fail(:badarg)
    end
  end

  defp encode_ordered_json(pairs) when is_list(pairs) do
    cond do
      pairs == [] ->
        "[]"

      Enum.all?(pairs, fn
        {_, _} -> true
        _ -> false
      end) ->
        inner =
          pairs
          |> Enum.map(fn {k, v} ->
            key_bin = if is_atom(k), do: Atom.to_string(k), else: Data.string_chars!(k)
            [Json.encode(key_bin), ?:, encode_ordered_json(v)]
          end)
          |> Enum.intersperse(?,)

        IO.iodata_to_binary([?{, inner, ?}])

      true ->
        inner =
          pairs
          |> Enum.map(&encode_ordered_json/1)
          |> Enum.intersperse(?,)

        IO.iodata_to_binary([?[, inner, ?]])
    end
  end

  defp encode_ordered_json(value), do: Json.encode(value)

  defp encode_missing(state, {message_id, result}) do
    get = fn key -> Data.default(Data.get_atom_key(result, key), Map.get(result, key)) end
    now = div(Data.integer_value(Effect.observe(:time)), 1000)
    content = get.("content")
    output = get.("output")

    %{
      "type" => "tool_result",
      "session_id" => Data.field(state, :session_id),
      "message_id" => message_id,
      "tool_call_id" => get.("id"),
      "tool_name" => get.("name"),
      "content" => content,
      "error" => Data.default(get.("error"), false),
      "status" => get.("status"),
      "duration_ms" => get.("duration_ms"),
      "input" => get.("input"),
      "output" => if(output === content, do: nil, else: output),
      "error_class" => get.("error_class"),
      "error_message" => get.("error_message"),
      "guidance_reason" => get.("guidance_reason"),
      "diagnostic_visibility" => get.("diagnostic_visibility"),
      "started_at" => now,
      "completed_at" => now,
      "created_at" => now
    }
  end

  defp encode_missing(_state, _args), do: Effect.fail(:function_clause)

  defp encode_external(state, {call, message_id, record}) do
    sid = Data.field(state, :session_id)
    id = Map.get(call, :id)
    name = Map.get(call, :name)

    content =
      encode_ordered(%{
        "status" => "async_running",
        "tool_call_id" => id,
        "tool_name" => name,
        "message" =>
          "tool call recovered after interruption and is still waiting for external completion"
      })

    started = %{
      "type" => "async_tool_call_started",
      "session_id" => sid,
      "tool_call_id" => id,
      "tool_name" => name,
      "input" => encode_ordered(Data.default(Map.get(call, :args), %{})),
      "status" => "running",
      "completion_mode" => "external_callback",
      "started_at" => Data.integer_value(Effect.observe(:time))
    }

    carried =
      Data.select(record, [
        "capability_request_id",
        "capability_deadline_ms",
        "capability_retry_at_ms",
        "capability_error_since_ms",
        "capability_sync_failed"
      ])

    [
      Data.merge(started, carried),
      %{
        "type" => "tool_result",
        "session_id" => sid,
        "message_id" => message_id,
        "tool_call_id" => id,
        "content" => content,
        "error" => false
      }
    ]
  end

  defp encode_external(_state, _args), do: Effect.fail(:function_clause)

  def table do
    [
      {"guard_recovery", &guard_recovery/2},
      {"capability_observation", &capability_observation/2},
      {"restart_encode",
       fn
         state, {"encode_missing", payload} -> encode_missing(state, payload)
         state, {"encode_external", payload} -> encode_external(state, payload)
         _state, _args -> Effect.fail(:function_clause)
       end}
    ]
  end
end
