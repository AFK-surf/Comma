defmodule SalixWeb.CORS do
  @moduledoc false
  import Plug.Conn

  @allowed_headers "authorization,content-type"
  @allowed_methods "GET,POST,PATCH,PUT,DELETE,OPTIONS"

  def init(opts), do: opts

  def call(conn, _opts) do
    {origin, disallowed?} = request_origin(conn)

    conn =
      conn
      |> register_before_send(&vary_on_origin/1)
      |> put_allowed_headers(origin)

    if conn.method == "OPTIONS" and String.starts_with?(conn.request_path, "/v1/") do
      if disallowed? do
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(403, Jason.encode!(%{error: :origin_not_allowed}))
        |> halt()
      else
        conn
        |> send_resp(204, "")
        |> halt()
      end
    else
      conn
    end
  end

  defp request_origin(conn) do
    case get_req_header(conn, "origin") do
      [] ->
        {nil, false}

      [origin] ->
        allowed_origins = SystemsRuntime.get_env(:salix_web, :allowed_origins, [])
        if origin in allowed_origins, do: {origin, false}, else: {nil, true}

      _multiple ->
        {nil, true}
    end
  end

  defp vary_on_origin(conn) do
    fields =
      conn
      |> get_resp_header("vary")
      |> Enum.flat_map(&String.split(&1, ","))
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    vary = Enum.uniq_by(fields ++ ["origin"], &String.downcase/1)
    put_resp_header(conn, "vary", Enum.join(vary, ", "))
  end

  defp put_allowed_headers(conn, nil), do: conn

  defp put_allowed_headers(conn, origin) do
    conn
    |> put_resp_header("access-control-allow-origin", origin)
    |> put_resp_header("access-control-allow-methods", @allowed_methods)
    |> put_resp_header("access-control-allow-headers", @allowed_headers)
    |> put_resp_header("access-control-max-age", "600")
  end
end
