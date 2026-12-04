defmodule BridgeForTeamsWeb.MCP.InternalDispatch do
  @moduledoc """
  Sends one request through `BridgeForTeamsWeb.DashboardRouter` in the calling
  process and returns its response. The MCP tools use it so that every call
  takes the same route matching, path decoding, pipelines (`:dashboard_api_session`,
  `:dashboard_api_browser_only`, `:dashboard_api_cli_org_grant`), and
  controller authorization as an HTTP request to the dashboard API.

  The request is built like a server adapter builds one
  (`Plug.Conn.Adapter.conn/5`, so `path_info` and `query_string` split the same
  way) and its body is parsed with the endpoint's own `Plug.Parsers` options.
  This module is the `Plug.Conn.Adapter` for that request: it keeps the
  response in memory and has no socket.
  """

  @behaviour Plug.Conn.Adapter

  alias BridgeForTeamsWeb.{DashboardEndpoint, DashboardRouter}

  require Logger

  @type response :: %{status: pos_integer(), headers: [{String.t(), String.t()}], body: binary()}

  @doc """
  Dispatches `method` `target` (a path with an optional `?query`) with the
  request headers `headers` and the JSON body `body` (`nil` for none).
  `origin` is the MCP request's conn: the dispatched request keeps its host,
  scheme, port and peer.

  An exception from the router or a controller becomes the status that
  `Plug.Exception.status/1` gives it, with an empty body.
  """
  @spec dispatch(Plug.Conn.t(), String.t(), String.t(), [{String.t(), String.t()}], map() | nil) ::
          response()
  def dispatch(%Plug.Conn{} = origin, method, target, headers, body) do
    %URI{path: path, query: query} = URI.parse(target)
    encoded = if is_nil(body), do: "", else: Jason.encode!(body)

    headers =
      if is_nil(body), do: headers, else: [{"content-type", "application/json"} | headers]

    uri = %URI{
      scheme: Atom.to_string(origin.scheme),
      host: origin.host,
      port: origin.port,
      path: path,
      query: query
    }

    state = %{
      body: encoded,
      peer: peer_data(origin),
      status: nil,
      headers: [],
      resp: []
    }

    conn = Plug.Conn.Adapter.conn({__MODULE__, state}, method, uri, origin.remote_ip, headers)

    try do
      conn
      |> Plug.Parsers.call(DashboardEndpoint.parsers_opts())
      |> DashboardRouter.call(DashboardRouter.init([]))
      |> response()
    rescue
      exception ->
        {exception, stacktrace} = unwrap(exception, __STACKTRACE__)
        status = Plug.Exception.status(exception)

        if status >= 500,
          do:
            Logger.error(
              "MCP internal dispatch raised: " <>
                Exception.format(:error, exception, stacktrace)
            )

        %{status: status, headers: [], body: ""}
    end
  end

  # The router wraps a controller's exception with the conn: log the inner one
  # and its own stack, never the conn (it holds the Authorization header).
  defp unwrap(%Plug.Conn.WrapperError{reason: reason, stack: stack}, _stacktrace)
       when is_exception(reason),
       do: {reason, stack}

  defp unwrap(exception, stacktrace), do: {exception, stacktrace}

  defp response(%Plug.Conn{state: :chunked, adapter: {__MODULE__, state}} = conn) do
    %{status: conn.status, headers: conn.resp_headers, body: chunks(state)}
  end

  defp response(%Plug.Conn{state: state, adapter: {__MODULE__, payload}} = conn)
       when state in [:sent, :file] do
    %{status: conn.status, headers: conn.resp_headers, body: chunks(payload)}
  end

  # A plug that returns without a response is answered as Plug.Cowboy and
  # Bandit do: as a server error.
  defp response(%Plug.Conn{}), do: %{status: 500, headers: [], body: ""}

  defp chunks(%{resp: resp}), do: resp |> Enum.reverse() |> IO.iodata_to_binary()

  defp peer_data(origin) do
    Plug.Conn.get_peer_data(origin)
  rescue
    _ -> %{address: origin.remote_ip, port: 0, ssl_cert: nil}
  end

  # ── Plug.Conn.Adapter ───────────────────────────────────────────────────

  @impl true
  def send_resp(state, status, headers, body) do
    {:ok, nil, %{state | status: status, headers: headers, resp: [body]}}
  end

  @impl true
  def send_file(state, status, headers, path, offset, length) do
    data =
      case length do
        :all -> path |> File.read!() |> binary_part_from(offset)
        length -> path |> File.read!() |> binary_part(offset, length)
      end

    {:ok, nil, %{state | status: status, headers: headers, resp: [data]}}
  end

  @impl true
  def send_chunked(state, status, headers) do
    {:ok, nil, %{state | status: status, headers: headers, resp: []}}
  end

  @impl true
  def chunk(state, body), do: {:ok, nil, %{state | resp: [body | state.resp]}}

  @impl true
  def read_req_body(%{body: body} = state, _opts), do: {:ok, body, %{state | body: ""}}

  @impl true
  def inform(_state, _status, _headers), do: {:error, :not_supported}

  @impl true
  def upgrade(_state, _protocol, _opts), do: {:error, :not_supported}

  @impl true
  def push(_state, _path, _headers), do: {:error, :not_supported}

  @impl true
  def get_peer_data(%{peer: peer}), do: peer

  @impl true
  def get_sock_data(_state), do: %{address: {127, 0, 0, 1}, port: 0}

  @impl true
  def get_ssl_data(_state), do: nil

  @impl true
  def get_http_protocol(_state), do: :"HTTP/1.1"

  defp binary_part_from(data, offset), do: binary_part(data, offset, byte_size(data) - offset)
end
