defmodule BridgeForTeamsWeb.MCP.Server do
  @moduledoc """
  The remote MCP server of Comma for Teams: stateless Streamable HTTP with
  JSON-RPC 2.0 (`POST /mcp`, protocol `2025-03-26`) on the dashboard endpoint.

  Authentication is the BFT CLI Bearer session (`BridgeForTeamsWeb.CLISessionAuth`),
  the same check as the dashboard API. A request without a valid CLI session
  token gets 401 with `WWW-Authenticate: Bearer`. The server never reads or
  writes the browser session cookie.

  Methods: `initialize`, `notifications/initialized` (and other notifications,
  202 with no body), `ping`, `tools/list` and `tools/call`. A JSON array is a
  batch of at most 32 messages.

  A tool call becomes one dashboard API request (`BridgeForTeamsWeb.MCP.Tools`)
  that `BridgeForTeamsWeb.MCP.InternalDispatch` sends through
  `BridgeForTeamsWeb.DashboardRouter` with the caller's own `Authorization`
  header. The router's pipelines and the controllers authorize it as they
  authorize the same HTTP request. A 2xx response is the tool result. Any
  other status is a tool error (`isError: true`) with its `status`, `code`,
  `message` and `details`.

  `GET /mcp` gets 405: the server opens no SSE stream.
  """

  @behaviour Plug

  import Plug.Conn

  alias BridgeForTeamsWeb.CLISessionAuth
  alias BridgeForTeamsWeb.MCP.{InternalDispatch, Tools}

  @protocol_version "2025-03-26"
  @supported_versions ["2025-03-26", "2025-06-18", "2024-11-05"]
  @max_body_bytes 2 * 1024 * 1024
  @max_batch 32
  @max_result_bytes 4 * 1024 * 1024

  @impl true
  def init(action), do: action

  @impl true
  def call(conn, :get) do
    conn
    |> put_resp_header("allow", "POST")
    |> json(405, %{"error" => %{"code" => "method_not_allowed", "message" => "Use POST."}})
  end

  def call(conn, :post) do
    with {:ok, raw} <- body(conn),
         {:ok, identity} <- authenticate(conn) do
      raw
      |> Jason.decode()
      |> handle(%{conn: conn, identity: identity})
      |> respond(conn)
    else
      {:error, :too_large} ->
        json(conn, 413, %{"error" => %{"code" => "too_large", "message" => "Body too large."}})

      {:error, :unauthenticated} ->
        conn
        |> put_resp_header("www-authenticate", ~s(Bearer realm="comma-for-teams"))
        |> json(401, %{
          "error" => %{"code" => "unauthenticated", "message" => "Run bft auth login first."}
        })

      {:error, :refresh_failed} ->
        json(conn, 500, %{
          "error" => %{
            "code" => "cli_session_refresh_failed",
            "message" => "Could not refresh the BFT CLI session. Retry the request."
          }
        })
    end
  end

  @doc """
  Reads the `POST /mcp` body, at most 2 MiB, into `conn.assigns.mcp_body`
  (`DashboardEndpoint` calls it in place of `Plug.Parsers`). A larger body
  sets `mcp_body_too_large`.
  """
  @spec read_body(Plug.Conn.t()) :: Plug.Conn.t()
  def read_body(conn), do: read_body(conn, [], 0)

  defp read_body(conn, acc, size) do
    case Plug.Conn.read_body(conn, length: 262_144, read_length: 262_144) do
      {:ok, chunk, conn} when size + byte_size(chunk) <= @max_body_bytes ->
        assign(conn, :mcp_body, IO.iodata_to_binary(Enum.reverse([chunk | acc])))

      {:more, chunk, conn} when size + byte_size(chunk) <= @max_body_bytes ->
        read_body(conn, [chunk | acc], size + byte_size(chunk))

      {:error, _reason} ->
        assign(conn, :mcp_body, "")

      {_status, _chunk, conn} ->
        assign(conn, :mcp_body_too_large, true)
    end
  end

  defp body(%{assigns: %{mcp_body_too_large: true}}), do: {:error, :too_large}
  defp body(%{assigns: %{mcp_body: raw}}), do: {:ok, raw}
  defp body(_conn), do: {:ok, ""}

  defp authenticate(conn) do
    CLISessionAuth.authenticate(conn)
  end

  # ── JSON-RPC ────────────────────────────────────────────────────────────

  defp handle({:error, _reason}, _ctx), do: {:error_reply, rpc_error(nil, -32_700, "Parse error")}

  defp handle({:ok, []}, _ctx), do: {:error_reply, rpc_error(nil, -32_600, "Invalid Request")}

  defp handle({:ok, batch}, _ctx) when is_list(batch) and length(batch) > @max_batch,
    do: {:error_reply, rpc_error(nil, -32_600, "Batch too large")}

  defp handle({:ok, batch}, ctx) when is_list(batch) do
    case batch |> Enum.map(&message(&1, ctx)) |> Enum.reject(&(&1 == :accepted)) do
      [] -> :accepted
      replies -> {:reply, replies}
    end
  end

  defp handle({:ok, message}, ctx) do
    case message(message, ctx) do
      :accepted -> :accepted
      reply -> {:reply, reply}
    end
  end

  defp respond(:accepted, conn), do: send_resp(conn, 202, "")
  defp respond({:reply, body}, conn), do: json(conn, 200, body)
  defp respond({:error_reply, body}, conn), do: json(conn, 400, body)

  defp message(%{"jsonrpc" => "2.0", "method" => method} = msg, ctx) when is_binary(method) do
    if Map.has_key?(msg, "id") do
      if valid_id?(msg["id"]),
        do: request(method, msg["id"], params(msg), ctx),
        else: rpc_error(nil, -32_600, "Invalid Request")
    else
      # A notification gets no response, whatever its method.
      :accepted
    end
  end

  defp message(msg, _ctx) do
    id = if is_map(msg) and valid_id?(msg["id"]), do: msg["id"]
    rpc_error(id, -32_600, "Invalid Request")
  end

  defp valid_id?(id), do: is_binary(id) or is_integer(id) or is_nil(id)

  defp params(%{"params" => params}) when is_map(params), do: params
  defp params(_msg), do: %{}

  defp request("initialize", id, params, _ctx) do
    version =
      if params["protocolVersion"] in @supported_versions,
        do: params["protocolVersion"],
        else: @protocol_version

    result(id, %{
      "protocolVersion" => version,
      "capabilities" => %{"tools" => %{"listChanged" => false}},
      "serverInfo" => %{"name" => "comma-for-teams", "version" => "1.0"},
      "instructions" =>
        "Comma for Teams administration. Start with cft_session_info for the organizations " <>
          "this session may use. Every tool acts with your live organization role."
    })
  end

  defp request("ping", id, _params, _ctx), do: result(id, %{})

  # A notification sent with an id is answered with an empty result.
  defp request("notifications/" <> _name, id, _params, _ctx), do: result(id, %{})

  defp request("tools/list", id, _params, _ctx), do: result(id, %{"tools" => Tools.list()})

  defp request("tools/call", id, params, ctx) do
    name = params["name"]
    args = Map.get(params, "arguments") || %{}

    case is_map(args) && Tools.request(name, args) do
      false ->
        rpc_error(id, -32_602, "Invalid params: arguments must be an object")

      {:error, :unknown_tool} ->
        rpc_error(id, -32_602, "Unknown tool: #{inspect(name)}")

      {:error, {:invalid_params, message}} ->
        rpc_error(id, -32_602, "Invalid params: " <> message)

      {:ok, request} ->
        result(id, call_tool(request, ctx))
    end
  end

  defp request(_method, id, _params, _ctx), do: rpc_error(id, -32_601, "Method not found")

  defp call_tool(%{method: method, target: target, body: body}, %{conn: conn, identity: identity}) do
    headers =
      [
        {"authorization", "Bearer " <> identity.token},
        {"accept", "application/json"}
      ] ++ Enum.map(get_req_header(conn, "accept-language"), &{"accept-language", &1})

    conn
    |> InternalDispatch.dispatch(method, target, headers, body)
    |> tool_result()
  end

  defp tool_result(%{body: body}) when byte_size(body) > @max_result_bytes do
    error_result(%{
      "status" => 502,
      "code" => "response_too_large",
      "message" => "The response is too large for MCP. Narrow the request.",
      "details" => %{}
    })
  end

  defp tool_result(%{status: status, body: body}) when status in 200..299 do
    data =
      case Jason.decode(body) do
        {:ok, %{"ok" => true, "data" => data}} -> data
        {:ok, decoded} -> decoded
        {:error, _} -> body
      end

    %{"content" => [%{"type" => "text", "text" => encode(data)}], "isError" => false}
  end

  defp tool_result(%{status: status, body: body}) do
    error =
      case Jason.decode(body) do
        {:ok, %{"error" => %{} = error}} -> error
        {:ok, %{"error" => code}} when is_binary(code) -> %{"code" => code}
        _other -> %{}
      end

    error_result(%{
      "status" => status,
      "code" => error["code"] || default_code(status),
      "message" => error["message"] || reason_phrase(status),
      "details" => error["details"] || %{}
    })
  end

  defp error_result(payload),
    do: %{"content" => [%{"type" => "text", "text" => encode(payload)}], "isError" => true}

  defp reason_phrase(status) do
    Plug.Conn.Status.reason_phrase(status)
  rescue
    ArgumentError -> "Request failed"
  end

  defp default_code(404), do: "not_found"
  defp default_code(status) when status >= 500, do: "internal_error"
  defp default_code(_status), do: "request_failed"

  defp encode(text) when is_binary(text), do: text
  defp encode(data), do: Jason.encode!(data)

  defp result(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  defp rpc_error(id, code, message),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
