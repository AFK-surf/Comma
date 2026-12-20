defmodule CommaWeb.OAuthConnectBinding do
  @moduledoc """
  Binds an integration's OAuth connect attempt to the browser that started
  it, or to a signed-in session of the person who started it.

  The connect callbacks (`/v1/comma/integrations/*/connect/callback`) are
  public routes — the provider redirects the browser to them — so the OAuth
  state alone must never complete an authorization: whoever follows an
  authorization URL someone else started would bind their provider identity
  (and, for Linear, their organization's app installation) to the starter's
  Workspace. `put_cookie/3` plants a short-lived HMAC of the state with the
  start's response; `authorizes?/3` accepts the callback only when the same
  browser presents that cookie, or when it carries a Comma session for the
  attempt's owner (a Router may start a connect from a chat the owner reads,
  in a browser that never made the start request).
  """

  import Plug.Conn
  require Logger

  @max_age_seconds 15 * 60
  @purpose "oauth-connect-binding-v1"

  @spec cookie_name(String.t()) :: String.t()
  def cookie_name(provider) when is_binary(provider), do: "_comma_#{provider}_connect"

  @doc "The `state` query parameter of an authorization URL, or nil."
  def state_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %{query: query} when is_binary(query) ->
        case URI.query_decoder(query) |> Enum.find(:none, fn {key, _} -> key == "state" end) do
          {_, value} when is_binary(value) -> value
          :none -> nil
        end

      _ ->
        nil
    end
  end

  def state_from_url(_), do: nil

  @doc """
  Plants the binding cookie for a start's response: only the browser that
  made the request holds it.
  """
  def put_cookie(conn, provider, state) when is_binary(state) and state != "" do
    case binding_value(provider, state) do
      {:ok, value} ->
        put_resp_cookie(conn, cookie_name(provider), value,
          max_age: @max_age_seconds,
          path: "/",
          http_only: true,
          same_site: "Lax",
          secure: secure?()
        )

      :error ->
        # Without a signing secret nothing can be bound; the callback's
        # owner-session check still applies.
        conn
    end
  end

  def put_cookie(conn, _provider, _state), do: conn

  @doc """
  Whether the completing browser is the one that started the attempt: it
  presents the start's binding cookie, or a Comma session of the attempt's
  owner. `owner_user_id` comes from the attempt's peek, not the request.
  """
  def authorizes?(conn, provider, state, owner_user_id)
      when is_binary(state) and state != "" do
    conn = fetch_cookies(conn)
    presented = conn.cookies[cookie_name(provider)]

    cookie_ok? =
      case binding_value(provider, state) do
        {:ok, expected} ->
          is_binary(presented) and Plug.Crypto.secure_compare(presented, expected)

        :error ->
          false
      end

    owner_ok? =
      with owner_user_id when is_binary(owner_user_id) <- normalize(owner_user_id),
           {_conn, token} <- CommaWeb.SessionCookie.fetch(conn),
           token when is_binary(token) <- normalize(token),
           {:ok, user, _session} <- Comma.Accounts.resolve_session(token) do
        user["id"] == owner_user_id
      else
        _ -> false
      end

    if cookie_ok? or owner_ok? do
      true
    else
      Logger.warning("Integration connect callback refused: not the browser that started it",
        provider: provider
      )

      false
    end
  end

  def authorizes?(_conn, _provider, _state, _owner_user_id), do: false

  defp key(secret), do: :crypto.mac(:hmac, :sha256, secret, @purpose)

  defp secure? do
    SystemsRuntime.get_env(:comma_web, :session_cookie, [])[:secure] != false
  end

  # The cookie value for `state`: the same value `put_cookie/3` plants, and
  # what `authorizes?/4` compares against. Public so a caller (a test walking
  # the same-browser flow) can present the binding a start planted.
  @spec binding_value(String.t(), String.t()) :: {:ok, String.t()} | :error
  def binding_value(provider, state) do
    case SystemsRuntime.get_env(:comma_core, :auth, [])[:secret] do
      secret when is_binary(secret) and secret != "" ->
        {:ok,
         :crypto.mac(:hmac, :sha256, key(secret), provider <> "|" <> state)
         |> Base.url_encode64(padding: false)}

      _ ->
        :error
    end
  end

  defp normalize(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize(_), do: nil
end
