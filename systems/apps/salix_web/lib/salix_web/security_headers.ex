defmodule SalixWeb.SecurityHeaders do
  @moduledoc false
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    conn
    |> put_default("x-frame-options", "DENY")
    |> register_before_send(&finalize_headers/1)
  end

  defp finalize_headers(conn) do
    conn =
      conn
      |> put_default("x-content-type-options", "nosniff")
      |> put_default("referrer-policy", "no-referrer")
      |> put_default(
        "permissions-policy",
        "camera=(), microphone=(), geolocation=(), payment=(), usb=()"
      )

    if attachment?(conn) do
      if get_resp_header(conn, "x-frame-options") == ["DENY"],
        do: delete_resp_header(conn, "x-frame-options"),
        else: conn
    else
      put_default(conn, "content-security-policy", "frame-ancestors 'none'")
    end
  end

  defp attachment?(conn) do
    Enum.any?(get_resp_header(conn, "content-disposition"), fn disposition ->
      [type | _] = String.split(disposition, ";", parts: 2)
      String.downcase(String.trim(type)) == "attachment"
    end)
  end

  defp put_default(conn, name, value) do
    if get_resp_header(conn, name) == [], do: put_resp_header(conn, name, value), else: conn
  end
end
