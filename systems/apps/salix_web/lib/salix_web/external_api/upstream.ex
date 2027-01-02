defmodule SalixWeb.ExternalAPI.Upstream do
  @moduledoc """
  One attempt of an external model API request on the platform route that
  `SalixAgent.AccountPool` chose.

  A request whose protocol the route speaks passes through; a text-only chat
  completion on another protocol is translated by `SalixLlm.SiteProxy`. The
  answer names the catalog model, never the platform's route or its cost.

  Once a stream reached the client, or the provider reported usage, the
  attempt always answers `{:ok, result}`, with an error `outcome` when it
  failed: the usage seen so far must be metered, and no other route may start
  over. A client that goes away does not stop the read, for the same reason.
  `job.interrupt` does (`SalixWeb.ExternalAPI.Calls`).
  """

  alias SalixAgent.LLM.Error
  alias SalixLlm.{ProviderConfig, SiteProxy, Usage}
  alias SalixVerifiedKernel.Provider, as: Kernel
  alias SalixWeb.ExternalAPI.Request

  @receive_timeout_ms 600_000
  @sink {__MODULE__, :sink}
  @relay :external_api_relay

  @anthropic_betas ~w(interleaved-thinking- fine-grained-tool-streaming- context-management-
                      effort- prompt-caching- extended-cache-ttl- token-efficient-tools-
                      claude-code- structured-outputs- output-128k- context-1m-)

  @typedoc "`text` is the translated form (`Request.text_only/1`), or nil for a passthrough."
  @type job :: %{
          request: Request.t(),
          text: map() | nil,
          betas: [String.t()],
          request_id: String.t(),
          interrupt: term(),
          created: integer()
        }
  @type result :: %{
          optional(:body) => map(),
          usage: map() | nil,
          outcome: map()
        }

  @doc """
  Runs `fun` with `conn` as the client of the streams it starts, and answers
  its result, the connection after them, and whether a stream was sent.
  """
  def with_client(conn, fun) do
    Process.put(@sink, %{conn: conn, sent?: false, closed?: false})
    result = fun.()
    %{conn: conn, sent?: sent?} = Process.get(@sink)
    {result, conn, sent?}
  after
    Process.delete(@sink)
  end

  @doc "The `call` of `SalixAgent.AccountPool.dispatch/4`."
  @spec call(map(), job()) :: {:ok, result()} | {:error, map()}
  def call(opts, %{request: request} = job) do
    cond do
      opts["protocol"] == request.protocol and request.stream? -> stream(opts, job)
      opts["protocol"] == request.protocol -> complete(opts, job)
      request.stream? -> stream_text(opts, job)
      true -> complete_text(opts, job)
    end
  end

  @doc "An error event in the stream format of `protocol`."
  def error_event("anthropic", message),
    do:
      event("error", %{
        "type" => "error",
        "error" => %{"type" => "api_error", "message" => message}
      })

  def error_event("responses", message),
    do:
      event("error", %{
        "type" => "error",
        "code" => "api_error",
        "message" => message,
        "param" => nil
      })

  def error_event(_chat, message),
    do: event(nil, %{"error" => %{"type" => "api_error", "message" => message, "code" => nil}})

  # ---- passthrough ----

  defp complete(opts, %{request: request} = job) do
    {cfg, url, headers, body} = prepare(opts, job, "complete")

    case SalixLlm.Http.post(cfg, url,
           json: body,
           headers: headers,
           receive_timeout: @receive_timeout_ms,
           retry: false
         ) do
      {:ok, %{status: 200, body: answer}} ->
        case SalixLlm.Http.normalize(answer) do
          %{"error" => %{} = error} = answer ->
            failed_answer(opts, request, error, answer_usage(request.protocol, answer))

          %{"status" => "failed"} = answer ->
            failed_answer(opts, request, "failed", answer_usage(request.protocol, answer))

          %{} = answer ->
            {:ok,
             %{
               body: public(answer, request.model),
               usage: answer_usage(request.protocol, answer),
               outcome: ok()
             }}

          _other ->
            Error.http(opts["provider"], 502, "unreadable answer")
        end

      {:ok, %{status: status, body: answer}} ->
        refused(opts, request, status, answer)

      {:error, reason} ->
        Error.transport(opts["provider"], reason)
    end
  end

  defp stream(opts, %{request: request} = job) do
    {cfg, url, headers, body} = prepare(opts, job, "stream")

    init = %{
      protocol: request.protocol,
      model: request.model,
      include_usage?: request.include_usage?,
      buffer: "",
      lines: [],
      usage: nil,
      ended: nil,
      refusal: ""
    }

    into = fn {:data, data}, {req, resp} ->
      relay = Req.Response.get_private(resp, @relay, init)

      relay =
        if resp.status == 200,
          do: relay(relay, data),
          else: %{relay | refusal: SalixLlm.Http.add_refusal(relay.refusal, data)}

      {:cont, {req, Req.Response.put_private(resp, @relay, relay)}}
    end

    result =
      SalixLlm.Http.post(cfg, url,
        json: body,
        headers: headers ++ [{"accept-encoding", "identity"}],
        receive_timeout: @receive_timeout_ms,
        retry: false,
        interrupt: job.interrupt,
        into: into
      )

    case result do
      {:ok, %{status: 200} = resp} ->
        relay = last_event(resp, init)
        finish(request, usage(relay.protocol, relay.usage), relay.ended, no_answer(opts))

      {:ok, %{status: status} = resp} ->
        relay = Req.Response.get_private(resp, @relay, init)

        refused(
          opts,
          request,
          status,
          if(relay.refusal == "", do: resp.body, else: relay.refusal)
        )

      {:error, reason, partial} ->
        relay = if match?(%{status: 200}, partial), do: last_event(partial, init), else: init
        ended = relay.ended || if(reason == :interrupted, do: :interrupted)
        error = Error.transport(opts["provider"], reason)
        finish(request, usage(relay.protocol, relay.usage), ended, error)
    end
  end

  # A last event with no blank line after it is still an event.
  defp last_event(resp, init),
    do: resp |> Req.Response.get_private(@relay, init) |> relay("\n\n")

  # `error` is the answer of an attempt that left no trace: nothing reached
  # the client and no usage was reported, so another route may serve.
  defp finish(request, usage, ended, error) do
    cond do
      ended == :done ->
        {:ok, %{usage: usage, outcome: ok()}}

      sent?() ->
        emit(error_event(request.protocol, "the model stopped before the answer was complete"))
        {:ok, %{usage: usage, outcome: failed(ended)}}

      reported?(usage) or ended == :interrupted ->
        {:ok, %{usage: usage, outcome: failed(ended)}}

      true ->
        error
    end
  end

  defp failed(:failed), do: %{status: "error", error_type: "provider_failed"}
  defp failed(:interrupted), do: %{status: "error", error_type: "interrupted"}
  defp failed(nil), do: %{status: "error", error_type: "stream_ended_early"}

  defp failed_answer(opts, request, error, usage),
    do: finish(request, usage, :failed, Error.http(opts["provider"], 502, error))

  defp no_answer(opts), do: Error.http(opts["provider"], 502, "the stream had no answer")

  defp reported?(%{} = usage),
    do: (usage["prompt_tokens"] || 0) + (usage["completion_tokens"] || 0) > 0

  defp reported?(_usage), do: false

  defp prepare(opts, %{request: request} = job, mode) do
    cfg = ProviderConfig.resolve(opts)
    {url, headers} = Kernel.endpoint(request.protocol, cfg, mode)

    body =
      request.body
      |> Map.put("model", cfg.model)
      |> put_max_tokens(request, cfg.model)
      |> put_mode(request)

    if url =~ "/publishers/anthropic/models/" do
      # Vertex names the model in the URL and the version in the body.
      body = body |> Map.delete("model") |> Map.put("anthropic_version", "vertex-2023-10-16")
      {cfg, url, put_betas(headers, job), body}
    else
      {cfg, url, put_betas(headers, job), body}
    end
  end

  defp put_max_tokens(body, %{max_tokens: nil}, _model), do: body

  defp put_max_tokens(body, %{protocol: "chat_completions", max_tokens: max}, model) do
    body
    |> Map.drop(["max_tokens", "max_completion_tokens"])
    |> SalixMedia.OpenAICompat.put_chat_max_tokens(model, max)
  end

  defp put_max_tokens(body, %{protocol: "anthropic", max_tokens: max}, _model),
    do: Map.put(body, "max_tokens", max)

  defp put_max_tokens(body, %{protocol: "responses", max_tokens: max}, _model),
    do: Map.put(body, "max_output_tokens", max)

  defp put_mode(body, %{protocol: "responses"}), do: Map.put(body, "store", false)

  # The meter needs the usage of every stream, asked for or not.
  defp put_mode(body, %{protocol: "chat_completions", stream?: true}),
    do: Map.put(body, "stream_options", %{"include_usage" => true})

  defp put_mode(body, _request), do: Map.delete(body, "stream_options")

  # A beta can change what a request costs, so only known ones pass.
  defp put_betas(headers, %{request: %{protocol: "anthropic"}, betas: betas}) do
    {own, headers} =
      Enum.split_with(headers, fn {name, _value} -> String.downcase(name) == "anthropic-beta" end)

    asked = Enum.filter(betas, &String.starts_with?(&1, @anthropic_betas))

    case Enum.uniq(Enum.map(own, &elem(&1, 1)) ++ asked) do
      [] -> headers
      betas -> headers ++ [{"anthropic-beta", Enum.join(betas, ",")}]
    end
  end

  defp put_betas(headers, _job), do: headers

  # ---- translated chat completions ----

  defp complete_text(opts, %{request: request, text: text} = job) do
    case SiteProxy.complete(opts, text,
           retry: false,
           receive_timeout: @receive_timeout_ms,
           fail_on_error: true
         ) do
      {:ok, answer} ->
        body = Map.merge(answer, %{"model" => request.model, "created" => job.created})
        {:ok, %{body: body, usage: Usage.openai(answer["usage"]), outcome: ok()}}

      {:error, {:failed_answer, error, usage}} ->
        failed_answer(opts, request, error, Usage.openai(usage))

      {:error, reason} ->
        text_error(opts, request, reason)
    end
  end

  defp stream_text(opts, %{request: request, text: text} = job) do
    on_chunk = fn chunk -> emit(text_chunk(chunk, job)) end

    case SiteProxy.stream(opts, text, on_chunk, interrupt: job.interrupt) do
      {:ok, usage} ->
        if sent?() or reported?(usage) do
          if request.include_usage? and usage, do: emit(usage_chunk(usage, job))
          emit("data: [DONE]\n\n")
          {:ok, %{usage: Usage.openai(usage), outcome: ok()}}
        else
          no_answer(opts)
        end

      {:error, reason, usage} ->
        ended =
          case reason do
            :interrupted -> :interrupted
            {:stream_error, :incomplete} -> nil
            _ -> :failed
          end

        finish(request, Usage.openai(usage), ended, text_error(opts, request, reason))
    end
  end

  defp text_error(opts, request, {:http, status, body}), do: refused(opts, request, status, body)
  defp text_error(opts, _request, {:stream_error, :incomplete}), do: no_answer(opts)

  defp text_error(opts, _request, {:stream_error, error}),
    do: Error.http(opts["provider"], 502, error)

  defp text_error(opts, _request, reason), do: Error.transport(opts["provider"], reason)

  # Every stream opens with the role, which not every protocol sends.
  defp text_chunk(chunk, job) do
    chunk = chunk |> Map.delete("usage") |> Map.merge(chunk_fields(job))

    if sent?(),
      do: event(nil, chunk),
      else: event(nil, put_in(chunk, ["choices", Access.at(0), "delta", "role"], "assistant"))
  end

  defp usage_chunk(usage, job),
    do: event(nil, Map.merge(chunk_fields(job), %{"choices" => [], "usage" => usage}))

  defp chunk_fields(job) do
    %{
      "id" => "chatcmpl-" <> job.request_id,
      "object" => "chat.completion.chunk",
      "created" => job.created,
      "model" => job.request.model
    }
  end

  # ---- server-sent events ----

  defp relay(relay, data) do
    [rest | lines] = (relay.buffer <> data) |> String.split("\n") |> Enum.reverse()

    lines
    |> Enum.reverse()
    |> Enum.reduce(%{relay | buffer: rest}, &line(String.trim_trailing(&1, "\r"), &2))
  end

  defp line("", %{lines: []} = relay), do: relay

  defp line("", %{lines: lines} = relay),
    do: lines |> Enum.reverse() |> sse_event(%{relay | lines: []})

  # A comment keeps the connection open; its text is the provider's.
  defp line(":" <> _comment, relay) do
    if sent?(), do: emit(": keep-alive\n\n")
    relay
  end

  defp line(line, relay), do: %{relay | lines: [line | relay.lines]}

  defp sse_event(lines, relay) do
    data =
      lines
      |> Enum.flat_map(fn
        "data:" <> data -> [String.trim_leading(data)]
        _other -> []
      end)
      |> Enum.join("\n")

    case data do
      "[DONE]" ->
        if is_nil(relay.ended) and (sent?() or not is_nil(relay.usage)) do
          emit("data: [DONE]\n\n")
          %{relay | ended: :done}
        else
          relay
        end

      data ->
        case Jason.decode(data) do
          {:ok, %{} = event} -> relay_event(event, relay)
          _ -> relay
        end
    end
  end

  defp relay_event(event, relay) do
    ended = ended(event)
    relay = %{relay | usage: event_usage(relay, event), ended: relay.ended || ended}

    # A provider's failure is told once, in the gateway's words.
    if :failed not in [relay.ended, ended], do: emit_event(public(event, relay.model), relay)
    relay
  end

  defp emit_event(chunk, %{protocol: "chat_completions", include_usage?: false})
       when is_map_key(chunk, "usage") do
    if chunk["choices"] != [], do: emit(event(nil, Map.delete(chunk, "usage")))
  end

  defp emit_event(chunk, %{protocol: "chat_completions"}), do: emit(event(nil, chunk))
  defp emit_event(event, _relay), do: emit(event(event["type"], event))

  defp ended(%{"type" => type}) when type in ~w(message_stop response.completed
         response.incomplete),
    do: :done

  defp ended(%{"type" => type}) when type in ~w(error response.failed), do: :failed
  defp ended(%{"error" => %{}}), do: :failed
  defp ended(_event), do: nil

  # Anthropic counts the input when a message starts and the output when it
  # ends; the other protocols report once, at the end.
  defp event_usage(%{protocol: "anthropic"} = relay, event) do
    case event do
      %{"type" => "message_start", "message" => %{"usage" => %{} = usage}} -> usage
      %{"type" => "message_delta", "usage" => %{} = usage} -> merge_usage(relay.usage, usage)
      _ -> relay.usage
    end
  end

  defp event_usage(%{protocol: "responses"}, %{"response" => %{"usage" => %{} = usage}}),
    do: usage

  defp event_usage(%{protocol: "chat_completions"} = relay, event) when is_map(event) do
    case Usage.openai_chat(event) do
      nil ->
        relay.usage

      parsed ->
        if is_nil(relay.usage) or chat_usage_has_counts?(parsed), do: event, else: relay.usage
    end
  end

  defp event_usage(relay, _event), do: relay.usage

  defp chat_usage_has_counts?(usage) when is_map(usage) do
    (usage["prompt_tokens"] || 0) > 0 or
      (usage["completion_tokens"] || 0) > 0 or
      (usage["total_tokens"] || 0) > 0 or
      (usage["cache_read_input_tokens"] || 0) > 0
  end

  defp merge_usage(usage, later),
    do: Map.merge(usage || %{}, Map.reject(later, fn {_key, value} -> is_nil(value) end))

  defp event(nil, data), do: ["data: ", Jason.encode!(data), "\n\n"]
  defp event(name, data), do: ["event: ", name, "\ndata: ", Jason.encode!(data), "\n\n"]

  # ---- client ----

  # An answer that is not a stream is read outside the client's process.
  defp sent?, do: match?(%{sent?: true}, Process.get(@sink))

  defp emit(data) do
    sink = Process.get(@sink)
    unless sink.closed?, do: Process.put(@sink, send_event(sink, data))
    :ok
  end

  # A client that went away fails the write in more than one way, and none of
  # them may stop the read: the usage comes last.
  defp send_event(sink, data) do
    conn = if sink.sent?, do: sink.conn, else: open(sink.conn)

    case Plug.Conn.chunk(conn, data) do
      {:ok, conn} -> %{conn: conn, sent?: true, closed?: false}
      {:error, _closed} -> %{conn: conn, sent?: true, closed?: true}
    end
  rescue
    _closed -> %{sink | sent?: true, closed?: true}
  catch
    # An HTTP/2 write is a call to the connection process, which may be gone.
    :exit, _closed -> %{sink | sent?: true, closed?: true}
  end

  defp open(conn) do
    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream")
    |> Plug.Conn.put_resp_header("cache-control", "no-store")
    |> Plug.Conn.put_resp_header("x-accel-buffering", "no")
    |> Plug.Conn.send_chunked(200)
  end

  # ---- answers ----

  defp ok, do: %{status: "ok"}

  # The answer as the client sees it: the model it asked for, and nothing of
  # the platform's route (an aggregator names the provider and its price).
  defp public(answer, model) do
    answer
    |> public_fields(model)
    |> public_nested("message", model)
    |> public_nested("response", model)
  end

  defp public_nested(answer, key, model) do
    case answer do
      %{^key => %{} = nested} -> Map.put(answer, key, public_fields(nested, model))
      _ -> answer
    end
  end

  defp public_fields(map, model) do
    map = Map.delete(map, "provider")
    map = if is_map_key(map, "model"), do: Map.put(map, "model", model), else: map

    case map do
      %{"usage" => %{} = usage} ->
        Map.put(map, "usage", Map.drop(usage, ~w(cost cost_details is_byok)))

      _ ->
        map
    end
  end

  # A protocol's usage, as the meter counts it.
  defp answer_usage("chat_completions", answer), do: Usage.openai_chat(answer)
  defp answer_usage(protocol, answer), do: usage(protocol, answer["usage"])

  defp usage("anthropic", usage), do: Usage.anthropic(usage)
  defp usage("responses", usage), do: Usage.responses(usage)
  defp usage("chat_completions", usage), do: Usage.openai_chat(usage)

  # A provider's words may name its account or its route, so none of them is
  # told: only which field of the request it refused, or that the input is too
  # long. A refusal that is not about the request is about the platform.
  defp refused(opts, %{protocol: protocol}, status, body) do
    {:error, meta} = Error.http(opts["provider"], status, body)

    cond do
      # Some providers answer 400 when the platform's account is out of credit.
      # That is no fault of the request, and another route may still serve it.
      Error.provider_quota_exhausted?(meta) ->
        {:error, Map.put(meta, "status", 503)}

      status not in [400, 413, 422] ->
        {:error, meta}

      meta["category"] == "context_overflow" ->
        {:error, Map.put(meta, "client_message", "the input is too long for the model")}

      field = refused_field(protocol, body) ->
        {:error, Map.put(meta, "client_message", "the model refused the value of #{field}")}

      true ->
        {:error, meta}
    end
  end

  # OpenAI names the field in `param`; Anthropic starts its message with it.
  defp refused_field(protocol, body) do
    error =
      case SalixLlm.Http.normalize(body) do
        %{"error" => %{} = error} -> error
        _ -> %{}
      end

    Enum.find_value([error["param"], error["message"]], fn text ->
      with true <- is_binary(text),
           [_, field] <- Regex.run(~r/\A([a-z_]+)(?:[.:\[]|\z)/, text),
           true <- Request.field?(protocol, field),
           do: field,
           else: (_ -> nil)
    end)
  end
end
