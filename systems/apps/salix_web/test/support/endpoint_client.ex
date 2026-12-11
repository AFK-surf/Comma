defmodule SalixWeb.TestSupport.EndpointClient do
  @moduledoc false

  require SystemsRuntime.Proc

  @endpoint_opts SalixWeb.Endpoint.init([])
  @supported_opts [
    :headers,
    :json,
    :form,
    :body,
    :params,
    :decode_body,
    :retry,
    :receive_timeout,
    :redirect
  ]

  def request!(method, path, opts \\ []) when is_binary(path) and is_list(opts) do
    validate_opts!(opts)

    full_path = append_query_params(path, Keyword.get(opts, :params))
    headers = merge_headers(opts)

    {raw_body, headers} =
      cond do
        Keyword.has_key?(opts, :json) ->
          encoded = Jason.encode!(Keyword.fetch!(opts, :json))
          {encoded, ensure_header(headers, "content-type", "application/json")}

        Keyword.has_key?(opts, :form) ->
          encoded = URI.encode_query(Keyword.fetch!(opts, :form))
          {encoded, ensure_header(headers, "content-type", "application/x-www-form-urlencoded")}

        Keyword.has_key?(opts, :body) ->
          raw =
            case Keyword.fetch!(opts, :body) do
              nil -> ""
              body -> IO.iodata_to_binary(body)
            end

          {raw, headers}

        true ->
          {"", headers}
      end

    {host, port} = request_authority(headers)

    conn =
      %{
        Plug.Test.conn(method, full_path, raw_body)
        | host: host,
          port: port,
          req_headers: headers
      }
      |> SalixWeb.Endpoint.call(@endpoint_opts)

    drain_plug_test_messages(conn)

    to_req_response(conn, Keyword.get(opts, :decode_body, true))
  end

  defp drain_plug_test_messages(%Plug.Conn{
         state: state,
         adapter: {Plug.Adapters.Test.Conn, %{ref: ref}}
       })
       when state in [:sent, :file] do
    SystemsRuntime.Proc.receive do
      {:plug_conn, :sent} -> :ok
    end

    SystemsRuntime.Proc.receive do
      {^ref, _response} -> :ok
    end
  end

  defp drain_plug_test_messages(%Plug.Conn{state: :chunked}) do
    SystemsRuntime.Proc.receive do
      {:plug_conn, :sent} -> :ok
    end
  end

  defp drain_plug_test_messages(_conn), do: :ok

  defp validate_opts!(opts) do
    unknown =
      opts
      |> Keyword.keys()
      |> Enum.uniq()
      |> Enum.reject(&(&1 in @supported_opts))

    if unknown != [] do
      raise ArgumentError, "unsupported EndpointClient options: #{inspect(unknown)}"
    end

    body_keys = Enum.filter([:json, :form, :body], &Keyword.has_key?(opts, &1))

    if length(body_keys) > 1 do
      raise ArgumentError, "EndpointClient accepts at most one of :json, :form, :body"
    end

    if Keyword.get(opts, :redirect, false) != false do
      raise ArgumentError,
            "EndpointClient does not follow redirects; pass redirect: false or use Bandit"
    end
  end

  defp request_authority(headers) do
    case List.keyfind(headers, "host", 0) do
      {"host", value} ->
        case URI.parse("http://" <> String.trim(value)) do
          %URI{host: host, port: port} when is_binary(host) and host != "" ->
            host = if String.contains?(host, ":"), do: "[#{host}]", else: host
            {host, port || 80}

          _ ->
            {"127.0.0.1", 80}
        end

      nil ->
        {"127.0.0.1", 80}
    end
  end

  defp append_query_params(path, nil), do: path
  defp append_query_params(path, []), do: path
  defp append_query_params(path, params) when params == %{}, do: path

  defp append_query_params(path, params) do
    separator = if String.contains?(path, "?"), do: "&", else: "?"
    path <> separator <> URI.encode_query(params)
  end

  defp merge_headers(opts) do
    opts
    |> Keyword.get_values(:headers)
    |> Enum.reduce([], fn header_group, acc ->
      normalized = normalize_headers(header_group)
      keys = MapSet.new(normalized, &elem(&1, 0))
      Enum.reject(acc, fn {k, _} -> MapSet.member?(keys, k) end) ++ normalized
    end)
  end

  defp normalize_headers(headers) do
    Enum.map(headers, fn {k, v} -> {String.downcase(to_string(k)), to_string(v)} end)
  end

  defp ensure_header(headers, key, value) do
    if Enum.any?(headers, fn {k, _} -> k == key end) do
      headers
    else
      headers ++ [{key, value}]
    end
  end

  defp to_req_response(conn, decode_body) do
    resp_headers =
      Enum.reduce(conn.resp_headers, %{}, fn {k, v}, acc ->
        Map.update(acc, String.downcase(k), [v], &(&1 ++ [v]))
      end)

    raw_body =
      case conn.resp_body do
        nil -> ""
        body -> IO.iodata_to_binary(body)
      end

    content_type =
      resp_headers
      |> Map.get("content-type", [])
      |> List.first("")
      |> String.downcase()

    json? =
      String.contains?(content_type, "application/json") or
        String.contains?(content_type, "+json")

    body =
      if decode_body and json? and raw_body != "" do
        case Jason.decode(raw_body) do
          {:ok, decoded} -> decoded
          {:error, _} -> raw_body
        end
      else
        raw_body
      end

    %Req.Response{status: conn.status, headers: resp_headers, body: body}
  end
end
