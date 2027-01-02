defmodule SalixLlm.SiteProxy do
  @moduledoc """
  Raw OpenAI-chat-shaped LLM proxy for agent-hosted site APIs — the Salix
  counterpart of willow's `llmClient.Complete/CompleteStream` as used by
  `internal/api/site_llm.go`.

  Unlike the agent-round clients (which speak Salix conversation shapes),
  this takes the site client's OpenAI-style request (`messages`,
  `max_tokens`, `temperature`, `top_p`) verbatim (a Claude request drops
  `temperature` and `top_p`), dispatches by the
  template-resolved protocol exactly like willow's `marshalRequest`, and
  normalizes every provider's response to willow's `ChatResponse` /
  `StreamChunk` JSON shapes:

    * `""` / `"chat_completions"` → `{base}/chat/completions` passthrough
      (model forced by the caller; `max_completion_tokens` for
      gpt-5/gpt-6/o1/o3/o4 models; `stream_options.include_usage` on streams)
    * `"anthropic"` → `{base}/v1/messages` (Salix's Anthropic URL
      convention, sharing `SalixLlm.Anthropic`'s URL and header construction so
      `auth_token` Bearer templates and `default_headers` work here too),
      response converted via willow's `anthropicResponseToChat` mapping
      (stop-reason → finish_reason, cache-aware usage)
    * `"responses"` → `{base}/responses`, output items → chat choices

  Streaming calls `on_chunk` with one normalized chunk map per SSE event and
  returns `{:ok, usage}` on clean completion or `{:error, reason, usage}`
  after a partial stream — the caller decides whether to emit `[DONE]`
  (willow: only on success) and bills whatever usage was observed. A stream
  that ends before the provider said the answer is complete is
  `{:error, {:stream_error, :incomplete}, usage}`. A stream
  that goes quiet is abandoned by `SalixLlm.StreamWatchdog` and reported as
  `{:error, {:stream_idle_timeout, meta}, usage}`.
  """

  alias SalixLlm.{ProviderConfig, SSE}

  @type req :: %{
          optional(:model) => String.t(),
          optional(:prompt_cache_key) => String.t(),
          optional(:cache_prefix_messages) => pos_integer() | nil,
          optional(:messages) => [map()],
          optional(:max_tokens) => integer(),
          optional(:temperature) => number() | nil,
          optional(:top_p) => number() | nil,
          # Responses only: whether the provider keeps the answer.
          optional(:store) => boolean()
        }

  @receive_timeout 300_000

  # The account pool names what served a platform Router's request by
  # writing `"funding"` into the success map (`AccountPool.tag_served/2`).
  # The proxy wraps the body and the usage so that map is its own envelope,
  # never the response body sent to the client or the usage.
  @body :site_proxy_body
  @usage :site_proxy_usage

  @doc """
  One answer. With `opts[:fail_on_error]`, a 200 answer that reports a failure
  is `{:error, {:failed_answer, error, usage}}`, with the usage it reported.
  """
  @spec complete(map() | keyword() | nil, req(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def complete(llm_opts, req, opts \\ []) do
    case complete_served(llm_opts, req, opts) do
      {:ok, resp, _meta} -> {:ok, resp}
      {:error, reason, _meta} -> {:error, reason}
    end
  end

  @doc """
  `complete/3` with the dispatch meta kept apart from the response body:
  `{:ok, resp, meta}` or `{:error, reason, meta}`. On a catalog route,
  `meta["funding"]` names what served or refused the request
  (`SalixAgent.AccountPool`); otherwise `meta` is `%{}`. Neither the
  response body nor the error reason carries it. `opts[:platform_admit]` is the caller's check
  (`SalixAgent.LLMMetering.platform_admit_fun/1`) that a platform key asks before it serves.
  """
  @spec complete_served(map() | keyword() | nil, req(), keyword()) ::
          {:ok, map(), map()} | {:error, term(), map()}
  def complete_served(llm_opts, req, opts \\ []) do
    call = fn llm_opts -> llm_opts |> do_complete(req, opts) |> wrap_body() end

    case routed(put_platform_admit(llm_opts, opts), call) do
      {:ok, %{@body => resp} = envelope} -> {:ok, resp, served_meta(envelope)}
      {:ok, resp} -> {:ok, resp, %{}}
      {:error, reason} -> {:error, without_meta(reason), served_meta(reason)}
    end
  end

  @doc """
  One stream. `opts[:interrupt]` is a message that ends it early, with
  `{:error, :interrupted, usage}` (`SalixLlm.StreamWatchdog`).
  """
  @spec stream(map() | keyword() | nil, req(), (map() -> any()), keyword()) ::
          {:ok, map() | nil} | {:error, term(), map() | nil}
  def stream(llm_opts, req, on_chunk, opts \\ []) when is_function(on_chunk, 1) do
    case stream_served(llm_opts, req, on_chunk, opts) do
      {:ok, usage, _meta} -> {:ok, usage}
      {:error, reason, usage, _meta} -> {:error, reason, usage}
    end
  end

  @doc """
  `stream/4` with the dispatch meta kept apart from the usage:
  `{:ok, usage, meta}` or `{:error, reason, usage, meta}`, `meta` as in
  `complete_served/3`. A stream without usage keeps its meta.
  """
  @spec stream_served(map() | keyword() | nil, req(), (map() -> any()), keyword()) ::
          {:ok, map() | nil, map()} | {:error, term(), map() | nil, map()}
  def stream_served(llm_opts, req, on_chunk, opts \\ []) when is_function(on_chunk, 1) do
    call = fn llm_opts ->
      case do_stream(llm_opts, req, on_chunk, opts) do
        {:ok, usage} -> {:ok, %{@usage => usage}}
        other -> other
      end
    end

    case routed(put_platform_admit(llm_opts, opts), call) do
      {:ok, %{@usage => usage} = envelope} -> {:ok, usage, served_meta(envelope)}
      {:error, reason, usage} -> {:error, reason, usage, %{}}
      # A dispatch that ends before any attempt runs (nothing serves, a fee
      # refusal) answers with a bare error.
      {:error, reason} -> {:error, without_meta(reason), nil, served_meta(reason)}
    end
  end

  defp wrap_body({:ok, resp}), do: {:ok, %{@body => resp}}
  defp wrap_body(other), do: other

  defp served_meta(%{"funding" => funding}) when is_map(funding), do: %{"funding" => funding}
  defp served_meta(_), do: %{}

  defp without_meta(%{} = reason), do: Map.delete(reason, "funding")
  defp without_meta(reason), do: reason

  defp put_platform_admit(llm_opts, opts) do
    admit = Keyword.get(opts, :platform_admit)

    cond do
      not (is_function(admit, 0) or is_function(admit, 1)) -> llm_opts
      not SalixAgent.AccountPool.platform_route?(llm_opts) -> llm_opts
      is_map(llm_opts) -> Map.put(llm_opts, :platform_admit, admit)
      Keyword.keyword?(llm_opts) -> Keyword.put(llm_opts, :platform_admit, admit)
      true -> llm_opts
    end
  end

  # A catalog route (`catalog://`) or a subscription pool route
  # (`subscription://`) names no endpoint to post to: the account pool picks
  # the Profile or account and supplies its endpoint, request id and, for a
  # pool, the worker transport. Every other route posts where it says.
  defp routed(llm_opts, call) do
    if SalixAgent.AccountPool.catalog_route?(llm_opts) or
         SalixAgent.AccountPool.owns_route?(llm_opts),
       do: SalixAgent.AccountPool.dispatch(llm_opts, call),
       else: call.(llm_opts)
  end

  defp do_complete(llm_opts, req, opts) do
    cfg = ProviderConfig.resolve(llm_opts)
    {url, body, headers} = marshal(cfg, req, false)
    receive_timeout = receive_timeout(opts)

    case SalixLlm.Http.post(cfg, url,
           json: body,
           headers: headers,
           receive_timeout: receive_timeout,
           retry: Keyword.get(opts, :retry, :transient)
         ) do
      {:ok, %{status: 200, body: resp}} ->
        answer = SalixLlm.Http.normalize(resp)
        error = opts[:fail_on_error] && answer_error(answer)

        if error,
          do: {:error, {:failed_answer, error, answer_usage(cfg.protocol, answer["usage"])}},
          else: {:ok, decode_response(cfg.protocol, answer)}

      {:ok, %{status: status, body: resp}} ->
        {:error, {:http, status, resp}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp answer_error(%{"error" => %{} = error}), do: error
  defp answer_error(%{"status" => "failed"}), do: %{"message" => "the answer failed"}
  defp answer_error(_answer), do: nil

  defp answer_usage("anthropic", usage), do: anthropic_usage(usage)
  defp answer_usage(_protocol, usage), do: normalize_usage(usage)

  defp receive_timeout(opts) do
    case Keyword.get(opts, :receive_timeout, @receive_timeout) do
      timeout when is_integer(timeout) and timeout > 0 -> timeout
      _ -> @receive_timeout
    end
  end

  defp do_stream(llm_opts, req, on_chunk, opts) do
    cfg = ProviderConfig.resolve(llm_opts)
    {url, body, headers} = marshal(cfg, req, true)

    decoder = stream_decoder(cfg.protocol)

    init = %{
      buffer: "",
      usage: nil,
      decoder: decoder,
      on_chunk: on_chunk,
      meta: %{},
      error: nil,
      done?: false
    }

    into = fn {:data, data}, {req_, resp} ->
      resp =
        if resp.status == 200 do
          st = Req.Response.get_private(resp, :site_proxy, init)
          Req.Response.put_private(resp, :site_proxy, consume(st, data))
        else
          refusal = Req.Response.get_private(resp, :site_proxy_refusal, "")
          refusal = SalixLlm.Http.add_refusal(refusal, data)
          Req.Response.put_private(resp, :site_proxy_refusal, refusal)
        end

      {:cont, {req_, resp}}
    end

    # `SalixLlm.StreamWatchdog` abandons a stream that stops producing events;
    # that surfaces as `{:error, {:stream_idle_timeout, _}, usage}` below, with
    # whatever usage the stream had reported before it went quiet.
    post_opts =
      [
        json: body,
        headers: headers,
        receive_timeout: @receive_timeout,
        retry: false,
        into: into
      ] ++ Keyword.take(opts, [:interrupt])

    case SalixLlm.Http.post(cfg, url, post_opts) do
      {:ok, %{status: 200} = resp} ->
        st = finish_state(resp, init)

        # Every provider can fail *after* the 200 and the first chunks, by
        # emitting an error event on the open stream or by closing it before
        # the answer ends. That is a failed request:
        # the caller must skip `[DONE]` so clients see the truncation.
        cond do
          st.error -> {:error, {:stream_error, st.error}, st.usage}
          st.done? -> {:ok, st.usage}
          true -> {:error, {:stream_error, :incomplete}, st.usage}
        end

      {:ok, %{status: status} = resp} ->
        body = Req.Response.get_private(resp, :site_proxy_refusal, resp.body)
        {:error, {:http, status, body}, nil}

      {:error, reason, partial} ->
        case partial_state(partial, init) do
          # The connection broke after the whole answer had arrived.
          %{done?: true, error: nil} = st -> {:ok, st.usage}
          st -> {:error, reason, st.usage}
        end
    end
  end

  # A stream that fails after it started — a stall, a dropped connection — has
  # often already reported usage: Anthropic sends the input and cache counters
  # on `message_start`. The contract is to bill what was observed.
  defp partial_state(%Req.Response{status: 200} = resp, init), do: finish_state(resp, init)
  defp partial_state(_partial, init), do: init

  # The last event may come with no line end after it.
  defp finish_state(resp, init),
    do: resp |> Req.Response.get_private(:site_proxy, init) |> consume("\n")

  # ---- request marshaling (willow marshalRequest) ----

  defp marshal(cfg, req, stream?) do
    case cfg.protocol do
      "anthropic" -> marshal_anthropic(cfg, req, stream?)
      "responses" -> marshal_responses(cfg, req, stream?)
      _ -> marshal_chat(cfg, req, stream?)
    end
  end

  defp bearer_headers(cfg) do
    [
      {"authorization", "Bearer #{cfg.api_key}"},
      {"content-type", "application/json"},
      {"accept-encoding", "identity"}
    ] ++ Enum.map(cfg.default_headers, fn {k, v} -> {k, v} end)
  end

  defp marshal_chat(cfg, req, stream?) do
    url = String.trim_trailing(cfg.base_url, "/") <> "/chat/completions"

    body =
      %{"model" => cfg.model, "messages" => req[:messages] || []}
      |> put_present("prompt_cache_key", req[:prompt_cache_key])
      |> put_present("temperature", req[:temperature])
      |> put_present("top_p", req[:top_p])
      |> put_chat_max_tokens(cfg.model, effective_max_tokens(cfg, req, nil))

    body =
      if stream? do
        body
        |> Map.put("stream", true)
        |> Map.put("stream_options", %{"include_usage" => true})
      else
        body
      end

    {url, body, bearer_headers(cfg)}
  end

  defp put_chat_max_tokens(body, _model, nil), do: body

  defp put_chat_max_tokens(body, model, max_tokens) do
    SalixMedia.OpenAICompat.put_chat_max_tokens(body, model, max_tokens)
  end

  defp marshal_anthropic(cfg, req, stream?) do
    {system, turns} = split_system(req[:messages] || [])

    cfg =
      case req[:cache_prefix_messages] do
        n when is_integer(n) and n > 0 -> Map.put(cfg, :site_cache_prefix_messages, n)
        _ -> cfg
      end

    {url, body, headers} =
      SalixVerifiedKernel.Provider.site_anthropic(
        %{cfg | max_tokens: effective_max_tokens(cfg, req, nil)},
        Enum.map(turns, &anthropic_message/1),
        system,
        req[:temperature],
        req[:top_p],
        if(stream?, do: "stream", else: "complete")
      )

    {url, body, Enum.uniq(headers ++ [{"accept-encoding", "identity"}])}
  end

  defp marshal_responses(cfg, req, stream?) do
    url = String.trim_trailing(cfg.base_url, "/") <> "/responses"

    body =
      %{
        "model" => cfg.model,
        "input" =>
          Enum.map(req[:messages] || [], fn m ->
            %{"role" => message_field(m, "role") || "user", "content" => text_content(m)}
          end)
      }
      |> put_present("max_output_tokens", effective_max_tokens(cfg, req, nil))
      |> put_present("temperature", req[:temperature])
      |> put_present("top_p", req[:top_p])
      |> put_present("store", req[:store])

    body = if stream?, do: Map.put(body, "stream", true), else: body

    {url, body, bearer_headers(cfg)}
  end

  defp effective_max_tokens(cfg, req, default) do
    case req[:max_tokens] do
      n when is_integer(n) and n > 0 ->
        n

      _ ->
        case cfg.max_tokens do
          n when is_integer(n) and n > 0 -> n
          _ -> default
        end
    end
  end

  defp put_present(body, _key, nil), do: body
  defp put_present(body, _key, ""), do: body
  defp put_present(body, key, value), do: Map.put(body, key, value)

  defp split_system(messages) do
    {system_msgs, turns} =
      Enum.split_with(messages, fn m -> message_field(m, "role") == "system" end)

    system =
      system_msgs
      |> Enum.map(&text_content/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    {(system != "" && system) || nil, turns}
  end

  defp anthropic_message(m) do
    role = if message_field(m, "role") == "assistant", do: "assistant", else: "user"
    %{"role" => role, "content" => text_content(m)}
  end

  # Content may be a plain string or an array of typed blocks (willow's
  # Message.Content json.RawMessage); join the text blocks.
  defp text_content(m) do
    case message_field(m, "content") do
      content when is_binary(content) ->
        content

      blocks when is_list(blocks) ->
        blocks
        |> Enum.map(fn
          %{"type" => "text", "text" => text} when is_binary(text) -> text
          _ -> ""
        end)
        |> Enum.join("\n")

      _ ->
        ""
    end
  end

  defp message_field(m, "role") when is_map(m), do: m["role"] || m[:role]
  defp message_field(m, "content") when is_map(m), do: m["content"] || m[:content]
  defp message_field(_m, _key), do: nil

  # ---- response decoding (willow decodeResponse) ----

  defp decode_response("anthropic", resp), do: anthropic_to_chat(resp)
  defp decode_response("responses", resp), do: responses_to_chat(resp)
  defp decode_response(_, resp), do: project_chat_response(resp)

  # Chat Completions: willow re-marshals through its ChatResponse struct,
  # which projects to the known fields — mirror that.
  defp project_chat_response(resp) when is_map(resp) do
    %{
      "id" => resp["id"] || "",
      "object" => resp["object"] || "",
      "choices" =>
        for choice <- List.wrap(resp["choices"]) do
          %{
            "index" => choice["index"] || 0,
            "message" => project_message(choice["message"] || %{}),
            "finish_reason" => choice["finish_reason"] || ""
          }
        end
    }
    |> put_usage(normalize_chat_usage(resp))
  end

  defp project_chat_response(resp),
    do: %{"id" => "", "object" => "", "choices" => [], "raw" => resp}

  defp project_message(msg) do
    # reasoning → reasoning_content (willow NormalizeReasoning).
    reasoning = msg["reasoning"] || msg["reasoning_content"]

    %{"role" => msg["role"] || "", "content" => msg["content"]}
    |> put_present("tool_call_id", msg["tool_call_id"])
    |> put_present("tool_calls", msg["tool_calls"])
    |> put_present("reasoning_content", reasoning)
    |> put_present("reasoning_details", msg["reasoning_details"])
  end

  defp anthropic_to_chat(resp) do
    text =
      resp["content"]
      |> List.wrap()
      |> Enum.map(fn
        %{"type" => "text", "text" => text} -> text
        _ -> ""
      end)
      |> Enum.join("")

    tool_calls =
      resp["content"]
      |> List.wrap()
      |> Enum.filter(&(&1["type"] == "tool_use"))
      |> Enum.with_index()
      |> Enum.map(fn {block, idx} ->
        %{
          "index" => idx,
          "id" => block["id"],
          "type" => "function",
          "function" => %{
            "name" => block["name"],
            "arguments" => Jason.encode!(block["input"] || %{})
          }
        }
      end)

    message =
      %{"role" => "assistant", "content" => text}
      |> then(fn m -> if tool_calls == [], do: m, else: Map.put(m, "tool_calls", tool_calls) end)

    %{
      "id" => resp["id"] || "",
      "object" => "chat.completion",
      "choices" => [
        %{
          "index" => 0,
          "message" => message,
          "finish_reason" => anthropic_finish(resp["stop_reason"])
        }
      ]
    }
    |> put_usage(anthropic_usage(resp["usage"]))
  end

  defp anthropic_finish(reason) do
    case reason do
      r when r in ["end_turn", "stop_sequence", "", nil] -> "stop"
      "tool_use" -> "tool_calls"
      "max_tokens" -> "length"
      "refusal" -> "content_filter"
      other -> other
    end
  end

  @doc false
  def anthropic_usage(nil), do: nil

  def anthropic_usage(usage) do
    input = usage["input_tokens"] || 0
    output = usage["output_tokens"] || 0
    cache_read = usage["cache_read_input_tokens"] || 0

    cache_write =
      case usage["cache_creation"] do
        %{} = cc ->
          (cc["ephemeral_5m_input_tokens"] || 0) + (cc["ephemeral_1h_input_tokens"] || 0)

        _ ->
          usage["cache_creation_input_tokens"] || 0
      end

    prompt = input + cache_read + cache_write

    %{
      "prompt_tokens" => prompt,
      "completion_tokens" => output,
      "total_tokens" => prompt + output
    }
    |> then(fn u ->
      if cache_write > 0, do: Map.put(u, "cache_creation_input_tokens", cache_write), else: u
    end)
    |> then(fn u ->
      if cache_read > 0,
        do: Map.put(u, "prompt_tokens_details", %{"cached_tokens" => cache_read}),
        else: u
    end)
  end

  defp responses_to_chat(resp) do
    text =
      resp["output"]
      |> List.wrap()
      |> Enum.flat_map(fn
        %{"type" => "message", "content" => content} -> List.wrap(content)
        _ -> []
      end)
      |> Enum.map(fn
        %{"type" => "output_text", "text" => text} -> text
        _ -> ""
      end)
      |> Enum.join("")

    %{
      "id" => resp["id"] || "",
      "object" => "chat.completion",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{"role" => "assistant", "content" => text},
          "finish_reason" => responses_finish(resp)
        }
      ]
    }
    |> put_usage(normalize_chat_usage(resp))
  end

  # `status: "incomplete"` ends an answer early; the reason says why.
  defp responses_finish(resp) do
    case get_in(resp, ["incomplete_details", "reason"]) do
      "max_output_tokens" -> "length"
      "content_filter" -> "content_filter"
      _ -> "stop"
    end
  end

  @doc false
  def normalize_usage(nil), do: nil

  def normalize_usage(usage) when is_map(usage) do
    project_normalized_usage(SalixLlm.Usage.openai(usage))
  end

  def normalize_usage(_), do: nil

  defp normalize_chat_usage(resp) when is_map(resp) do
    project_normalized_usage(SalixLlm.Usage.openai_chat(resp))
  end

  defp normalize_chat_usage(_), do: nil

  defp project_normalized_usage(nil), do: nil

  defp project_normalized_usage(normalized) when is_map(normalized) do
    %{
      "prompt_tokens" => normalized["prompt_tokens"],
      "completion_tokens" => normalized["completion_tokens"],
      "total_tokens" => normalized["total_tokens"]
    }
    |> then(fn u ->
      case normalized["cache_write_input_tokens"] do
        n when is_integer(n) and n > 0 -> Map.put(u, "cache_creation_input_tokens", n)
        _ -> u
      end
    end)
    |> then(fn u ->
      case normalized["cache_read_input_tokens"] do
        n when is_integer(n) and n > 0 ->
          Map.put(u, "prompt_tokens_details", %{"cached_tokens" => n})

        _ ->
          u
      end
    end)
    |> then(fn u ->
      case normalized["reasoning_tokens"] do
        n when is_integer(n) and n > 0 ->
          Map.put(u, "completion_tokens_details", %{"reasoning_tokens" => n})

        _ ->
          u
      end
    end)
  end

  defp usage_has_counts?(usage) when is_map(usage) do
    (usage["prompt_tokens"] || 0) > 0 or
      (usage["completion_tokens"] || 0) > 0 or
      (usage["total_tokens"] || 0) > 0
  end

  defp usage_has_counts?(_), do: false

  defp put_usage(resp, nil), do: resp
  defp put_usage(resp, usage), do: Map.put(resp, "usage", usage)

  # ---- streaming decode ----

  defp stream_decoder("anthropic"), do: &decode_anthropic_event/2
  defp stream_decoder("responses"), do: &decode_responses_event/2
  defp stream_decoder(_), do: &decode_chat_event/2

  defp consume(st, data) do
    {lines, rest} = split_lines(st.buffer <> data)

    Enum.reduce(lines, %{st | buffer: rest}, fn line, acc ->
      case SSE.parse_data_line(line) do
        {:ok, event} ->
          case event_error(event) do
            nil ->
              {chunks, acc} = acc.decoder.(event, acc)
              # After a failure only the usage still counts.
              if is_nil(acc.error), do: Enum.each(chunks, acc.on_chunk)
              %{acc | done?: acc.done? or ends_answer?(event)}

            error ->
              %{acc | error: acc.error || error, usage: failure_usage(event) || acc.usage}
          end

        :error ->
          %{acc | done?: acc.done? or String.trim(line) == "data: [DONE]"}
      end
    end)
  end

  # What says that the answer is complete, in each protocol. A chat stream
  # may also say it with `[DONE]`.
  defp ends_answer?(%{"type" => type})
       when type in ~w(message_stop response.completed response.incomplete),
       do: true

  defp ends_answer?(%{"type" => "message_delta", "delta" => %{"stop_reason" => reason}}),
    do: not is_nil(reason)

  defp ends_answer?(%{"choices" => choices}) when is_list(choices),
    do: Enum.any?(choices, &match?(%{"finish_reason" => reason} when is_binary(reason), &1))

  defp ends_answer?(_event), do: false

  # A failure may carry the usage of the answer up to it.
  defp failure_usage(%{"response" => %{"usage" => usage}}), do: normalize_usage(usage)
  defp failure_usage(%{"usage" => usage}), do: normalize_usage(usage)
  defp failure_usage(_event), do: nil

  # Mid-stream provider failures: Anthropic `{"type":"error"}`, Responses
  # `response.failed`, chat-completions chunks carrying an `error` object.
  defp event_error(%{"type" => "error"} = event), do: event["error"] || event

  defp event_error(%{"type" => "response.failed"} = event),
    do: get_in(event, ["response", "error"]) || event

  defp event_error(%{"error" => %{} = error}), do: error
  defp event_error(_event), do: nil

  defp split_lines(buffer) do
    parts = String.split(buffer, "\n")
    {Enum.drop(parts, -1), List.last(parts) || ""}
  end

  # Chat Completions chunks pass through (projected to willow's StreamChunk
  # fields); usage rides the final chunk when stream_options.include_usage.
  defp decode_chat_event(event, st) do
    event_usage = normalize_chat_usage(event)

    usage =
      cond do
        is_nil(event_usage) -> st.usage
        is_nil(st.usage) or usage_has_counts?(event_usage) -> event_usage
        true -> st.usage
      end

    chunk =
      %{
        "id" => event["id"] || "",
        "object" => event["object"] || "chat.completion.chunk",
        "choices" =>
          for choice <- List.wrap(event["choices"]) do
            delta = choice["delta"] || %{}

            %{
              "index" => choice["index"] || 0,
              "delta" =>
                %{}
                |> put_present("role", delta["role"])
                |> put_present("content", delta["content"])
                |> put_present("tool_calls", delta["tool_calls"])
                |> put_present(
                  "reasoning_content",
                  delta["reasoning"] || delta["reasoning_content"]
                ),
              "finish_reason" => choice["finish_reason"]
            }
          end
      }
      |> put_usage(event_usage)

    {[chunk], %{st | usage: usage}}
  end

  defp decode_anthropic_event(%{"type" => "message_start"} = event, st) do
    message = event["message"] || %{}
    meta = Map.put(st.meta, :id, message["id"] || "")
    usage = anthropic_usage(message["usage"])

    chunk = %{
      "id" => meta[:id],
      "object" => "chat.completion.chunk",
      "choices" => [
        %{"index" => 0, "delta" => %{"role" => "assistant"}, "finish_reason" => nil}
      ]
    }

    {[chunk], %{st | meta: meta, usage: usage || st.usage}}
  end

  defp decode_anthropic_event(%{"type" => "content_block_delta"} = event, st) do
    case event["delta"] do
      %{"type" => "text_delta", "text" => text} when is_binary(text) and text != "" ->
        chunk = %{
          "id" => st.meta[:id] || "",
          "object" => "chat.completion.chunk",
          "choices" => [
            %{"index" => 0, "delta" => %{"content" => text}, "finish_reason" => nil}
          ]
        }

        {[chunk], st}

      _ ->
        {[], st}
    end
  end

  defp decode_anthropic_event(%{"type" => "message_delta"} = event, st) do
    # Final usage: input counters came on message_start; output arrives here.
    output = get_in(event, ["usage", "output_tokens"]) || 0
    base = st.usage || %{"prompt_tokens" => 0, "completion_tokens" => 0, "total_tokens" => 0}

    usage =
      base
      |> Map.put("completion_tokens", output)
      |> Map.put("total_tokens", (base["prompt_tokens"] || 0) + output)

    finish = anthropic_finish(get_in(event, ["delta", "stop_reason"]))

    chunk =
      %{
        "id" => st.meta[:id] || "",
        "object" => "chat.completion.chunk",
        "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => finish}]
      }
      |> put_usage(usage)

    {[chunk], %{st | usage: usage}}
  end

  defp decode_anthropic_event(_event, st), do: {[], st}

  defp decode_responses_event(%{"type" => "response.output_text.delta"} = event, st) do
    case event["delta"] do
      text when is_binary(text) and text != "" ->
        chunk = %{
          "id" => st.meta[:id] || "",
          "object" => "chat.completion.chunk",
          "choices" => [
            %{"index" => 0, "delta" => %{"content" => text}, "finish_reason" => nil}
          ]
        }

        {[chunk], st}

      _ ->
        {[], st}
    end
  end

  defp decode_responses_event(%{"type" => "response.created"} = event, st) do
    {[], %{st | meta: Map.put(st.meta, :id, get_in(event, ["response", "id"]) || "")}}
  end

  # Both events end an answer and carry its usage.
  defp decode_responses_event(%{"type" => type} = event, st)
       when type in ["response.completed", "response.incomplete"] do
    usage = normalize_usage(get_in(event, ["response", "usage"]))

    chunk =
      %{
        "id" => st.meta[:id] || "",
        "object" => "chat.completion.chunk",
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{},
            "finish_reason" => responses_finish(event["response"] || %{})
          }
        ]
      }
      |> put_usage(usage)

    {[chunk], %{st | usage: usage || st.usage}}
  end

  defp decode_responses_event(_event, st), do: {[], st}
end
