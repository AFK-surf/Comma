defmodule SalixVerifiedKernel.Session.LoopHost do
  @moduledoc false

  alias SalixVerifiedKernel.AgentLoop

  alias SalixVerifiedKernel.Session.{
    Command,
    Data,
    Effect,
    Json,
    Presentation,
    Replies,
    Request,
    Scope,
    Settlement
  }

  alias SalixVerifiedKernel.Session.Query.{Compaction, Round}

  @terminal_statuses ["completed", "success", "error", "failed", "cancelled", "canceled"]
  @task_create "im_api.internal.task.create"
  @card_operation "im_api.slack.post_task_card"
  @runtime_message_name "get_runtime_message"
  @envelope_misuse "internal LLM sessions must call capability tools through the call envelope"
  @runtime_message_guidance "get_runtime_message is not a tool. The runtime writes these calls to show its own messages. Tool completions also arrive that way without a request. Call wait_for to wait for a running tool, or call end_turn when the work is done."

  defp or_else(left, right), do: Data.default(left, right)

  defp non_empty_text(value) when is_binary(value) do
    if String.valid?(value) and not Data.missing?(value), do: value, else: nil
  end

  defp non_empty_text(value) when is_atom(value) and not is_nil(value) and not is_boolean(value),
    do: Atom.to_string(value)

  defp non_empty_text(_value), do: nil
  defp seconds, do: div(Data.integer_value(Effect.observe(:time)), 1000)

  defp compact(pairs) do
    pairs
    |> Enum.reject(fn {_k, v} -> v === nil end)
    |> Map.new()
  end

  def execution_timing(result) do
    status = Round.atom_first(result, "status")
    terminal? = status in @terminal_statuses

    case {Round.atom_first(result, "started_at"), Round.atom_first(result, "duration_ms")} do
      {started, duration}
      when is_integer(started) and is_integer(duration) and started >= 1_000_000_000_000 and
             duration >= 0 ->
        %{
          "version" => 1,
          "started_at_ms" => started,
          "observed_at_ms" => started + duration,
          "duration_ms" => duration,
          "completed_at_ms" => if(terminal?, do: started + duration, else: nil)
        }

      _ ->
        nil
    end
  end

  def tool_result_event(session_id, trace, result, id) do
    content = Round.atom_first(result, "content")
    output = Round.atom_first(result, "output")
    timing = execution_timing(result)
    stamp = fn key -> if timing === nil, do: nil, else: Map.get(timing, key) end

    %{
      "type" => "tool_result",
      "session_id" => session_id,
      "message_id" => id,
      "tool_call_id" => Round.atom_first(result, "id"),
      "tool_name" => Round.atom_first(result, "name"),
      "content" => content,
      "error" => or_else(Round.atom_first(result, "error"), false),
      "status" => Round.atom_first(result, "status"),
      "duration_ms" => Round.atom_first(result, "duration_ms"),
      "input" => Round.atom_first(result, "input"),
      "output" => if(output === content, do: nil, else: output),
      "error_class" => Round.atom_first(result, "error_class"),
      "error_message" => Round.atom_first(result, "error_message"),
      "guidance_reason" => Round.atom_first(result, "guidance_reason"),
      "diagnostic_visibility" => Round.atom_first(result, "diagnostic_visibility"),
      "public_summary" => Round.atom_first(result, "public_summary"),
      "repair_outcome" => Round.atom_first(result, "repair_outcome"),
      "visible_reply_origin" => Round.atom_first(result, "visible_reply_origin"),
      "turn_id" => Round.atom_first(trace, "turn_id"),
      "round_id" => Round.atom_first(trace, "round_id"),
      "request_id" => Round.atom_first(trace, "request_id"),
      "trace_id" => Round.atom_first(trace, "trace_id"),
      "execution_timing" => timing,
      "started_at" => stamp.("started_at_ms"),
      "completed_at" => stamp.("completed_at_ms"),
      "created_at" => seconds()
    }
  end

  defp event_message_id(event) do
    id = Round.text_key(event, "message_id")

    if is_integer(id) do
      id
    else
      atom_id = Round.atom_key(event, "message_id")
      if is_integer(atom_id), do: atom_id, else: nil
    end
  end

  defp wait_set_event?(event) do
    Round.text_key(event, "type") == "wait_set" or Round.atom_key(event, "type") == "wait_set"
  end

  defp ov(value, key) when is_map(value) do
    or_else(Map.get(value, key), Data.get_atom_key(value, key))
  end

  defp ov(_value, _key), do: nil

  defp successful_terminal?(result) do
    ov(result, "error") !== true and ov(result, "status") == "completed" and
      ov(result, "guidance_reason") in [nil, ""]
  end

  defp decode_params(params) when is_map(params), do: Data.stringify(params)

  defp decode_params(raw) when is_binary(raw) do
    case Json.decode(raw) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> nil
    end
  end

  defp decode_params(_), do: nil

  defp operation_and_params(result, fallback) do
    candidates = [fallback, ov(fallback, "call"), result]

    Enum.find_value(candidates, {"", %{}}, fn candidate ->
      if is_map(candidate) do
        op = or_else(ov(candidate, "name"), or_else(ov(candidate, "tool_name"), ""))
        params = decode_params(or_else(ov(candidate, "input"), ov(candidate, "args")))

        if op != "" and is_map(params) do
          {Data.string_chars!(op), params}
        end
      end
    end)
  end

  defp decoded_content(result) do
    case ov(result, "content") do
      raw when is_binary(raw) ->
        case Json.decode(raw) do
          {:ok, value} -> value
          :error -> nil
        end

      _ ->
        nil
    end
  end

  defp automatic_card_target(result) do
    content = decoded_content(result)
    id = Round.text_key(content, "conversation_id")
    card = Round.text_key(content, "task_card")
    target = Round.text_key(card, "target")

    if is_map(content) and Round.text_key(content, "created") === true and id != nil and
         is_map(card) and Round.text_key(card, "status") in ["queued", "delivered"] and
         is_map(target) and Round.text_key(target, "conversation_id") == id do
      target
    else
      nil
    end
  end

  defp card_not_applicable?(result) do
    content = decoded_content(result)
    card = Round.text_key(content, "task_card")

    is_map(content) and Round.text_key(content, "created") === true and is_map(card) and
      Round.text_key(card, "status") == "not_applicable"
  end

  defp non_slack_reply_source?(result) do
    content = decoded_content(result)
    source = Round.text_key(content, "task_reply_source")

    is_map(content) and Round.text_key(content, "created") === true and is_map(source) and
      Round.text_key(source, "provider") in ["feishu", "lark"]
  end

  defp resolved(session_id, key) do
    %{
      "type" => "provider_reply_obligation_resolved",
      "session_id" => session_id,
      "obligation_key" => key
    }
  end

  defp card_resolutions(session_id, operation, params) do
    if operation != @card_operation do
      []
    else
      target =
        Replies.normalize_obligation(%{
          "provider" => "slack",
          "kind" => "task_card",
          "conversation_id" => ov(params, "conversation_id")
        })

      if is_map(target), do: [resolved(session_id, Map.get(target, "key"))], else: []
    end
  end

  def resolution_events(session_id, result, fallback) do
    if not is_map(result) or not successful_terminal?(result) do
      []
    else
      {operation, params} = operation_and_params(result, fallback)

      if operation == "" do
        []
      else
        handed =
          if operation == @task_create and ov(params, "own_work") !== true do
            source = ov(params, "source_message_id")

            base = %{
              "type" => "provider_reply_obligation_resolved",
              "session_id" => session_id,
              "handed_off" => true,
              "outcome" => "handed_off"
            }

            [if(is_binary(source), do: Map.put(base, "source_message_id", source), else: base)]
          else
            []
          end

        automatic =
          if operation == @task_create do
            target = automatic_card_target(result)
            if is_map(target), do: card_resolutions(session_id, @card_operation, target), else: []
          else
            []
          end

        prompt = ov(result, "terminal_reply")

        awaiting =
          if ov(prompt, "kind") == "telegram" and is_binary(ov(prompt, "obligation_key")) do
            [
              %{
                "type" => "session_event",
                "session_id" => session_id,
                "kind" => "activation_source_awaiting",
                "source" => "internal_runtime",
                "event" => %{
                  "obligation_key" => ov(prompt, "obligation_key"),
                  "tool_call_id" => ov(result, "id")
                }
              },
              %{
                "type" => "provider_reply_obligation_resolved",
                "session_id" => session_id,
                "obligation_key" => ov(prompt, "obligation_key"),
                "tool_call_id" => ov(result, "id"),
                "outcome" => "awaiting_person"
              }
            ]
          else
            []
          end

        handed ++ awaiting ++ card_resolutions(session_id, operation, params) ++ automatic
      end
    end
  end

  def card_obligation_events(session_id, result, fallback) do
    if not is_map(result) or not successful_terminal?(result) do
      []
    else
      {operation, _params} = operation_and_params(result, fallback)

      if operation != @task_create or is_map(automatic_card_target(result)) or
           card_not_applicable?(result) or non_slack_reply_source?(result) do
        []
      else
        content = decoded_content(result)

        conversation =
          case Round.text_key(content, "conversation_id") do
            raw when is_binary(raw) -> Data.trim(raw)
            _ -> ""
          end

        if conversation == "" do
          []
        else
          limit = Effect.observe({:config, :salix_agent, :session_input_queue_limit, 1000})

          [
            %{
              "type" => "provider_card_obligation_added",
              "session_id" => session_id,
              "conversation_id" => conversation,
              "limit" => limit
            }
          ]
        end
      end
    end
  end

  def tool_batch_events(state, {pending, results, trace}) do
    results =
      if Round.text_key(pending, "label") === true do
        Presentation.policy({:label_results, results})
      else
        results
      end

    session_id = Data.field(state, :session_id)
    first = Data.integer_value(Data.field(state, :next_message_id))
    notices = Settlement.notice_ids(Data.field(state, :runtime_failure_reply))

    outcome =
      Enum.reduce_while(Data.as_list(results), {first, first - 1, false, []}, fn result,
                                                                                 {id, hwm, wait,
                                                                                  events} ->
        recorded = Round.atom_first(result, "id") not in notices
        event = tool_result_event(session_id, trace, result, id)
        {next_id, next_hwm} = if recorded, do: {id + 1, max(hwm, id)}, else: {id, hwm}

        side_events = Data.wrap(or_else(Round.atom_first(result, "events"), []))

        side_res =
          Enum.reduce_while(side_events, {:ok, next_hwm, []}, fn side_event,
                                                                 {:ok, cur_hwm, extra} ->
            explicit = event_message_id(side_event)

            if explicit === nil do
              case AgentLoop.validate_tool_events([side_event]) do
                :ok -> {:cont, {:ok, cur_hwm, extra ++ [side_event]}}
                err -> {:halt, err}
              end
            else
              {:cont, {:ok, max(cur_hwm, explicit), extra ++ [side_event]}}
            end
          end)

        case side_res do
          {:ok, after_hwm, extra} ->
            next_wait = wait or Enum.any?(extra, &wait_set_event?/1)

            obligations =
              card_obligation_events(session_id, result, nil) ++
                resolution_events(session_id, result, nil)

            added = if(recorded, do: [event], else: []) ++ extra ++ obligations
            {:cont, {next_id, after_hwm, next_wait, events ++ added}}

          err ->
            {:halt, err}
        end
      end)

    case outcome do
      {_id, hwm, wait, events} ->
        Presentation.finish_tool_batch(
          state,
          {events, hwm, wait, Round.text_key(pending, "checkpoint"), results}
        )

      err ->
        err
    end
  end

  def tool_batch_events(_state, _args), do: Effect.fail(:function_clause)

  def result_obligation_events(state, {result, fallback}) do
    session_id = Data.field(state, :session_id)

    {resolution_events(session_id, result, fallback),
     card_obligation_events(session_id, result, fallback)}
  end

  def result_obligation_events(_state, _args), do: Effect.fail(:function_clause)

  def jason_order(value) when is_list(value), do: Enum.map(value, &jason_order/1)

  def jason_order(value) when is_map(value) do
    pairs = Enum.map(:maps.to_list(value), fn {k, v} -> {k, jason_order(v)} end)

    if length(pairs) > 32 do
      Map.new(pairs)
    else
      ordered = Map.new(pairs)
      keys = Data.sorted(Enum.map(pairs, &elem(&1, 0)))
      Enum.map(keys, fn k -> {k, Map.get(ordered, k)} end)
    end
  end

  def jason_order(value), do: value

  def jason(value) do
    case encode_jason(jason_order(value)) do
      bytes when is_binary(bytes) -> bytes
      nil -> Effect.fail(:invalid_term)
    end
  end

  defp encode_jason(pairs) when is_list(pairs) do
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
            [Json.encode(key_bin), ?:, encode_jason(v)]
          end)
          |> Enum.intersperse(?,)

        IO.iodata_to_binary([?{, inner, ?}])

      true ->
        inner =
          pairs
          |> Enum.map(&encode_jason/1)
          |> Enum.intersperse(?,)

        IO.iodata_to_binary([?[, inner, ?]])
    end
  end

  defp encode_jason(value), do: Json.encode(value)

  defp int_value(n) when is_integer(n), do: n
  defp int_value(f) when is_float(f), do: trunc(f)

  defp int_value(raw) when is_binary(raw) do
    if String.valid?(raw) do
      {neg?, rest} =
        case raw do
          "-" <> r -> {true, r}
          "+" <> r -> {false, r}
          r -> {false, r}
        end

      digits = take_ascii_digits(rest, [])

      if digits == [] do
        nil
      else
        n = digits |> Enum.reverse() |> IO.iodata_to_binary() |> String.to_integer()
        if neg?, do: -n, else: n
      end
    else
      nil
    end
  end

  defp int_value(_), do: nil

  defp take_ascii_digits(<<b, rest::binary>>, acc) when b >= ?0 and b <= ?9,
    do: take_ascii_digits(rest, [b | acc])

  defp take_ascii_digits(_rest, acc), do: acc

  defp normalize_usage(usage) when not is_map(usage), do: %{}

  defp normalize_usage(usage) do
    pick = fn keys ->
      Enum.reduce(keys, nil, fn key, found -> or_else(found, Map.get(usage, key)) end)
    end

    %{
      "prompt_tokens" =>
        int_value(pick.(["prompt_tokens", :prompt_tokens, "input_tokens", :input_tokens])),
      "completion_tokens" =>
        int_value(
          pick.(["completion_tokens", :completion_tokens, "output_tokens", :output_tokens])
        ),
      "cache_read_input_tokens" =>
        int_value(pick.(["cache_read_input_tokens", :cache_read_input_tokens])),
      "cache_write_input_tokens" =>
        int_value(pick.(["cache_write_input_tokens", :cache_write_input_tokens]))
    }
  end

  defp meta_field(value, key) when is_map(value) do
    or_else(Map.get(value, key), Data.get_atom_key(value, key))
  end

  defp meta_field(_value, _key), do: nil

  defp normalize_call(call) do
    %{
      "id" => Round.atom_first(call, "id"),
      "name" => Round.atom_first(call, "name"),
      "args" => or_else(Round.atom_first(call, "args"), %{})
    }
  end

  defp assistant_event(state, spec, facts, id, calls, provider_meta) do
    trace_meta = Round.text_key(spec, "trace_meta")
    trace = Round.text_key(facts, "trace")
    usage = normalize_usage(meta_field(trace_meta, "usage"))
    phase = Presentation.policy({:event_phase, Round.text_key(spec, "vphase")})
    llm_error = meta_field(trace_meta, "llm_error")

    base =
      compact([
        {"type", "assistant"},
        {"session_id", Data.field(state, :session_id)},
        {"message_id", id},
        {"content", Round.text_key(spec, "content")},
        {"tool_calls", Enum.map(Data.wrap(calls), &normalize_call/1)},
        {
          "model",
          or_else(
            non_empty_text(Round.text_key(facts, "model")),
            non_empty_text(meta_field(trace_meta, "model"))
          )
        },
        {"profile_id", Round.text_key(facts, "profile_id")},
        {"protocol", Round.text_key(facts, "protocol")},
        {"input_tokens", Map.get(usage, "prompt_tokens")},
        {"output_tokens", Map.get(usage, "completion_tokens")},
        {"cache_read_input_tokens", Map.get(usage, "cache_read_input_tokens")},
        {"cache_write_input_tokens", Map.get(usage, "cache_write_input_tokens")},
        {"turn_id", Round.atom_first(trace, "turn_id")},
        {"round_id", Round.atom_first(trace, "round_id")},
        {"request_id", Round.atom_first(trace, "request_id")},
        {"trace_id", Round.atom_first(trace, "trace_id")},
        {"visible_reply_phase", phase},
        {"created_at", seconds()},
        {"execution_timing", Round.atom_key(trace, "execution_timing")},
        {"provider_meta", if(is_map(llm_error), do: %{"llm_error" => llm_error}, else: nil)}
      ])

    event =
      base
      |> Map.put("request_summary_sequence", Round.atom_first(trace, "request_summary_sequence"))
      |> Map.put(
        "request_compacted_through",
        Round.atom_first(trace, "request_compacted_through")
      )
      |> Map.put("request_input_through", Round.atom_first(trace, "request_input_through"))

    states = Round.text_key(facts, "provider_states")

    event =
      if is_map(states) and map_size(states) > 0 do
        Map.put(event, "do_not_send_to_llm", %{"context_provider_states" => states})
      else
        event
      end

    if Data.truthy?(provider_meta),
      do: Map.put(event, "provider_meta", provider_meta),
      else: event
  end

  defp activation_events(state, facts, first) do
    session_id = Data.field(state, :session_id)
    now = seconds()

    {events, _id} =
      Enum.reduce(Data.wrap(Round.text_key(facts, "leading")), {[], first}, fn payload,
                                                                               {acc, id} ->
        created = or_else(Round.text_key(payload, "created_at"), now)

        event =
          payload
          |> Data.stringify()
          |> Map.put("type", "runtime_message")
          |> Map.put("session_id", session_id)
          |> Map.put("from_context_provider", true)
          |> Map.put("message_id", id)
          |> Map.put("no_wake", true)
          |> Map.put("created_at", created)

        {acc ++ [event], id + 1}
      end)

    events
  end

  defp replaced_calls_meta(provider_meta, calls) do
    case Round.text_key(provider_meta, "responses_items") do
      [_ | _] = items ->
        canonical =
          Enum.map(Data.wrap(calls), fn call ->
            id = Round.atom_key(call, "id")

            {id,
             %{
               "type" => "function_call",
               "call_id" => id,
               "name" => Round.atom_key(call, "name"),
               "arguments" => jason(Round.atom_key(call, "args"))
             }}
          end)

        originals =
          items
          |> Enum.filter(&(Round.text_key(&1, "type") == "function_call"))
          |> Enum.map(&Round.text_key(&1, "call_id"))

        not_settled = jason(%{"status" => "not_settled", "reason" => "repair_required"})

        out =
          Enum.flat_map(items, fn item ->
            id = Round.text_key(item, "call_id")
            kind = Round.text_key(item, "type")

            cond do
              kind == "function_call" ->
                case Enum.find(canonical, fn {cid, _} -> cid == id end) do
                  {_cid, adopted} ->
                    [Data.merge(item, adopted)]

                  nil ->
                    [
                      item,
                      %{
                        "type" => "function_call_output",
                        "call_id" => id,
                        "output" => not_settled
                      }
                    ]
                end

              kind == "function_call_output" ->
                if id in originals, do: [], else: [item]

              true ->
                [item]
            end
          end)

        missing =
          canonical
          |> Enum.reject(fn {id, _} -> id in originals end)
          |> Enum.map(&elem(&1, 1))

        Map.put(provider_meta, "responses_items", out ++ missing)

      _ ->
        provider_meta
    end
  end

  defp terminal_provider_meta(provider_meta, call, result) do
    items = Round.text_key(provider_meta, "responses_items")

    if not is_list(items) do
      provider_meta
    else
      call_id = Data.string_chars!(or_else(Round.atom_first(call, "id"), ""))

      output = %{
        "type" => "function_call_output",
        "call_id" => call_id,
        "output" => jason(result)
      }

      next_items =
        Enum.flat_map(items, fn item ->
          if is_map(item) and Round.text_key(item, "type") == "function_call" and
               Round.text_key(item, "call_id") == call_id do
            [item, output]
          else
            [item]
          end
        end)

      Map.put(provider_meta, "responses_items", next_items)
    end
  end

  defp settled_call_meta(provider_meta, call, result) do
    base = if is_map(provider_meta), do: provider_meta, else: %{}
    Map.put(base, "settled_call", %{"call" => normalize_call(call), "result" => jason(result)})
  end

  defp activity_phase(calls) do
    send_op = "im_api.internal.send_message"

    all_reply? =
      calls
      |> Data.wrap()
      |> Enum.all?(fn call ->
        name =
          case Round.atom_first(call, "name") do
            raw when is_binary(raw) -> Data.trim(raw)
            _ -> nil
          end

        cond do
          name == send_op ->
            true

          name != "call" ->
            false

          true ->
            tool = Round.atom_first(or_else(Round.atom_first(call, "args"), %{}), "tool")
            Data.string_chars!(or_else(tool, "")) == send_op
        end
      end)

    if all_reply?, do: "messaging", else: "execution"
  end

  def round_scope(state, facts, aid, count) do
    sources = Round.text_key(facts, "source_ids")

    {source, origin} = Round.current_turn_source(state, Data.wrap(sources))

    role = Round.text_key(facts, "role")

    Settlement.reply_context(state, %{
      "role" => role,
      "router_authority" =>
        role == "router" and Data.truthy?(Round.text_key(facts, "canonical_router")),
      "agent_id" => Data.field(state, :agent_id),
      "trusted_origin" => origin,
      "source_message_id" => source,
      "source_message_ids" => Data.wrap(sources),
      "assistant_id" => aid,
      "call_count" => count
    })
  end

  def loop_record(state, {spec, facts}) do
    first = Data.integer_value(Data.field(state, :next_message_id))
    leading = activation_events(state, facts, first)
    aid = first + length(leading)
    calls = Round.text_key(spec, "calls")
    provider_meta = Round.text_key(spec, "provider_meta")

    provider_meta =
      if Data.truthy?(Round.text_key(spec, "replaced_calls")),
        do: replaced_calls_meta(provider_meta, calls),
        else: provider_meta

    if Round.text_key(spec, "mode") == "final" do
      terminal = Round.text_key(spec, "terminal_call")
      terminal_result = Round.text_key(spec, "terminal_result")

      provider_meta =
        if Data.truthy?(terminal) do
          provider_meta
          |> terminal_provider_meta(terminal, terminal_result)
          |> settled_call_meta(terminal, terminal_result)
        else
          provider_meta
        end

      assistant =
        state
        |> assistant_event(spec, facts, aid, [], provider_meta)
        |> Map.put("record_input_through", first - 1)

      %{
        "record" => %{
          "leading" => leading,
          "assistant" => assistant,
          "aid" => aid,
          "base" => first
        }
      }
    else
      recorded = or_else(Round.text_key(spec, "record_calls"), calls)

      assistant =
        state
        |> assistant_event(spec, facts, aid, recorded, provider_meta)
        |> Map.put("record_input_through", first - 1)

      activity = %{
        "type" => "activity_status",
        "session_id" => Data.field(state, :session_id),
        "activity_status" => activity_phase(calls)
      }

      scope = round_scope(state, facts, aid, length(Data.wrap(calls)))

      %{
        "record" => %{
          "intent" => leading ++ [assistant, activity],
          "aid" => aid,
          "base" => first,
          "admission" => nil,
          "speculative" => false
        },
        "scope" => scope
      }
    end
  end

  def loop_record(_state, _args), do: Effect.fail(:function_clause)

  def notice_scope(state, {aid, _role, _router}) do
    attempt = Data.field(state, :runtime_failure_reply)

    targets =
      attempt
      |> Map.get("notices")
      |> Data.wrap()
      |> Enum.map(&Map.get(&1, "reply_target"))

    %{
      "kind" => "ledger",
      "targets" => targets,
      "eligible" => true,
      "agent_id" => Data.field(state, :agent_id),
      "session_id" => Data.field(state, :session_id),
      "assistant_id" => aid,
      "last_ack_message_id" => Data.field(state, :last_ack_message_id)
    }
  end

  def notice_scope(_state, _args), do: Effect.fail(:function_clause)

  defp name_of(call), do: or_else(Map.get(call, :name), Map.get(call, "name"))

  defp args_of(call) do
    or_else(or_else(Map.get(call, :args), Map.get(call, "args")), %{})
  end

  defp text(nil), do: ""
  defp text(value), do: Data.string_chars!(value)

  defp guidance_call?(call) do
    args = args_of(call)

    Map.has_key?(call, :guidance_error) or Map.has_key?(call, "guidance_error") or
      (is_map(args) and
         (Map.has_key?(args, "_guidance_error") or Map.has_key?(args, :_guidance_error)))
  end

  defp guide(call, reason, target, envelope?, kind) do
    tgt = if envelope?, do: target, else: text(or_else(target, name_of(call)))
    name = if envelope?, do: "call", else: tgt
    base = if is_map(call), do: Map.delete(call, :reply_intent), else: call

    base
    |> Map.put(:name, name)
    |> Map.put("name", name)
    |> Map.put(:guidance_error, reason)
    |> Map.put(:guidance_tool, text(tgt))
    |> Map.put(:guidance_reason, kind)
  end

  defp envelope_call(envelope?, call) do
    name = text(name_of(call))

    if name == @runtime_message_name do
      guide(call, @runtime_message_guidance, name, envelope?, "envelope_misuse")
    else
      call =
        cond do
          envelope? ->
            if name in ["call", "wait_for"] do
              call
            else
              guide(call, @envelope_misuse, name, true, "envelope_misuse")
            end

          name == "call" ->
            guide(
              call,
              "non-LLM runtimes must call tools by canonical name, not through the call envelope",
              "call",
              false,
              "envelope_misuse"
            )

          true ->
            call
        end

      if name_of(call) != "call" or guidance_call?(call) do
        call
      else
        case AgentLoop.invoke(:call_envelope, args_of(call)) do
          {:ok, {:ok, target, params, intent}} ->
            cond do
              target == @runtime_message_name ->
                guide(call, @runtime_message_guidance, target, envelope?, "envelope_misuse")

              target == "wait_for" ->
                guide(
                  call,
                  "wait_for is a direct internal session control; call wait_for directly instead of using the call envelope",
                  "wait_for",
                  envelope?,
                  "envelope_misuse"
                )

              true ->
                args = args_of(call)

                acting =
                  or_else(Map.get(args, "source_message_id"), Map.get(args, :source_message_id))

                call =
                  if is_binary(acting),
                    do: Map.put(call, :acting_source_message_id, acting),
                    else: call

                params =
                  if is_binary(acting) and target == @task_create and is_map(params) and
                       not is_binary(Map.get(params, "source_message_id")) and
                       not is_binary(Map.get(params, :source_message_id)) do
                    Map.put(params, "source_message_id", acting)
                  else
                    params
                  end

                call
                |> Map.put(:reply_intent, intent)
                |> Map.put(:name, target)
                |> Map.put("name", target)
                |> Map.put(:args, params)
                |> Map.put("args", params)
            end

          {:ok, {:error, reason, target}} ->
            guide(call, reason, target, envelope?, "envelope_misuse")

          {:error, :agent_loop, _code} ->
            Effect.fail(:schema, ["value has no schema-defined string conversion"])
        end
      end
    end
  end

  def call_envelopes(_state, {calls, envelope}) do
    Enum.map(Data.wrap(calls), &envelope_call(envelope === true, &1))
  end

  def call_envelopes(_state, _args), do: Effect.fail(:function_clause)

  def round_view(state) do
    case Command.round_presentation(state) do
      {:ok, scope, phase, guard, repair} ->
        sources = Round.current_source_ids(state)

        {source, origin} = Round.current_turn_source(state, sources)

        {:ok,
         %{
           "source_ids" => sources,
           "source_message_id" => source,
           "trusted_origin" => origin,
           "scope" => scope,
           "phase" => phase,
           "guard" => guard,
           "repair" => repair,
           "id_snapshot" => Data.field(state, :next_message_id)
         }}

      other ->
        other
    end
  end

  def round_facts(config, sources, snapshot, guard, phase) do
    %{
      "id_snapshot" => snapshot,
      "guard" => guard,
      "vphase" => phase,
      "source_ids" => sources,
      "restricted" => Data.truthy?(Round.text_key(config, "restricted")),
      "role" => Round.text_key(config, "role"),
      "canonical_router" => Data.truthy?(Round.text_key(config, "canonical_router")),
      "guard_config" => Data.truthy?(Round.text_key(config, "guard_config")),
      "nonce" => Round.text_key(config, "nonce")
    }
  end

  def request_trace(state) do
    %{
      "request_summary_sequence" => or_else(Data.field(state, :summary_sequence), 0),
      "request_compacted_through" => or_else(Data.field(state, :compacted_through), 0),
      "request_input_through" => Data.sub(or_else(Data.field(state, :next_message_id), 1), 1)
    }
  end

  def round_facts_query(state, {config, snapshot, guard}) do
    raw_sources = Round.text_key(config, "source_ids")
    sources = if raw_sources === nil, do: Round.current_source_ids(state), else: raw_sources
    snap = if snapshot === :current, do: Data.field(state, :next_message_id), else: snapshot
    phase = or_else(Round.text_key(config, "vphase"), :clean)

    config
    |> round_facts(sources, snap, guard, phase)
    |> Map.put("trace", request_trace(state))
  end

  def round_facts_query(_state, _args), do: Effect.fail(:function_clause)

  def activation_facts do
    configured =
      Effect.observe({:config, :salix_agent, :wait_for_extension_ceiling_seconds, nil})

    secs = if is_integer(configured) and configured >= 0, do: configured, else: 1800
    %{"ceiling_ms" => secs * 1000}
  end

  defp static_router_prompt(
         %{
           agent_id: id,
           billing_context: billing,
           last_ack_message_id: ack,
           compacted_through: through
         } = state,
         %{
           "mode" => mode,
           "role" => "router",
           "canonical_router" => true,
           "restricted" => false,
           static_router_prompt: prompt
         }
       )
       when is_binary(id) and id != "" and is_binary(prompt) and mode in ["stream", "complete"] and
              is_integer(ack) and is_integer(through) and through <= ack do
    if im_router_context?(billing, id) and im_router_activation?(state.messages, ack, id),
      do: prompt
  end

  defp static_router_prompt(_, _), do: nil

  # Billing outlives a wake. Only calls issued after a verified IM input in
  # this activation can carry its eligibility into a tool continuation.
  defp im_router_activation?(messages, ack, id) do
    result =
      Enum.reduce_while(messages, {MapSet.new(), MapSet.new()}, fn message,
                                                                   {sources, calls} = acc ->
        message_id = Round.atom_first(message, "id")

        cond do
          not is_integer(message_id) ->
            {:halt, false}

          message_id <= ack ->
            {:cont, acc}

          Scope.pending_input?(message) ->
            im_router_input(message, id, sources, calls)

          message[:role] == "assistant" and MapSet.size(sources) > 0 ->
            {:cont, {sources, Enum.into(Compaction.assistant_tool_call_ids(message), calls)}}

          true ->
            {:cont, acc}
        end
      end)

    case result do
      {sources, _} -> MapSet.size(sources) > 0
      false -> false
    end
  end

  defp im_router_input(
         %{
           role: "user",
           source_message_id: source,
           accepted_input:
             {_, "user_message", _,
              %{"source_message_id" => source, "billing_context" => billing}}
         },
         id,
         sources,
         calls
       )
       when is_binary(source) and source != "" do
    if im_router_context?(billing, id),
      do: {:cont, {MapSet.put(sources, source), calls}},
      else: {:halt, false}
  end

  defp im_router_input(
         %{
           role: "runtime",
           type: type,
           source_tool_call_id: call,
           accepted_input:
             {_, "runtime_message", _, %{"type" => type, "source_tool_call_id" => call}}
         } = message,
         _id,
         sources,
         calls
       )
       when type in ["tool_call_completed", "tool_call_failed"] and is_binary(call) do
    inherited = Map.get(message, :trusted_origin_source_message_ids, [])

    if MapSet.member?(calls, call) and is_list(inherited) and
         Enum.all?(inherited, &MapSet.member?(sources, &1)),
       do: {:cont, {sources, MapSet.delete(calls, call)}},
       else: {:halt, false}
  end

  defp im_router_input(_, _, _, _), do: {:halt, false}

  defp im_router_context?(
         %{"surface" => "comma", "entrypoint" => "im_router", "router_agent_id" => id},
         id
       ),
       do: true

  defp im_router_context?(_, _), do: false

  def round_request(state, config) do
    if Round.guard_disposition_pending?(state) do
      facts =
        config
        |> round_facts(Round.current_source_ids(state), nil, nil, nil)
        |> Map.put("trace", request_trace(state))

      {:guard_notice, facts}
    else
      prefetched = Request.prefetch(state)

      case round_view(state) do
        {:ok, view} ->
          request =
            Request.dispatch(
              state,
              {
                Round.text_key(config, "delta"),
                Round.text_key(config, "protocol"),
                Round.text_key(config, "cfg"),
                or_else(Round.text_key(config, "tools"), []),
                or_else(Round.text_key(config, "mode"), "complete")
              },
              prefetched,
              static_router_prompt(state, config)
            )

          phase = or_else(Map.get(view, "phase"), :clean)

          facts =
            config
            |> round_facts(
              Map.get(view, "source_ids"),
              Map.get(view, "id_snapshot"),
              or_else(Map.get(view, "guard"), phase),
              phase
            )
            |> Map.put("trace", request_trace(state))

          {:ok, request, facts}

        other ->
          other
      end
    end
  end

  def table do
    [
      {"tool_batch_events", &tool_batch_events/2},
      {"result_obligation_events", &result_obligation_events/2},
      {"loop_record", &loop_record/2},
      {"notice_reply_scope", &notice_scope/2},
      {"call_envelopes", &call_envelopes/2},
      {"round_view", fn state, _args -> round_view(state) end},
      {"round_request", &round_request/2},
      {"round_facts", &round_facts_query/2},
      {"activation_facts", fn _state, _args -> activation_facts() end}
    ]
  end
end
