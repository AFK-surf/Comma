defmodule SalixVerifiedKernel.Provider.Complete do
  @moduledoc false
  import SalixVerifiedKernel.Provider.Common
  alias SalixVerifiedKernel.Provider.{Error, Response, Stream, Usage}

  @anthropic_error_statuses %{
    "invalid_request_error" => 400,
    "authentication_error" => 401,
    "billing_error" => 400,
    "permission_error" => 403,
    "not_found_error" => 404,
    "request_too_large" => 413,
    "rate_limit_error" => 429,
    "timeout_error" => 408,
    "api_error" => 500,
    "overloaded_error" => 529
  }

  defp anthropic_error(resp) do
    err = if is_map(get(resp, "error")), do: get(resp, "error"), else: resp
    status = coalesce([Map.get(@anthropic_error_statuses, get(err, "type")), 500])
    Error.http("anthropic", status, encode(err))
  end

  def response(protocol, resp, model, compact \\ false) do
    cond do
      protocol == "anthropic" ->
        cond do
          is_map(resp) and Map.has_key?(resp, "content") ->
            resp
            |> Response.anthropic(model)
            |> Usage.attach(
              Usage.anthropic(get(resp, "usage")),
              coalesce([get(resp, "model"), model]),
              get(resp, "input_transformations")
            )

          is_map(resp) and (is_map(get(resp, "error")) or get(resp, "type") == "error") ->
            anthropic_error(resp)

          true ->
            Error.state("anthropic", "failed", resp)
        end

      is_map(get(resp, "error")) ->
        Error.state(
          if(protocol == "chat", do: "openai_chat", else: "openai_responses"),
          "failed",
          resp
        )

      protocol == "chat" ->
        Usage.attach(Response.chat(resp, model), Usage.chat(resp), model)

      true ->
        case Response.responses_state(resp) do
          nil ->
            usage = Usage.responses(get(resp, "usage"))
            model = coalesce([get(resp, "model"), model])
            incomplete = get(resp, "status") == "incomplete"

            if compact do
              trace = %{
                "usage" => coalesce([usage, %{"usage_reported" => false}]),
                "model" => model
              }

              trace = if incomplete, do: Map.put(trace, "status", "incomplete"), else: trace
              {:ok, wrap(get(resp, "output")), trace}
            else
              out = Response.responses_output(coalesce([get(resp, "output"), []]))
              out = if incomplete, do: attach_trace(out, %{"status" => "incomplete"}), else: out
              Usage.attach(out, usage, model)
            end

          err ->
            err
        end
    end
  end

  defp chat_completion(raw, events) do
    choices = Enum.flat_map(events, &items(get(&1, "choices")))

    if Enum.any?(choices, &(get(&1, "finish_reason") == "length")) do
      Error.permanent("openai_chat", "output_token_limit")
    else
      {lines, rest} = Stream.split_lines(raw)
      payloads = (lines ++ [rest]) |> Enum.map(&Stream.data_payload/1) |> Enum.reject(&is_nil/1)

      invalid =
        Enum.any?(payloads, fn payload ->
          payload != "[DONE]" and not is_map(decode(payload))
        end)

      done =
        "[DONE]" in payloads or
          Enum.any?(
            choices,
            &member(get(&1, "finish_reason"), [
              "stop",
              "tool_calls",
              "function_call",
              "content_filter"
            ])
          )

      if invalid or not done do
        Error.transport("openai_chat", "incomplete_stream")
      else
        nil
      end
    end
  end

  defp chat_stream(events, model) do
    deltas =
      events
      |> Enum.map(fn ev -> ev |> get("choices") |> items() |> List.first() |> get("delta") end)
      |> Enum.filter(&is_map/1)

    text = deltas |> Enum.map(&get(&1, "content")) |> Enum.filter(&is_binary/1) |> join()

    {calls, _count, _last} =
      deltas
      |> Enum.flat_map(&items(get(&1, "tool_calls")))
      |> Enum.reduce({%{}, 0, nil}, fn fragment, {calls, count, last} ->
        id = get(fragment, "id")

        idx =
          cond do
            get(fragment, "index") != nil -> get(fragment, "index")
            last == nil or (is_binary(id) and id != field(Map.get(calls, last), "id")) -> count
            true -> last
          end

        count = if Map.get(calls, idx) == nil, do: count + 1, else: count
        f = get(fragment, "function")
        old = Map.get(calls, idx)
        prev_args = coalesce([field(old, "args_json"), ""])
        new_args = coalesce([get(f, "arguments"), ""])

        entry = %{
          id: coalesce([field(old, "id"), get(fragment, "id")]),
          name: coalesce([field(old, "name"), get(f, "name")]),
          args_json: [new_args | if(is_list(prev_args), do: prev_args, else: [prev_args])],
          extra: coalesce([field(old, "extra"), Response.call_extra(fragment)])
        }

        {Map.put(calls, idx, entry), count, idx}
      end)

    ordered = calls |> Map.keys() |> sorted_keys()

    outcome =
      Enum.reduce_while(ordered, {[], []}, fn idx, {projected, extras} ->
        c = Map.get(calls, idx)
        args_json = c.args_json |> Enum.reverse() |> cat()

        case Response.parse_args(args_json) do
          {:ok, value} ->
            item = %{id: c.id, name: c.name, args: value}

            extras =
              if c.extra != nil and is_binary(c.id), do: [{c.id, c.extra} | extras], else: extras

            {:cont, {[item | projected], extras}}

          :error ->
            {:halt, Error.permanent("openai_chat", "invalid_tool_arguments")}
        end
      end)

    case outcome do
      {:error, _} = err ->
        err

      {projected_calls, extras} ->
        usage =
          events
          |> Enum.map(&Usage.chat/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.reduce(nil, fn parsed, acc ->
            if acc == nil or usage_has_counts?(parsed), do: parsed, else: acc
          end)

        metadata =
          deltas
          |> Response.chat_delta_metadata()
          |> Response.with_call_extras(Enum.reverse(extras))
          |> Response.with_chat_extra_model(model)

        Usage.attach(
          result(text, Enum.reverse(projected_calls), metadata),
          usage,
          model
        )
    end
  end

  defp usage_has_counts?(usage) when is_map(usage) do
    Usage.to_int(Map.get(usage, "prompt_tokens")) > 0 or
      Usage.to_int(Map.get(usage, "completion_tokens")) > 0 or
      Usage.to_int(Map.get(usage, "total_tokens")) > 0 or
      Usage.to_int(Map.get(usage, "cache_read_input_tokens")) > 0
  end

  defp anthropic_stream(events, model) do
    init = {%{}, [], nil, nil, nil, nil}

    state =
      Enum.reduce_while(events, init, fn ev,
                                         {blocks, order, stop, usage, response_model,
                                          transformations} ->
        type = get(ev, "type")

        cond do
          type == "error" ->
            {:halt, anthropic_error(ev)}

          type == "content_block_start" ->
            idx = get(ev, "index")
            block = get(ev, "content_block")
            btype = get(block, "type")

            seed =
              cond do
                btype == "text" ->
                  %{"type" => btype, "text" => [coalesce([get(block, "text"), ""])]}

                btype == "tool_use" ->
                  %{
                    "type" => btype,
                    "id" => get(block, "id"),
                    "name" => get(block, "name"),
                    "_json" => []
                  }

                btype == "thinking" ->
                  %{
                    "type" => btype,
                    "thinking" => [coalesce([get(block, "thinking"), ""])],
                    "signature" => coalesce([get(block, "signature"), ""])
                  }

                btype == "redacted_thinking" ->
                  %{"type" => btype, "data" => coalesce([get(block, "data"), ""])}

                true ->
                  %{"type" => btype}
              end

            {:cont,
             {Map.put(blocks, idx, seed), [idx | order], stop, usage, response_model,
              transformations}}

          type == "content_block_delta" ->
            idx = get(ev, "index")
            d = get(ev, "delta")
            dtype = get(d, "type")

            if not Map.has_key?(blocks, idx) do
              {:cont, {blocks, order, stop, usage, response_model, transformations}}
            else
              {source, target} =
                case dtype do
                  "text_delta" -> {"text", "text"}
                  "input_json_delta" -> {"partial_json", "_json"}
                  "thinking_delta" -> {"thinking", "thinking"}
                  "signature_delta" -> {"signature", "signature"}
                  _ -> {"", ""}
                end

              fragment = get(d, source)

              if source == "" or not is_binary(fragment) do
                {:cont, {blocks, order, stop, usage, response_model, transformations}}
              else
                old = Map.get(blocks, idx)

                value =
                  if target == "signature" do
                    fragment
                  else
                    [fragment | Map.get(old, target, [])]
                  end

                {:cont,
                 {Map.put(blocks, idx, Map.put(old, target, value)), order, stop, usage,
                  response_model, transformations}}
              end
            end

          type == "message_delta" ->
            stop = coalesce([get(get(ev, "delta"), "stop_reason"), stop])

            usage =
              if is_map(get(ev, "usage")),
                do: merge_maps(coalesce([usage, %{}]), get(ev, "usage")),
                else: usage

            later =
              coalesce([
                get(ev, "input_transformations"),
                get(get(ev, "message"), "input_transformations")
              ])

            transformations = if is_list(later), do: later, else: transformations
            {:cont, {blocks, order, stop, usage, response_model, transformations}}

          type == "message_start" ->
            m = get(ev, "message")
            response_model = coalesce([get(m, "model"), response_model])

            transformations =
              if is_list(get(m, "input_transformations")),
                do: get(m, "input_transformations"),
                else: transformations

            usage =
              if is_map(get(m, "usage")),
                do: merge_maps(coalesce([usage, %{}]), get(m, "usage")),
                else: usage

            {:cont, {blocks, order, stop, usage, response_model, transformations}}

          true ->
            {:cont, {blocks, order, stop, usage, response_model, transformations}}
        end
      end)

    case state do
      {:error, _} = err ->
        err

      {blocks, order, stop, usage, response_model, transformations} ->
        outcome =
          Enum.reduce_while(Enum.reverse(order), [], fn idx, acc ->
            block = finalize_anthropic_block(Map.get(blocks, idx))

            if get(block, "type") == "tool_use" do
              json = get(block, "_json")
              empty? = json == nil or json == ""
              decoded = if empty?, do: %{}, else: decode(json)

              cond do
                stop == "max_tokens" ->
                  {:halt, Error.permanent("anthropic", "output_token_limit")}

                stop == nil ->
                  {:halt, Error.transport("anthropic", "incomplete_stream")}

                is_map(decoded) ->
                  {:cont, [block |> Map.delete("_json") |> Map.put("input", decoded) | acc]}

                true ->
                  {:halt, Error.permanent("anthropic", "invalid_tool_arguments")}
              end
            else
              {:cont, [block | acc]}
            end
          end)

        case outcome do
          {:error, _} = err ->
            err

          content ->
            resp = %{
              "content" => Enum.reverse(content),
              "stop_reason" => stop,
              "usage" => usage,
              "model" => response_model
            }

            Usage.attach(
              Response.anthropic(resp, model),
              Usage.anthropic(usage),
              response_model,
              transformations
            )
        end
    end
  end

  defp finalize_anthropic_block(block) do
    Enum.reduce(["text", "thinking", "_json"], block, fn key, acc ->
      case Map.get(acc, key) do
        chunks when is_list(chunks) ->
          Map.put(acc, key, chunks |> Enum.reverse() |> cat())

        _ ->
          acc
      end
    end)
  end

  defp item_key(item) do
    coalesce([
      get(item, "item_id"),
      get(item, "id"),
      get(item, "output_index"),
      get(item, "call_id"),
      if(is_map(item), do: map_size(item), else: 0)
    ])
  end

  defp reconstruct(events) do
    text =
      events
      |> Enum.filter(&(get(&1, "type") == "response.output_text.delta"))
      |> Enum.map(&coalesce([get(&1, "delta"), ""]))
      |> join()

    messages =
      Enum.flat_map(events, fn ev ->
        item = get(ev, "item")

        if get(ev, "type") == "response.output_item.done" and get(item, "type") == "message",
          do: [item],
          else: []
      end)

    text_items =
      if messages == [] and text != "" do
        [%{"type" => "message", "content" => [%{"type" => "output_text", "text" => text}]}]
      else
        []
      end

    calls =
      Enum.reduce(events, %{}, fn ev, calls ->
        item = get(ev, "item")
        type = get(ev, "type")

        cond do
          member(type, ["response.output_item.added", "response.output_item.done"]) and
              get(item, "type") == "function_call" ->
            key = item_key(item)
            old = Map.get(calls, key)

            next = %{
              "call_id" => coalesce([get(item, "call_id"), get(item, "id")]),
              "name" => get(item, "name"),
              "arguments" => coalesce([get(item, "arguments"), ""])
            }

            next =
              if is_map(old) do
                Map.new(["call_id", "name", "arguments"], fn k ->
                  v = Map.get(next, k)

                  kept =
                    if (k == "arguments" and (v == nil or v == "")) or not truthy?(v) do
                      Map.get(old, k)
                    else
                      v
                    end

                  {k, kept}
                end)
              else
                next
              end

            Map.put(calls, key, next)

          type == "response.function_call_arguments.delta" ->
            key = item_key(ev)
            old = Map.get(calls, key)
            base = if is_map(old), do: old, else: %{}
            delta = coalesce([get(ev, "delta"), ""])

            merged_args =
              case Map.get(base, "arguments") do
                {:deltas, chunks} -> {:deltas, [delta | chunks]}
                prev -> {:deltas, [delta, coalesce([prev, ""])]}
              end

            next =
              base
              |> Map.put("call_id", coalesce([get(old, "call_id"), get(ev, "call_id")]))
              |> Map.put("arguments", merged_args)

            Map.put(calls, key, next)

          true ->
            calls
        end
      end)

    projected_calls =
      calls
      |> Map.keys()
      |> sorted_keys()
      |> Enum.map(fn key ->
        c = Map.get(calls, key)

        args =
          case Map.get(c, "arguments") do
            {:deltas, chunks} -> chunks |> Enum.reverse() |> cat()
            other -> coalesce([other, ""])
          end

        c |> Map.put("type", "function_call") |> Map.put("arguments", args)
      end)

    messages ++ text_items ++ projected_calls
  end

  def stream(protocol, raw, model) do
    events = Stream.events(raw)

    cond do
      protocol == "anthropic" and events != [] ->
        anthropic_stream(events, model)

      events == [] ->
        case decode(raw) do
          nil ->
            if protocol in ["chat", "anthropic"] do
              Error.transport(
                if(protocol == "chat", do: "openai_chat", else: "anthropic"),
                "incomplete_stream"
              )
            else
              Error.transport("openai_responses", :invalid_response_body)
            end

          resp ->
            response(protocol, resp, model)
        end

      true ->
        case Enum.find(events, &(get(&1, "type") == "error" or is_map(get(&1, "error")))) do
          nil ->
            if protocol == "chat" do
              case chat_completion(raw, events) do
                nil -> chat_stream(events, model)
                err -> err
              end
            else
              terminal =
                Enum.find(events, nil, fn v ->
                  member(get(v, "type"), [
                    "response.completed",
                    "response.incomplete",
                    "response.failed"
                  ]) and
                    is_map(get(v, "response"))
                end)

              resp = coalesce([get(terminal, "response"), %{}])

              output =
                if items(get(resp, "output")) != [],
                  do: get(resp, "output"),
                  else: reconstruct(events)

              response("responses", Map.put(resp, "output", output), model)
            end

          error ->
            Error.state(
              if(protocol == "chat", do: "openai_chat", else: "openai_responses"),
              "failed",
              error
            )
        end
    end
  end
end
