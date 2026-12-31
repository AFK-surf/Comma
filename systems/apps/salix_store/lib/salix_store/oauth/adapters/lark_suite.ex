defmodule SalixStore.OAuth.Adapters.LarkSuite do
  @moduledoc """
  Shared OAuth 2.0 (PKCE + refresh) implementation for Feishu (`open.feishu.cn`)
  and Lark (`open.larksuite.com`).

  Regional adapters (`SalixStore.OAuth.Adapters.Feishu` and
  `SalixStore.OAuth.Adapters.Lark`) supply only their region configuration and
  delegate all OAuth, scope-gating, and credential-host logic here.
  """

  alias SalixStore.OAuth.Adapter
  alias SalixStore.OAuth.LarkSuite.ScopeCatalog

  @doc "Per-request limits for Feishu and Lark registration and credential checks."
  def auth_timeouts(receive_ms \\ 5_000),
    do: [connect_options: [timeout: 2_000], pool_timeout: 1_000, receive_timeout: receive_ms]

  @type region :: %{
          provider: String.t(),
          default_env_var: String.t(),
          authorize_url: String.t(),
          api_base: String.t(),
          api_host: String.t()
        }

  @doc "Frozen default user scopes (excludes `im:message` for backward safety)."
  @spec default_scopes() :: [String.t()]
  def default_scopes, do: ScopeCatalog.baseline_user_scopes()

  @doc "Desired default user scopes when live app-scope negotiation is active."
  @spec desired_default_scopes() :: [String.t()]
  def desired_default_scopes, do: ScopeCatalog.desired_default_user_scopes()

  @doc "On-demand user scope groups."
  @spec on_demand_scopes() :: %{String.t() => [String.t()]}
  def on_demand_scopes, do: ScopeCatalog.on_demand_scopes()

  @doc "Build the regional authorize URL after enforcing the user-scope allowlist."
  @spec authorization_url(region(), Adapter.app(), map()) :: {:ok, String.t()} | {:error, term()}
  def authorization_url(region, app, req) do
    if Enum.any?(
         [app["client_id"], req["redirect_uri"], req["code_challenge"]],
         &Adapter.blank?/1
       ) do
      {:error,
       "#{region.provider} oauth: client_id, redirect_uri, and PKCE challenge are required"}
    else
      with {:ok, scopes} <- requested_scopes(region, req["scopes"], req["exact_scopes"] == true) do
        query =
          Adapter.encode_query([
            {"client_id", app["client_id"]},
            {"redirect_uri", req["redirect_uri"]},
            {"state", req["state"] || ""},
            {"scope", Enum.join(scopes, " ")},
            {"code_challenge", req["code_challenge"]},
            {"code_challenge_method", "S256"}
          ])

        {:ok, endpoint(region, "authorize_url", region.authorize_url) <> "?" <> query}
      end
    end
  end

  defp requested_scopes(_region, scopes, _exact?) when scopes in [nil, []],
    do: {:ok, ScopeCatalog.baseline_user_scopes()}

  defp requested_scopes(region, scopes, exact?) when is_list(scopes) do
    case ScopeCatalog.normalize_user_scopes(scopes) do
      {:ok, normalized} ->
        final =
          cond do
            exact? ->
              Enum.uniq(normalized ++ ["offline_access"])

            Enum.all?(normalized, &(&1 in ScopeCatalog.additive_on_demand_scope_names())) ->
              Enum.uniq(ScopeCatalog.baseline_user_scopes() ++ normalized)

            true ->
              Enum.uniq(normalized ++ ["offline_access"])
          end

        {:ok, final}

      {:error, {:invalid_user_scopes, details}} ->
        {:error, "#{region.provider} oauth: " <> ScopeCatalog.format_invalid_user_scopes(details)}
    end
  end

  defp requested_scopes(region, _scopes, _exact?),
    do: {:error, "#{region.provider} oauth: scopes must be a list of strings"}

  @doc "Exchange an authorization code with PKCE verifier and load account metadata."
  @spec exchange_code(region(), Adapter.app(), map(), String.t()) ::
          {:ok, %{required(String.t()) => map()}} | {:error, term()}
  def exchange_code(region, app, ctx, code) do
    if Adapter.blank?(ctx["code_verifier"]) do
      {:error, "#{region.provider} oauth: PKCE verifier is required"}
    else
      with {:ok, parsed} <-
             token_request(region, app, %{
               "grant_type" => "authorization_code",
               "code" => code,
               "redirect_uri" => ctx["redirect_uri"],
               "code_verifier" => ctx["code_verifier"]
             }),
           {:ok, account} <- account(region, parsed["access_token"]) do
        {:ok, %{"tokens" => tokens(parsed), "account" => account}}
      end
    end
  end

  @doc "Refresh a user access token using the stored refresh token."
  @spec refresh(region(), Adapter.app(), Adapter.conn()) ::
          {:ok, Adapter.tokens()} | {:error, :reauthorization_required} | {:error, term()}
  def refresh(region, app, conn) do
    if Adapter.blank?(conn["refresh_token"]) do
      {:error, :reauthorization_required}
    else
      with {:ok, parsed} <-
             token_request(region, app, %{
               "grant_type" => "refresh_token",
               "refresh_token" => conn["refresh_token"]
             }) do
        refreshed = tokens(parsed)

        {:ok,
         refreshed
         |> Map.put("refresh_token", parsed["refresh_token"] || conn["refresh_token"])
         |> Map.put(
           "refresh_expires_at",
           refreshed["refresh_expires_at"] || conn["refresh_expires_at"]
         )
         |> Map.put(
           "scopes",
           if(Adapter.blank?(parsed["scope"]),
             do: conn["scopes"] || [],
             else: refreshed["scopes"]
           )
         )}
      end
    end
  end

  @doc "Feishu/Lark have no OAuth token revocation endpoint."
  @spec revoke(Adapter.app(), Adapter.conn()) :: {:error, :revocation_not_supported}
  def revoke(_app, _conn), do: {:error, :revocation_not_supported}

  @doc "Validate credential value name."
  @spec validate_credential_value(region(), String.t(), [String.t()]) :: :ok | {:error, term()}
  def validate_credential_value(region, value, scopes),
    do: Adapter.validate_access_token(value, scopes, "#{region.provider} oauth")

  @doc "Resolve credential value from a stored connection."
  @spec resolve_credential_value(region(), Adapter.conn(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def resolve_credential_value(region, conn, value),
    do: Adapter.resolve_access_token(conn, value, "#{region.provider} oauth")

  @doc """
  True only when `host` matches this region's official open-platform API host
  (or an explicit `:oauth_endpoint_overrides` `api_host` / `api_url` host in
  tests). Prevents `web.http_request` from sending Feishu/Lark tokens to
  arbitrary third-party hosts.
  """
  @spec credential_host_allowed?(region(), String.t()) :: boolean()
  def credential_host_allowed?(region, host) when is_binary(host) do
    normalized = host |> String.trim() |> String.downcase()

    if normalized == "" do
      false
    else
      allowed = allowed_hosts(region)
      normalized in allowed
    end
  end

  def credential_host_allowed?(_region, _host), do: false

  @impl_refused_codes ["99991665", "99991668"]
  @impl_expired_codes ["99991677"]

  @doc """
  True when Feishu/Lark's own API host explicitly refuses the user access token
  as invalid/revoked (`99991665` / `99991668`), requiring reauthorization.
  Expired tokens (`99991677`) are refreshable and handled by `token_expired?/4`.
  """
  @spec token_refused?(region(), String.t(), integer(), term()) :: boolean()
  def token_refused?(region, host, _status, %{"code" => code}) do
    credential_host_allowed?(region, host) and to_string(code) in @impl_refused_codes
  end

  def token_refused?(_region, _host, _status, _body), do: false

  @doc """
  True when Feishu/Lark's own API host reports the user access token as expired
  (`99991677`), which should force a refresh when a refresh token is present.
  """
  @spec token_expired?(region(), String.t(), integer(), term()) :: boolean()
  def token_expired?(region, host, _status, %{"code" => code}) do
    credential_host_allowed?(region, host) and to_string(code) in @impl_expired_codes
  end

  def token_expired?(_region, _host, _status, _body), do: false

  defp allowed_hosts(region) do
    override_host =
      case Adapter.endpoint(region.provider, "api_host", nil) do
        h when is_binary(h) and h != "" -> [String.downcase(String.trim(h))]
        _ -> []
      end

    override_api_url_host =
      case Adapter.endpoint(region.provider, "api_url", nil) do
        url when is_binary(url) and url != "" ->
          case URI.parse(url) do
            %URI{host: h} when is_binary(h) and h != "" -> [String.downcase(String.trim(h))]
            _ -> []
          end

        _ ->
          []
      end

    Enum.uniq([String.downcase(region.api_host) | override_host ++ override_api_url_host])
  end

  defp token_request(region, app, body) do
    if Adapter.blank?(app["client_id"]) or Adapter.blank?(app["client_secret"]) do
      {:error, "#{region.provider} oauth: client credentials are required"}
    else
      body =
        Map.merge(body, %{
          "client_id" => app["client_id"],
          "client_secret" => app["client_secret"]
        })

      with {:ok, parsed} <-
             request(
               region,
               :post,
               endpoint(region, "token_url", api(region, "/authen/v2/oauth/token")),
               json: body
             ) do
        if Adapter.blank?(parsed["access_token"]),
          do: {:error, "#{region.provider} oauth: token response missing access_token"},
          else: {:ok, parsed}
      end
    end
  end

  defp account(region, access_token) do
    case request(
           region,
           :get,
           endpoint(region, "api_url", api(region, "/authen/v1/user_info")),
           auth: {:bearer, access_token}
         ) do
      {:ok, %{"data" => %{"open_id" => open_id} = user}}
      when is_binary(open_id) and open_id != "" ->
        {:ok,
         %{
           "provider_account_id" => open_id,
           "provider_account_name" => user["name"] || user["en_name"] || open_id,
           "metadata" => %{
             "open_id" => open_id,
             "union_id" => user["union_id"],
             "name" => user["name"],
             "email" => user["enterprise_email"] || user["email"],
             "tenant_key" => user["tenant_key"]
           }
         }}

      {:error, _} = error ->
        error

      _ ->
        {:error, "#{region.provider} oauth: user info response missing open_id"}
    end
  end

  defp tokens(parsed),
    do: %{
      "access_token" => parsed["access_token"],
      "refresh_token" => parsed["refresh_token"],
      "token_type" => parsed["token_type"] || "Bearer",
      "scopes" => Adapter.split_scopes(parsed["scope"], ~r/\s+/),
      "expires_at" => Adapter.expires_at_ms(parsed["expires_in"]),
      "refresh_expires_at" => Adapter.expires_at_ms(parsed["refresh_token_expires_in"])
    }

  # Feishu/Lark answer with `code` 0 on success. A refused grant (an expired,
  # revoked or used code or refresh token) is `invalid_grant`. Provider bodies
  # and transport exceptions can contain credentials; return only safe
  # classifications.
  defp request(region, method, url, opts) do
    case Req.request(
           [
             method: method,
             url: url,
             retry: false,
             redirect: false,
             headers: [{"accept", "application/json"}]
           ] ++ auth_timeouts() ++ opts
         ) do
      {:ok, %{status: status, body: %{"code" => 0} = body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %{body: %{"error" => "invalid_grant"}}} ->
        {:error, :reauthorization_required}

      {:ok, %{status: status, body: %{"code" => code}}} ->
        {:error, "#{region.provider} oauth: provider returned HTTP #{status} code #{code}"}

      {:ok, %{status: status}} ->
        {:error, "#{region.provider} oauth: provider returned HTTP #{status}"}

      {:error, _} ->
        {:error, "#{region.provider} oauth: provider request failed"}
    end
  end

  defp api(region, path), do: region.api_base <> path

  defp endpoint(region, key, fallback), do: Adapter.endpoint(region.provider, key, fallback)
end
