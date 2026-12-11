defmodule SalixAgent.ProviderFaultProxy do
  @moduledoc """
  An HTTP forwarder between an Agent and its model provider, for tests that
  need the provider to fail in the middle of a task. The provider is a real
  one in a `:live_llm` test and `SalixAgent.ScriptedTaskModel` otherwise.

  It sends each request to the provider and streams the answer back as it
  arrives. For the requests its plan selects, it makes one fault instead.

  ## When a fault fires

  A fault fires on a request that carries more tool results than the Agent's
  first request did, so the Agent has already done a step of its task. The
  first request is the measure because a Session can start with tool results
  of its own. A count of requests is not used: the Agent can ask the model for
  other things than its task, and the count would drift.

  ## Faults

    * `:overloaded_in_answer` - HTTP 200 whose stream is one error event with
      the code `server_is_overloaded`. The provider is not asked.
    * `:rate_limited` - HTTP 429. The provider is not asked.
    * `:server_error` - HTTP 503. The provider is not asked.
    * `:stream_ends_early` - the provider is asked, and the stream ends after
      its first event, without the terminal event.
    * `:stream_never_starts` - HTTP 200 with the headers of a stream, and
      then no event. The provider is not asked.

  HTTP 529 is not a fault here: the HTTP server of the proxy cannot send a
  status that has no standard reason phrase.

  ## Credentials

  The proxy holds the provider's credential and headers and puts them on each
  forwarded request. The Agent's own route needs only the proxy's address.
  """
  @behaviour Plug

  import Plug.Conn

  @faults [
    :overloaded_in_answer,
    :rate_limited,
    :server_error,
    :stream_ends_early,
    :stream_never_starts
  ]
  @receive_timeout_ms 300_000
  # Longer than each time the Agent waits for the first event of a stream.
  @silent_stream_hold_ms 3_600_000

  @type fault ::
          :overloaded_in_answer
          | :rate_limited
          | :server_error
          | :stream_ends_early
          | :stream_never_starts
  @type call :: %{
          progressed: boolean(),
          fault: fault() | nil,
          status: non_neg_integer() | nil,
          usage: map() | nil
        }

  @doc """
  Starts a proxy under the test's supervisor and returns its handle.

  Options:

    * `:upstream` - the provider's base URL.
    * `:headers` - headers put on each forwarded request (credential included).
    * `:fault` - one of the faults above, or `nil` to forward everything.
    * `:times` - how many requests in a row get the fault, or `:every` for
      each request from the first fault on. Default 1.
  """
  def start!(opts) do
    fault = Keyword.get(opts, :fault)
    if fault not in [nil | @faults], do: raise(ArgumentError, "unknown fault #{inspect(fault)}")

    state = %{
      upstream: opts |> Keyword.fetch!(:upstream) |> String.trim_trailing("/"),
      headers: Keyword.get(opts, :headers, []),
      fault: fault,
      remaining: if(fault, do: Keyword.get(opts, :times, 1), else: 0),
      first_results: nil,
      calls: []
    }

    id = make_ref()

    agent =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({Agent, fn -> state end}, id: {__MODULE__, :state, id})
      )

    server =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {
            Bandit,
            # A request the proxy holds open must not hold the test's end too.
            plug: {__MODULE__, agent},
            port: 0,
            ip: :loopback,
            startup_log: false,
            thousand_island_options: [num_acceptors: 2, shutdown_timeout: 100]
          },
          id: {__MODULE__, :server, id}
        )
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    %{url: "http://127.0.0.1:#{port}", agent: agent}
  end

  @doc """
  What the proxy saw, one entry per request, oldest first. A request that got
  `:stream_never_starts` has its entry from the moment the stream opened.
  """
  @spec calls(%{agent: pid()}) :: [call()]
  def calls(%{agent: agent}), do: agent |> Agent.get(& &1.calls) |> Enum.reverse()

  @doc "The token usage the provider reported, added over all forwarded requests."
  def usage(proxy) do
    for %{usage: %{} = usage} <- calls(proxy),
        {key, value} <- usage,
        is_integer(value),
        reduce: %{} do
      total -> Map.update(total, key, value, &(&1 + value))
    end
  end

  @impl Plug
  def init(agent), do: agent

  @impl Plug
  def call(conn, agent) do
    {body, conn} = read_whole_body(conn, [])
    results = tool_results(body)

    {fault, progressed, upstream, headers} =
      Agent.get_and_update(agent, &take_fault(&1, results))

    record = fn status, usage ->
      call = %{progressed: progressed, fault: fault, status: status, usage: usage}
      Agent.update(agent, &Map.update!(&1, :calls, fn calls -> [call | calls] end))
    end

    case fault do
      :stream_never_starts ->
        record.(200, nil)
        stream_never_starts(conn)

      _answered ->
        {conn, status, usage} =
          case fault do
            :overloaded_in_answer -> {overloaded_in_answer(conn), 200, nil}
            :rate_limited -> {refused(conn, 429, "rate_limit_exceeded"), 429, nil}
            :server_error -> {refused(conn, 503, "service_unavailable"), 503, nil}
            _forwarded -> forward(conn, body, upstream, headers, fault)
          end

        record.(status, usage)
        conn
    end
  end

  # `results` is nil for a request that offers the model no tools: it is not
  # a step of the task.
  defp take_fault(state, nil), do: {{nil, false, state.upstream, state.headers}, state}

  defp take_fault(%{first_results: nil} = state, results),
    do: take_fault(%{state | first_results: results}, results)

  defp take_fault(state, results) do
    progressed = results > state.first_results

    if progressed and state.remaining != 0 do
      {{state.fault, true, state.upstream, state.headers},
       %{state | remaining: one_less(state.remaining)}}
    else
      {{nil, progressed, state.upstream, state.headers}, state}
    end
  end

  defp one_less(:every), do: :every
  defp one_less(remaining), do: remaining - 1

  defp read_whole_body(conn, acc) do
    case read_body(conn) do
      {:ok, chunk, conn} -> {IO.iodata_to_binary([acc, chunk]), conn}
      {:more, chunk, conn} -> read_whole_body(conn, [acc, chunk])
    end
  end

  # Chat Completions and Responses both carry a finished tool call back as an
  # item of their own: a `tool` message, or a `function_call_output` input.
  defp tool_results(body) do
    case Jason.decode(body) do
      {:ok, %{"tools" => [_ | _], "messages" => messages}} when is_list(messages) ->
        Enum.count(messages, &(is_map(&1) and &1["role"] == "tool"))

      {:ok, %{"tools" => [_ | _], "input" => input}} when is_list(input) ->
        Enum.count(input, &(is_map(&1) and &1["type"] == "function_call_output"))

      _other ->
        nil
    end
  end

  defp overloaded_in_answer(conn) do
    event = %{
      "type" => "error",
      "code" => "server_is_overloaded",
      "message" => "Our servers are currently overloaded. Please try again later."
    }

    conn
    |> put_resp_content_type("text/event-stream")
    |> send_resp(200, "data: " <> Jason.encode!(event) <> "\n\n")
  end

  defp refused(conn, status, code) do
    error = %{"code" => code, "message" => "The provider refused the request. Try again later."}

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{"error" => error}))
  end

  # The hold is a wait on the clock, so a test that drives the clock sees a
  # provider that is idle, not one that works. The Agent gives up on the
  # stream long before the hold ends.
  defp stream_never_starts(conn) do
    conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
    SystemsClock.sleep(@silent_stream_hold_ms)
    conn
  end

  defp forward(conn, body, upstream, headers, fault) do
    into = fn {:data, data}, {request, response} ->
      relay(conn, fault, data, request, response)
    end

    result =
      Req.post(upstream <> provider_path(conn),
        body: body,
        headers: upstream_headers(conn, headers),
        into: into,
        compressed: false,
        decode_body: false,
        retry: false,
        redirect: false,
        receive_timeout: @receive_timeout_ms
      )

    case result do
      {:ok, %{private: %{relay: relay}} = response} ->
        {relay.conn, response.status, reported_usage(relay.sent, response)}

      {:ok, response} ->
        {send_resp(conn, response.status, ""), response.status, nil}

      {:error, _exception} ->
        {send_resp(conn, 502, ""), nil, nil}
    end
  end

  # The provider's base URL has its own version segment, and a route to the
  # proxy's bare address gets one too.
  defp provider_path(conn), do: String.replace_prefix(conn.request_path, "/v1/", "/")

  # The relay state rides the response, so the stream callback stays a function
  # of its arguments. `sent` keeps what went to the Agent, to read usage from.
  defp relay(conn, fault, data, request, response) do
    relay = response.private[:relay] || %{conn: open_stream(conn, response), sent: []}
    {data, next} = cut(fault, data)

    case chunk(relay.conn, data) do
      {:ok, conn} ->
        relay = %{relay | conn: conn, sent: [relay.sent, data]}
        {next, {request, Req.Response.put_private(response, :relay, relay)}}

      {:error, _closed} ->
        {:halt, {request, Req.Response.put_private(response, :relay, relay)}}
    end
  end

  # The first event of a stream is never its terminal event, so a stream that
  # stops after it has no terminal event.
  defp cut(:stream_ends_early, data) do
    case :binary.split(data, "\n\n") do
      [first, _rest] -> {first <> "\n\n", :halt}
      [_no_event_end] -> {data, :halt}
    end
  end

  defp cut(_fault, data), do: {data, :cont}

  defp open_stream(conn, response) do
    type = response |> Req.Response.get_header("content-type") |> List.first()

    conn
    |> then(&if(type, do: put_resp_header(&1, "content-type", type), else: &1))
    |> send_chunked(response.status)
  end

  defp upstream_headers(conn, headers) do
    replaced = for {name, _value} <- headers, do: String.downcase(name)

    kept =
      for {name, value} <- conn.req_headers,
          name in ["content-type", "accept"] or String.starts_with?(name, "x-"),
          name not in replaced,
          do: {name, value}

    kept ++ headers
  end

  defp reported_usage(sent, response) do
    sent = IO.iodata_to_binary(sent)

    case response |> Req.Response.get_header("content-type") |> List.first() do
      "text/event-stream" <> _params ->
        sent
        |> String.split("\n")
        |> Enum.reverse()
        |> Enum.find_value(fn
          "data:" <> json -> json |> String.trim() |> decoded_usage()
          _line -> nil
        end)

      _json ->
        decoded_usage(sent)
    end
  end

  defp decoded_usage(json) do
    case Jason.decode(json) do
      {:ok, %{"usage" => %{} = usage}} -> usage
      {:ok, %{"response" => %{"usage" => %{} = usage}}} -> usage
      _other -> nil
    end
  end
end
