defmodule SalixVerifiedKernel.Provider.Response do
  @moduledoc false
  import SalixVerifiedKernel.Provider.Common
  alias SalixVerifiedKernel.Provider.{Error, Messages}

  def chat_metadata(m) do
    extra = select(m, Messages.reasoning_fields(), true)
    if extra == %{}, do: %{}, else: %{"chat_message_extra" => extra}
  end

  def chat_delta_metadata(deltas) do
    extra =
      Enum.reduce(Messages.reasoning_fields(), %{}, fn key, acc ->
        values = deltas |> Enum.map(&get(&1, key)) |> Enum.reject(&(&1 == nil))

        cond do
          values == [] ->
            acc

          key == "reasoning_details" ->
            arrays = Enum.filter(values, &is_list/1)

            if arrays == [] do
              acc
            else
              merged =
                arrays
                |> Enum.flat_map(&items/1)
                |> Enum.filter(&is_map/1)
                |> Enum.reduce([], fn incoming, merged ->
                  current = List.first(merged)
                  type = get(incoming, "type")

                  if get(current, "type") == type and
                       member(type, ["reasoning.text", "reasoning.summary"]) do
                    k = if type == "reasoning.text", do: "text", else: "summary"
                    frag = fn m -> if is_binary(get(m, k)), do: get(m, k), else: "" end
                    next = Map.put(current, k, cat([frag.(current), frag.(incoming)]))
                    fields = if k == "text", do: ["signature", "format"], else: ["format"]

                    next =
                      Enum.reduce(fields, next, fn name, n ->
                        old = get(current, name)
                        new = get(incoming, name)

                        if not (is_binary(old) and not missing(old)) and is_binary(new) and
                             not missing(new) do
                          Map.put(n, name, new)
                        else
                          n
                        end
                      end)

                    [next | tl(merged)]
                  else
                    [incoming | merged]
                  end
                end)
                |> Enum.reverse()

              Map.put(acc, key, merged)
            end

          key == "thought_signature" ->
            case values |> Enum.filter(&nonempty/1) |> List.last() do
              nil -> acc
              value -> Map.put(acc, key, value)
            end

          true ->
            value =
              cond do
                Enum.all?(values, &is_binary/1) -> join(values)
                Enum.all?(values, &is_list/1) -> Enum.flat_map(values, &items/1)
                true -> List.last(values)
              end

            Map.put(acc, key, value)
        end
      end)

    if extra == %{}, do: %{}, else: %{"chat_message_extra" => extra}
  end

  def with_call_extras(metadata, []), do: metadata

  def with_call_extras(metadata, extras),
    do: Map.put(metadata, Messages.call_extra_key(), Map.new(extras))

  def with_chat_extra_model(metadata, model) when is_map(metadata) and map_size(metadata) > 0 do
    put_optional(metadata, "chat_extra_model", if(nonempty(model), do: model, else: nil))
  end

  def with_chat_extra_model(metadata, _model), do: metadata

  def call_extra(c) do
    extra = get(c, "extra_content")
    if is_map(extra) and extra != %{}, do: extra, else: nil
  end

  def parse_args(v) do
    decoded =
      cond do
        is_map(v) -> v
        v == nil or v == "" -> %{}
        true -> decode(v)
      end

    if is_map(decoded), do: {:ok, decoded}, else: :error
  end

  def chat(resp, model \\ nil) do
    choice = resp |> get("choices") |> items() |> List.first()
    m = get(choice, "message")
    text = str(coalesce([get(m, "content"), ""]))

    outcome =
      Enum.reduce_while(items(get(m, "tool_calls")), {[], []}, fn c, {calls, extras} ->
        f = get(c, "function")

        case parse_args(get(f, "arguments")) do
          {:ok, value} ->
            call = %{id: get(c, "id"), name: get(f, "name"), args: value}
            extra = call_extra(c)

            extras =
              if extra != nil and is_binary(get(c, "id")),
                do: [{get(c, "id"), extra} | extras],
                else: extras

            {:cont, {[call | calls], extras}}

          :error ->
            {:halt, Error.permanent("openai_chat", "invalid_tool_arguments")}
        end
      end)

    case outcome do
      {:error, _} = err ->
        err

      {calls, extras} ->
        finish = get(choice, "finish_reason")

        meta =
          m
          |> chat_metadata()
          |> with_call_extras(Enum.reverse(extras))
          |> with_chat_extra_model(model)

        out = result(text, Enum.reverse(calls), meta, finish == "tool_calls")
        if finish == "length", do: attach_trace(out, %{"finish_reason" => "length"}), else: out
    end
  end

  def anthropic(resp, model) do
    content = items(get(resp, "content"))

    text =
      content |> Enum.filter(&(get(&1, "type") == "text")) |> Enum.map(&get(&1, "text")) |> join()

    if get(resp, "stop_reason") == "refusal" do
      details = %{
        "stop_reason" => "refusal",
        "stop_details" => get(resp, "stop_details"),
        "partial_text" => text
      }

      {:error,
       Error.base("anthropic", "provider_refusal", "LLM provider declined to answer the request")
       |> Map.put("details", Error.preview(details))}
    else
      calls =
        content
        |> Enum.filter(&(get(&1, "type") == "tool_use"))
        |> Enum.map(fn c ->
          %{id: get(c, "id"), name: get(c, "name"), args: coalesce([get(c, "input"), %{}])}
        end)

      blocks = Messages.thinking(content)

      metadata =
        if blocks == [] do
          %{}
        else
          put_optional(
            %{"anthropic_thinking" => blocks},
            "anthropic_thinking_model",
            if(nonempty(model), do: model, else: nil)
          )
        end

      stop = get(resp, "stop_reason")
      out = result(text, calls, metadata, stop == "tool_use")
      if stop == "max_tokens", do: attach_trace(out, %{"stop_reason" => "max_tokens"}), else: out
    end
  end

  def responses(resp) do
    output = items(get(resp, "output"))

    blocks =
      output
      |> Enum.filter(&(get(&1, "type") == "message"))
      |> Enum.flat_map(&items(get(&1, "content")))

    text =
      blocks
      |> Enum.filter(&member(get(&1, "type"), ["output_text", "text"]))
      |> Enum.map(&get(&1, "text"))
      |> join()

    outcome =
      Enum.reduce_while(output, [], fn c, calls ->
        if get(c, "type") == "function_call" do
          raw = get(c, "arguments")
          decoded = if is_map(raw), do: raw, else: decode(raw)

          if is_map(decoded) do
            {:cont, [%{id: get(c, "call_id"), name: get(c, "name"), args: decoded} | calls]}
          else
            {:halt, Error.permanent("openai_responses", "invalid_tool_arguments")}
          end
        else
          {:cont, calls}
        end
      end)

    case outcome do
      {:error, _} = err ->
        err

      calls ->
        out = result(text, Enum.reverse(calls))

        if get(resp, "status") == "incomplete",
          do: attach_trace(out, %{"status" => "incomplete"}),
          else: out
    end
  end

  def responses_state(resp) do
    status = get(resp, "status")
    details = coalesce([get(resp, "incomplete_details"), get(resp, "error"), resp])
    err = Error.state("openai_responses", status, details)
    text = details |> Error.preview() |> String.downcase()

    if status == "incomplete" and not Error.overflow?(details) and
         (String.contains?(text, "max_output") or String.contains?(text, "output token")) do
      if Enum.any?(items(get(resp, "output")), &(get(&1, "type") == "function_call")) do
        Error.permanent("openai_responses", "output_token_limit")
      else
        nil
      end
    else
      err
    end
  end

  def responses_output([]), do: Error.transport("openai_responses", :empty_response_output)

  def responses_output(output) when is_list(output) do
    case responses(%{"output" => output}) do
      {:assistant, text, calls} ->
        {:assistant, text, calls, %{"responses_items" => output}}

      {:final, text} = parsed ->
        if Enum.any?(output, &member(get(&1, "type"), ["compaction", "reasoning"])) do
          {:final, text, %{"responses_items" => output}, %{}}
        else
          parsed
        end

      other ->
        other
    end
  end

  def responses_output(_), do: Error.transport("openai_responses", :invalid_response_output)
end
