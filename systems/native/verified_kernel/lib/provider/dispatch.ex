defmodule SalixVerifiedKernel.Provider.Dispatch do
  @moduledoc false
  import SalixVerifiedKernel.Provider.Common
  alias SalixVerifiedKernel.Provider.{Complete, Error, Messages, Request, Response, Stream, Usage}

  defp provider_name("anthropic"), do: "anthropic"
  defp provider_name("responses"), do: "openai_responses"
  defp provider_name(_), do: "openai_chat"

  def retry(status, seen, attempts) do
    retryable =
      cond do
        is_integer(status) -> status == 408 or status == 429 or status >= 500
        status == :transport -> seen != true
        true -> false
      end

    if retryable and attempts > 1 do
      {:retry, (4 - attempts) * 1000, attempts - 1}
    else
      :stop
    end
  end

  def run(:error, {:http, provider, {status, body}}), do: Error.http(provider, status, body)
  def run(:error, {:transport, provider, reason}), do: Error.transport(provider, reason)

  def run(:error, {:provider_state, provider, {status, details}}),
    do: Error.state(provider, status, details)

  def run(:error, {:output_token_limit, provider, _}) when is_binary(provider),
    do: Error.permanent(provider, "output_token_limit")

  def run(:error, {:invalid_tool_arguments, provider, _}) when is_binary(provider),
    do: Error.permanent(provider, "invalid_tool_arguments")

  def run(:error, {kind, provider, details}) when kind in [:refusal, :context_overflow] do
    {category, message} =
      if kind == :refusal do
        {"provider_refusal", "LLM provider declined to answer the request"}
      else
        {"context_overflow", "LLM provider rejected the request as over context"}
      end

    {:error, Map.put(Error.base(provider, category, message), "details", Error.preview(details))}
  end

  def run(:error, {_, _, _}), do: raise(ArgumentError, "unsupported provider error")

  def run(:blocking_policy, {"compact", _retry_policy}), do: {false, :transient, true}
  def run(:blocking_policy, {_mode, retry_policy}), do: {true, retry_policy, false}

  def run(:config, {overrides, api_key, auth_token}),
    do: Request.config(overrides, api_key, auth_token)

  def run(:encoded_body, {protocol, cfg, messages, tools, mode})
      when is_binary(protocol) and is_list(messages) and is_list(tools) and is_binary(mode),
      do: Request.encoded_body(protocol, cfg, messages, tools, mode)

  def run(:invalidated_thinking_boundary, {protocol, cfg, messages})
      when is_binary(protocol) and is_list(messages),
      do: Request.invalidated_thinking_boundary(protocol, cfg, messages)

  def run(:strip_encoded_anthropic_thinking, {cfg, body}) when is_binary(body),
    do: Request.strip_encoded_anthropic_thinking(cfg, body)

  def run(:endpoint, {protocol, cfg, mode}) when is_binary(protocol) and is_binary(mode),
    do: Request.endpoint(protocol, cfg, mode)

  def run(:site_anthropic, {cfg, messages, system, temperature, top_p, mode})
      when is_binary(mode),
      do: Request.site_anthropic(cfg, messages, system, temperature, top_p, mode)

  def run(:stream_attempts, {"responses", custom}) when custom != true, do: 3
  def run(:stream_attempts, {_protocol, _custom}), do: 1

  def run(:configuration_error, {protocol, reason}) do
    name =
      case protocol do
        "anthropic" -> "Anthropic"
        "responses" -> "OpenAI Responses"
        _ -> "OpenAI Chat"
      end

    {:error,
     Map.put(
       Error.base(
         provider_name(protocol),
         "configuration_error",
         name <> " request was rejected before transport"
       ),
       "reason",
       reason
     )}
  end

  def run(:watchdog_phase, {status, redirect, true})
      when status in [301, 302, 303, 307, 308] and redirect != nil and redirect != false,
      do: :first_event

  def run(:watchdog_phase, {status, _redirect, _location}) when is_integer(status),
    do: :streaming

  def run(:complete, {protocol, resp, model, compact}) when is_binary(protocol),
    do: Complete.response(protocol, resp, model, compact == true)

  def run(:decode_stream, {protocol, raw, model}) when is_binary(protocol) and is_binary(raw),
    do: Complete.stream(protocol, raw, model)

  def run(:events, raw) when is_binary(raw), do: Stream.events(raw)

  def run(:data_line, raw) when is_binary(raw) do
    case Stream.event(raw) do
      nil -> :error
      ev -> {:ok, ev}
    end
  end

  def run(:normalize, v) do
    case decode(v) do
      nil -> v
      decoded -> decoded
    end
  end

  def run(:http_error, {protocol, status, body}),
    do: Error.http(provider_name(protocol), status, body)

  def run(:stream_http_error, {protocol, status, body}) do
    normalized = if protocol == "anthropic", do: decode(body) || body, else: body
    Error.http(provider_name(protocol), status, normalized)
  end

  def run(:transport_error, {protocol, reason}),
    do: Error.transport(provider_name(protocol), reason)

  def run(:retry, {status, seen, attempts}) when is_integer(attempts),
    do: retry(status, seen, attempts)

  def run(:anthropic_parts, {messages, model}) when is_list(messages),
    do:
      messages
      |> then(&Messages.settled_turns(false, &1))
      |> Enum.map(&Messages.bounded_call_ids/1)
      |> Messages.anthropic_parts(model)

  def run(:chat_messages, {messages, model}) when is_list(messages),
    do:
      messages
      |> then(&Messages.settled_turns(false, &1))
      |> Enum.map(&Messages.bounded_call_ids/1)
      |> Messages.chat(model)

  def run(:responses_parts, messages) when is_list(messages),
    do:
      messages
      |> then(&Messages.settled_turns(true, &1))
      |> Enum.map(&Messages.bounded_call_ids/1)
      |> Messages.responses_parts()

  def run(:tools, {protocol, tools}) when is_binary(protocol) and is_list(tools),
    do: Enum.map(tools, &tool_spec(protocol, &1))

  def run(:cache, {system, tools, messages, enabled, trailing}),
    do: Request.cache(system, tools, messages, enabled, trailing)

  def run(:parse_anthropic, {resp, model}), do: Response.anthropic(resp, model)
  def run(:parse_chat, resp), do: Response.chat(resp)
  def run(:parse_responses, resp), do: Response.responses(resp)
  def run(:chat_metadata, resp), do: Response.chat_metadata(resp)
  def run(:chat_delta_metadata, deltas), do: Response.chat_delta_metadata(items(deltas))

  def run(:usage, {:anthropic, v}), do: Usage.anthropic(v)
  def run(:usage, {:openai, v}), do: Usage.openai(v)
  def run(:usage, {:openai_chat, v}), do: Usage.chat(v)
  def run(:usage, {:responses, v}), do: Usage.responses(v)

  def run(:attach_usage, {res, usage, model}), do: Usage.attach(res, usage, model)

  def run(_op, _payload), do: raise(ArgumentError, "unsupported provider operation")

  def resident(_current, :new, {protocol, model, callback}) do
    {Stream.new(protocol, model, callback), :opened}
  end

  def resident(st, :feed, {raw, success}) when is_map(st) and is_binary(raw) do
    Stream.feed(st, raw, success == true)
  end

  def resident(st, :raw, _payload) when is_map(st) do
    {st, Stream.raw_body(st)}
  end

  def resident(st, :finish, _payload) when is_map(st) do
    value = run(:decode_stream, {st.protocol, Stream.raw_body(st), st.model})
    {st, {Stream.final_actions(st), value}}
  end

  def resident(_current, _op, _payload),
    do: raise("provider stream kernel failed: invalid provider stream operation")
end
