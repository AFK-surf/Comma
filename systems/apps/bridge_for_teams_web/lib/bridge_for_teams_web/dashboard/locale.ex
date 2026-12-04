defmodule BridgeForTeamsWeb.Dashboard.Locale do
  @moduledoc """
  Resolves the request locale for the dashboard and applies it to the request
  process.

  Precedence:

    * **Signed-in users:** `?locale=` override → personal `preferred_locale` →
      the org default (`organizations.default_locale`, resolved from the URL's
      org slug, else the user's first org) → `Accept-Language` → default.
    * **Anonymous users** (login/signup): `?locale=` → session `"locale"` (set by
      the switcher) → `Accept-Language` → default.

  The resolved locale is assigned as `@locale` (read by the server-rendered
  pages and injected into the React app by `SPAController`) and written back to
  the session. For signed-in users the session is output-only (not an input),
  so a changed personal/org preference takes effect immediately rather than
  being shadowed by a stale session value.

  Runs after the user is resolved. A request without a fetched session (a BFT
  CLI Bearer request on the dashboard API) resolves the locale the same way but
  neither reads nor writes the session, so it sets no cookie.
  """
  import Plug.Conn

  alias BridgeForTeams.Orgs
  alias BridgeForTeamsWeb.I18n

  @session_key "locale"

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    locale = resolve(conn, conn.assigns[:current_user])

    Gettext.put_locale(locale)

    conn
    |> maybe_put_locale_session(locale)
    |> assign(:locale, locale)
  end

  # Only write the session when the locale is non-default or the session already
  # carries one, avoiding a gratuitous cookie on plain default-locale requests
  # (e.g. the /dev/login bypass, which must mint no cookie).
  defp maybe_put_locale_session(conn, locale) do
    if session_fetched?(conn), do: put_locale_session(conn, locale), else: conn
  end

  defp put_locale_session(conn, locale) do
    current = get_session(conn, @session_key)

    if locale == current or (is_nil(current) and locale == I18n.default_locale()) do
      conn
    else
      put_session(conn, @session_key, locale)
    end
  end

  defp resolve(conn, nil) do
    I18n.resolve(conn.params["locale"], [
      session_locale(conn),
      I18n.negotiate(get_req_header(conn, "accept-language"))
    ])
  end

  defp resolve(conn, user) do
    I18n.resolve(conn.params["locale"], [
      user.preferred_locale,
      org_default_locale(conn, user),
      I18n.negotiate(get_req_header(conn, "accept-language"))
    ])
  end

  # The org default for the org in the URL (`/orgs/:slug/...`) when present,
  # otherwise the default of the user's first org.
  defp org_default_locale(conn, user) do
    with slug when is_binary(slug) <- org_slug(conn),
         {:ok, %{default_locale: locale}} when is_binary(locale) <- Orgs.get_org_by_slug(slug) do
      locale
    else
      _ -> Orgs.default_locale_for_user(user.id)
    end
  end

  # Pages carry the org as the first path segment (`/orgs/:org/...`); the
  # dashboard JSON API nests it (`/dashboard/api/v1/orgs/:org/...`) but routes
  # it to the same `:org` path parameter.
  defp org_slug(conn) do
    case conn.path_params do
      %{"org" => slug} ->
        slug

      _ ->
        case conn.path_info do
          ["orgs", slug | _] -> slug
          _ -> nil
        end
    end
  end

  defp session_locale(conn) do
    if session_fetched?(conn), do: get_session(conn, @session_key)
  end

  defp session_fetched?(conn), do: Map.has_key?(conn.private, :plug_session)

  @doc "The session key under which the resolved locale is stored."
  def session_key, do: @session_key
end
