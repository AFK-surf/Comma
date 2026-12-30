defmodule SalixWeb.StationLLM do
  @moduledoc """
  The platform's `worker` model for the Sessions of a Workload's station (a
  Cloud VM), as Salix lends it (`SalixWeb.StationProfiles`): a profile of the
  station whose endpoint is here and whose key is a token of the station's
  current connection (`token/3`).

  `POST /v1/station-llm/responses` takes what Codex sends a Responses
  endpoint and passes it, with the model the platform tier names, to the
  tier's own endpoint; what comes back (streamed or not) goes back as it
  came. The station never holds the platform's key. Each call is metered
  against the workspace's billing owner from the usage the provider reports,
  and refused when billing cannot authorize it.

  The provider's status says that an answer began. A stream is an answer only
  when its terminal event came: one that ends before it, or that the provider
  ends as failed, is metered as an error, and a stream that ends early is
  logged with how far it got.

  A token is of the station's Workload generation, not of one connection: a
  reconnect of the same station keeps it, so a turn that runs across a
  reconnect keeps reaching its model. It ends when that generation is no
  longer the device's authorized one (the Workload advanced, stopped, ended
  or is gone). A station with no Workload proof is admitted only while its
  device is connected.
  """

  import Plug.Conn

  require Logger

  alias Salix.Control.Groups
  alias SalixAgent.{LLMMetering, PlatformModels, SubscriptionStore}

  @prefix "slm1."
  @seal_id "station-llm"
  @receive_timeout_ms 600_000
  @max_json_response_bytes 16 * 1024 * 1024
  @default_max_output_tokens 32_000
  @client_tools ~w(function custom local_shell)
  # The events that end a Responses stream: with an answer, or with the provider's failure.
  @answered ~w(response.completed response.incomplete)
  @failed ~w(response.failed error)

  @doc "The path of the route: `<base>/responses`, as Codex asks a Responses endpoint."
  def base_path, do: "/v1/station-llm"

  def path?(path), do: path == base_path() <> "/responses"

  @doc "The platform tier a station is lent, when it is configured for Codex (`responses`)."
  def tier, do: PlatformModels.station_tier()

  @doc """
  The platform tier the station of Group `group_id` is lent (`tier/0`), when
  the hosted model allowance of the Group's billing account allows its model
  (`SalixAgent.HostedModelPolicy.station_tier_allowed?/1`). Otherwise
  `{:error, :platform_model_not_in_plan}`: Salix lends no platform runtime.
  """
  def tier(%{tenant_id: tenant_id, group_id: group_id}) do
    with {:ok, template} <- tier() do
      case SalixAgent.HostedModelPolicy.for_scope(%{tenant_id: tenant_id, group_id: group_id}) do
        {:ok, policy} ->
          case SalixAgent.HostedModelPolicy.station_tier_allowed(policy) do
            {:ok, true} -> {:ok, template}
            {:ok, false} -> {:error, :platform_model_not_in_plan}
            {:error, _} = error -> error
          end

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc "A key for the station of `connection` (its device and the Workload generation it proved)."
  def token(%{tenant_id: tenant} = connection) do
    with {:ok, sealed} <-
           SubscriptionStore.seal(tenant, @seal_id, %{
             "group" => connection.group_id,
             "device" => connection.device_id,
             "workload" => connection[:workload_id],
             "generation" => connection[:workload_generation]
           }) do
      {:ok, @prefix <> tenant <> "." <> Base.url_encode64(sealed, padding: false)}
    end
  end

  @doc "Lets the request in when its key is a token of the device's authorized Workload generation."
  def admit(conn, @prefix <> rest) do
    with [tenant, encoded] <- String.split(rest, ".", parts: 2),
         {:ok, sealed} <- Base.url_decode64(encoded, padding: false),
         {:ok, %{"group" => group, "device" => device} = claims} <-
           SubscriptionStore.open(tenant, @seal_id, sealed),
         :ok <- authorize(tenant, group, device, claims) do
      conn
      |> assign(:auth_role, :station_llm)
      |> assign(:station_llm, %{tenant_id: tenant, group_id: group, device_id: device})
    else
      {:error, reason} -> deny(conn, reason)
      _ -> deny(conn, :invalid_token)
    end
  end

  def admit(conn, _token), do: deny(conn, :not_a_station_llm_token)

  # The Workload generation owns the station's authority (`SalixStore.ComputeStation`);
  # the connector connection does not, so a reconnect does not end the key.
  defp authorize(tenant, group, device, %{"workload" => workload, "generation" => generation})
       when is_binary(workload) and is_integer(generation) do
    case SalixStore.ComputeStation.authorize(%{
           tenant_id: tenant,
           group_id: group,
           device_id: device,
           workload_id: workload,
           workload_generation: generation
         }) do
      {:ok, _owner} -> :ok
      {:error, reason} -> {:error, {:workload_not_authorized, reason}}
    end
  end

  defp authorize(tenant, group, device, _claims) do
    case SalixEnv.Registry.get_device(tenant, group, device) do
      {:ok, %{"status" => "connected"} = current} ->
        case SalixEnv.StationConnection.authorize(
               SalixStore.ComputeStation.connection(tenant, group, current)
             ) do
          {:ok, _owner} -> :ok
          {:error, reason} -> {:error, reason}
        end

      {:ok, _not_connected} ->
        {:error, :device_not_connected}

      _ ->
        {:error, :device_unknown}
    end
  end

  defp deny(conn, reason) do
    Logger.warning("station llm refused: #{inspect(reason)}")

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(401, Jason.encode!(%{error: "unauthorized"}))
    |> halt()
  end

  @doc "Serves `POST /v1/station-llm/responses` for the admitted station."
  def serve(%{assigns: %{station_llm: station}} = conn) do
    with %{} = body <- conn.body_params,
         {:ok, body} <- sanitize_body(body),
         {:ok, template} <- tier(station) do
      proxy(conn, station, template, provider_body(body, template))
    else
      {:error, :platform_model_not_in_plan} ->
        error(conn, 402, "the platform model is not included in the plan")

      {:error, :unsupported_tool} ->
        error(conn, 400, "only client-executed tools are supported")

      {:error, :background} ->
        error(conn, 400, "background responses are not supported")

      {:error, reason} ->
        Logger.warning("station llm model unavailable: #{inspect(reason)}")
        error(conn, 503, "the platform model is not available")

      _ ->
        error(conn, 400, "a JSON body is required")
    end
  end

  defp sanitize_body(%{"background" => true}), do: {:error, :background}

  defp sanitize_body(body) do
    with {:ok, body} <- sanitize_tools(body),
         true <- client_tool_choice?(body["tool_choice"]) do
      {:ok, body}
    else
      _ -> {:error, :unsupported_tool}
    end
  end

  defp sanitize_tools(%{"tools" => tools} = body) when is_list(tools) do
    # Existing Codex stations advertise native search by default.
    tools =
      Enum.reject(
        tools,
        &match?(%{"type" => type} when type in ~w(web_search web_search_preview), &1)
      )

    if Enum.all?(tools, &client_tool?/1),
      do: {:ok, Map.put(body, "tools", tools)},
      else: {:error, :unsupported_tool}
  end

  defp sanitize_tools(%{"tools" => _}), do: {:error, :unsupported_tool}
  defp sanitize_tools(body), do: {:ok, body}

  defp client_tool_choice?(choice) when choice in [nil, "auto", "none", "required"], do: true
  defp client_tool_choice?(choice), do: client_tool?(choice)

  @doc "Whether the client runs a Responses tool, so the provider bills nothing for it."
  def client_tool?(%{"type" => "tool_search", "execution" => "client"}), do: true

  def client_tool?(%{"type" => "namespace", "tools" => tools}) when is_list(tools) do
    Enum.all?(tools, &match?(%{"type" => type} when type in ~w(function custom), &1))
  end

  def client_tool?(%{"type" => type}), do: type in @client_tools
  def client_tool?(_tool), do: false

  defp provider_body(body, template) do
    limit = template["max_tokens"] || @default_max_output_tokens

    max_output_tokens =
      case body["max_output_tokens"] do
        requested when is_integer(requested) and requested > 0 -> min(requested, limit)
        _ -> limit
      end

    body
    |> Map.drop(~w(background service_tier))
    |> Map.merge(%{
      "model" => template["model"],
      "store" => false,
      "max_output_tokens" => max_output_tokens
    })
  end

  defp proxy(conn, station, template, body) do
    with {:ok, owner} <- billing_owner(station),
         ctx = meter_context(owner, template),
         decision <- LLMMetering.before_llm_call(ctx),
         :ok <- authorized(decision) do
      ctx = LLMMetering.capture_decision(ctx, decision)
      started = SystemsClock.monotonic_time(:millisecond)
      {conn, usage, outcome} = forward(conn, template, body)

      _ = LLMMetering.after_llm_call(meter_result(ctx, usage, started, outcome))
      conn
    else
      :billing_owner_missing ->
        Logger.warning("station llm refused: billing_owner_missing")
        error(conn, 403, "billing owner is required")

      {:error, {:billing_unavailable, _decision}} ->
        error(conn, 402, "billing unavailable")

      _ ->
        Logger.warning("station llm billing check failed")

        conn
        |> put_resp_header("retry-after", "5")
        |> error(503, "billing check unavailable")
    end
  end

  defp authorized(:ok), do: :ok
  defp authorized({:ok, decision}) when is_map(decision), do: :ok
  defp authorized(other), do: other

  # What the provider answers goes back as it comes: its status, its content
  # type and its bytes. The usage is read from the answer (the last
  # `response.*` event of a stream, or the body) to meter the call.
  defp forward(conn, template, body) do
    config = template["provider_config"]
    url = String.trim_trailing(config["base_url"], "/") <> "/responses"

    state = %{
      conn: conn,
      sent: false,
      buffer: "",
      usage: nil,
      body: [],
      events: 0,
      last_event: nil,
      ended: nil,
      bytes: 0,
      last_ms: nil,
      client_closed: false
    }

    Process.put(:station_llm, state)

    into = fn {:data, data}, {req, resp} ->
      Process.put(:station_llm, relay(Process.get(:station_llm), resp, data))
      {:cont, {req, resp}}
    end

    result =
      Req.post(url,
        json: body,
        headers: headers(config),
        into: into,
        receive_timeout: @receive_timeout_ms,
        retry: false,
        decode_body: false
      )

    state = Process.delete(:station_llm)

    case {result, state} do
      {{:ok, resp}, %{sent: false} = state} ->
        # Nothing came: the answer is empty.
        conn = state.conn |> put_content_type(resp) |> send_resp(resp.status, "")
        {conn, nil, outcome(resp, state)}

      {{:ok, resp}, state} ->
        {state, usage} =
          if stream?(resp) do
            # A last line that has no line end is still an event of the stream.
            state = stream_events(%{state | buffer: state.buffer <> "\n"})
            {state, state.usage}
          else
            {state, body_usage(state.body)}
          end

        {state.conn, usage, outcome(resp, state)}

      {{:error, reason}, %{sent: false}} ->
        conn = error(conn, 502, "the platform model did not answer")
        {conn, nil, %{status: "error", error_type: "transport_error", error: inspect(reason)}}

      {{:error, reason}, state} ->
        Logger.warning("station llm stream broke: " <> progress(state))
        outcome = %{status: "error", error_type: "transport_error", error: inspect(reason)}
        {state.conn, state.usage, outcome}
    end
  end

  # What the call came to, as the meter records it. The provider's status says
  # that an answer began; a stream is an answer only with its terminal event.
  defp outcome(%{status: status}, _state) when status not in 200..299,
    do: %{status: "error", http_status: status}

  defp outcome(resp, state) do
    cond do
      not stream?(resp) or state.ended in @answered ->
        %{status: "ok"}

      state.ended in @failed ->
        %{status: "error", error_type: "provider_failed"}

      true ->
        Logger.warning("station llm stream ended early: " <> progress(state))
        %{status: "error", error_type: "stream_ended_early"}
    end
  end

  defp stream?(resp) do
    case Req.Response.get_header(resp, "content-type") do
      ["text/event-stream" <> _ | _] -> true
      _ -> false
    end
  end

  # How far a stream got: its events and the type of the last, the bytes that
  # came, how long the provider had been silent, and whether Codex was still there.
  defp progress(state) do
    quiet = if state.last_ms, do: SystemsClock.monotonic_time(:millisecond) - state.last_ms

    "events=#{state.events} last=#{event_name(state.last_event)} bytes=#{state.bytes} " <>
      "quiet_ms=#{quiet || "none"} client=#{if state.client_closed, do: "closed", else: "open"}"
  end

  # The provider's event type when it reads as one, never other text of the stream.
  defp event_name(type) when is_binary(type) do
    if type =~ ~r/\A[a-z_]+(\.[a-z_]+){0,5}\z/ and byte_size(type) <= 64, do: type, else: "other"
  end

  defp event_name(_type), do: "none"

  defp relay(state, resp, data) do
    conn =
      if state.sent,
        do: state.conn,
        else: state.conn |> put_content_type(resp) |> send_chunked(resp.status)

    {conn, client_closed} =
      case chunk(conn, data) do
        {:ok, conn} -> {conn, state.client_closed}
        {:error, _closed} -> {conn, true}
      end

    state = %{
      state
      | conn: conn,
        sent: true,
        bytes: state.bytes + byte_size(data),
        last_ms: SystemsClock.monotonic_time(:millisecond),
        client_closed: client_closed
    }

    cond do
      stream?(resp) -> stream_events(%{state | buffer: state.buffer <> data})
      resp.status not in 200..299 -> state
      state.bytes <= @max_json_response_bytes -> %{state | body: [data | state.body]}
      true -> %{state | body: []}
    end
  end

  defp put_content_type(conn, resp) do
    case Req.Response.get_header(resp, "content-type") do
      [type | _] -> put_resp_header(conn, "content-type", type)
      [] -> conn
    end
  end

  # Complete lines of an SSE stream: the usage of its last `response.*` event
  # that has one, how many events came, the last, and the one that ended it.
  defp stream_events(state) do
    lines = String.split(state.buffer, "\n")
    {complete, [rest]} = Enum.split(lines, -1)

    # SSE allows the space after the colon to be left out; JSON reads past it.
    Enum.reduce(complete, %{state | buffer: rest}, fn
      "data:" <> json, acc ->
        case Jason.decode(json) do
          {:ok, %{} = event} -> event(acc, event)
          _ -> acc
        end

      _line, acc ->
        acc
    end)
  end

  defp event(state, event) do
    type = event["type"]

    usage =
      case event do
        %{"response" => %{"usage" => %{} = found}} -> found
        _ -> state.usage
      end

    ended = if type in @answered or type in @failed, do: type, else: state.ended
    %{state | usage: usage, events: state.events + 1, last_event: type, ended: ended}
  end

  defp body_usage([]), do: nil

  defp body_usage(chunks) do
    case Jason.decode(Enum.reverse(chunks)) do
      {:ok, %{"usage" => %{} = usage}} -> usage
      _ -> nil
    end
  end

  defp headers(config) do
    auth =
      case config["api_key"] do
        key when is_binary(key) and key != "" -> [{"authorization", "Bearer " <> key}]
        _ -> []
      end

    auth ++
      Enum.map(config["default_headers"] || %{}, fn {k, v} -> {to_string(k), to_string(v)} end)
  end

  defp error(conn, status, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: %{message: message}}))
  end

  # ---- metering ----

  defp meter_context(owner, template) do
    %{
      entrypoint: "station_llm",
      actor_type: "station",
      provider: template["provider"] || "openai",
      credential_scope: "platform",
      model: template["model"],
      started_at_ms: SystemsClock.system_time(:millisecond)
    }
    |> Map.merge(owner)
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
    |> Map.new()
  end

  @doc "The billing owner of a Group, as the meter names it."
  def billing_owner(%{tenant_id: tenant, group_id: group}) do
    with {:ok, record} <- Groups.get_for_runtime(group, tenant),
         %{"billing_account_id" => account_id} = owner <- record["billing_owner"],
         true <- is_binary(account_id) and account_id != "" do
      {:ok,
       %{
         billing_account_id: account_id,
         surface: owner["surface"],
         product_owner_type: owner["product_owner_type"],
         product_owner_id: owner["product_owner_id"],
         tenant_id: owner["salix_tenant_id"] || tenant,
         group_id: owner["salix_group_id"] || group,
         salix_tenant_id: owner["salix_tenant_id"] || tenant,
         salix_group_id: owner["salix_group_id"] || group,
         charge_policy: owner["charge_policy"]
       }}
    else
      {:error, :not_found} -> :billing_owner_missing
      {:error, _} = error -> error
      _ -> :billing_owner_missing
    end
  end

  defp meter_result(ctx, usage, started, outcome) do
    outcome =
      if outcome.status == "ok" and (is_nil(usage) or usage == %{}) do
        Logger.warning("station llm successful response has no usage: usage_missing")
        Map.put(outcome, :quality, ["usage_missing"])
      else
        outcome
      end

    ctx
    |> Map.merge(outcome)
    |> Map.merge(%{
      duration_ms: SystemsClock.monotonic_time(:millisecond) - started,
      completed_at_ms: SystemsClock.system_time(:millisecond),
      response_kind: "station_llm",
      usage: normalize_usage(usage)
    })
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  # The Responses API's usage, as the meter counts it.
  defp normalize_usage(usage) when is_nil(usage) or usage == %{}, do: %{}

  defp normalize_usage(usage) do
    input = usage["input_tokens"] || 0
    output = usage["output_tokens"] || 0

    %{
      "prompt_tokens" => input,
      "completion_tokens" => output,
      "total_tokens" => usage["total_tokens"] || input + output,
      "cache_read_input_tokens" => get_in(usage, ["input_tokens_details", "cached_tokens"]) || 0,
      "cache_write_input_tokens" => 0
    }
  end
end
