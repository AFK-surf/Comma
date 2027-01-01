defmodule BridgeForTeamsWeb.OfacGeo do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  @blocked_countries ~w(CU IR KP SY RU BY)
  @blocked_ua_regions ~w(09 14 40 43)
  @message "This service is not available in your region due to U.S. sanctions and export control restrictions."

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{private: %{ofac_geo: format}} = conn, _opts), do: enforce(conn, format)
  def call(conn, _opts), do: conn

  def enforce(conn, format) do
    if blocked?(conn) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> respond(format)
      |> halt()
    else
      conn
    end
  end

  defp blocked?(conn) do
    country = conn |> header("cf-ipcountry") |> String.trim() |> String.upcase(:ascii)

    case country do
      "UA" ->
        region = conn |> header("cf-region-code") |> String.trim() |> String.upcase(:ascii)
        region in @blocked_ua_regions

      country ->
        country in @blocked_countries
    end
  end

  defp header(conn, name), do: List.first(get_req_header(conn, name), "")

  defp respond(conn, :json) do
    BridgeForTeamsWeb.ProjectAPIResponse.send_error(
      conn,
      451,
      "region_unavailable",
      @message,
      %{}
    )
  end

  defp respond(conn, :html) do
    conn
    |> Phoenix.Controller.put_secure_browser_headers()
    |> put_resp_content_type("text/html")
    |> send_resp(451, """
    <!doctype html>
    <html lang="en">
    <meta charset="utf-8">
    <title>Unavailable For Legal Reasons</title>
    <h1>Unavailable For Legal Reasons</h1>
    <p>#{@message}</p>
    </html>
    """)
  end
end
