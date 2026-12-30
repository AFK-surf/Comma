defmodule CommaWeb.PageLocale do
  @moduledoc false

  def resolve(conn) do
    {_conn, token} = CommaWeb.SessionCookie.fetch(conn)

    user =
      with true <- is_binary(token),
           {:ok, user, _session} <- resolve_session(token) do
        user
      else
        _ -> nil
      end

    Comma.Locale.resolve(user, conn)
  end

  # A session lookup failure must not prevent a return or error page from rendering.
  defp resolve_session(token) do
    Comma.Accounts.resolve_session(token)
  rescue
    _ -> nil
  end

  def environment("Development", true), do: "开发环境"
  def environment("Staging", true), do: "预发布环境"
  def environment("Production", true), do: "生产环境"
  def environment(label, _), do: label
end
