defmodule BridgeForTeams.Auth.OIDC.HTTP do
  @moduledoc """
  Real `BridgeForTeams.Auth.OIDC` implementation (design §7).

  * Discovery: fetches `<issuer>/.well-known/openid-configuration` and the
    referenced JWKS with `:req`, caching both in `BridgeForTeams.Cache`.
  * Authorize URL: builds an authorization-code + PKCE (S256) request with a
    random `state` and `code_verifier`.
  * Token exchange: POSTs the code + `code_verifier` to the token endpoint.
  * id_token verification: validates the JWS signature against the issuer JWKS
    via `:jose`, then checks `iss`/`aud`/`exp` claims.

  The org SSO connection (`sso`) is a map with string-or-atom keys:
  `issuer`, `client_id`, `client_secret` (already decrypted by `BridgeForTeams.Auth`),
  and `redirect_uri`.
  """
  @behaviour BridgeForTeams.Auth.OIDC

  alias BridgeForTeams.Auth.OIDC.URLPolicy
  alias BridgeForTeams.Cache

  @discovery_ttl_ms :timer.minutes(60)
  @jwks_ttl_ms :timer.minutes(60)
  @clock_skew_seconds 60
  @http_timeout 10_000

  @impl true
  def discover(issuer) when is_binary(issuer) do
    with :ok <- URLPolicy.validate_issuer_syntax(issuer) do
      canonical_issuer = String.trim_trailing(issuer, "/")
      cache_key = {:oidc_discovery, canonical_issuer}

      case Cache.get(cache_key) do
        {:ok, doc} ->
          {:ok, doc}

        _ ->
          url = canonical_issuer <> "/.well-known/openid-configuration"

          with {:ok, doc} when is_map(doc) <- get_json(url),
               :ok <- validate_discovery_document(doc, canonical_issuer) do
            Cache.put(cache_key, doc, ttl: @discovery_ttl_ms)
            {:ok, doc}
          else
            {:ok, _} -> {:error, :invalid_discovery_document}
            {:error, reason} -> {:error, reason}
          end
      end
    end
  end

  def discover(_issuer), do: {:error, :invalid_url}

  @impl true
  def authorize_url(sso, opts) do
    with {:ok, doc} <- discover(get(sso, :issuer)) do
      state = random_url_token()
      code_verifier = random_url_token(64)
      code_challenge = pkce_challenge(code_verifier)

      query =
        %{
          "response_type" => "code",
          "client_id" => get(sso, :client_id),
          "redirect_uri" => Keyword.get(opts, :redirect_uri) || get(sso, :redirect_uri),
          "scope" => Keyword.get(opts, :scope, "openid email profile"),
          "state" => state,
          "code_challenge" => code_challenge,
          "code_challenge_method" => "S256",
          "nonce" => random_url_token()
        }
        |> reject_nil()

      endpoint = doc["authorization_endpoint"]
      separator = if String.contains?(endpoint, "?"), do: "&", else: "?"
      url = endpoint <> separator <> URI.encode_query(query)
      {:ok, %{url: url, state: state, code_verifier: code_verifier}}
    end
  end

  @impl true
  def exchange_code(sso, code, code_verifier, opts) do
    with {:ok, doc} <- discover(get(sso, :issuer)) do
      form =
        %{
          "grant_type" => "authorization_code",
          "code" => code,
          "code_verifier" => code_verifier,
          "client_id" => get(sso, :client_id),
          "client_secret" => get(sso, :client_secret),
          "redirect_uri" => Keyword.get(opts, :redirect_uri) || get(sso, :redirect_uri)
        }
        |> reject_nil()

      post_form(doc["token_endpoint"], form)
    end
  end

  @impl true
  def verify_id_token(sso, id_token) when is_binary(id_token) do
    issuer = get(sso, :issuer)

    with {:ok, jwks} <- fetch_jwks(issuer),
         {:ok, claims} <- verify_signature(jwks, id_token),
         :ok <- validate_claims(claims, issuer, get(sso, :client_id)) do
      {:ok, claims}
    end
  end

  def verify_id_token(_sso, _), do: {:error, :invalid_id_token}

  # --- JWKS ---

  defp fetch_jwks(issuer) do
    cache_key = {:oidc_jwks, issuer}

    case Cache.get(cache_key) do
      {:ok, jwks} ->
        {:ok, jwks}

      _ ->
        with {:ok, doc} <- discover(issuer),
             uri when is_binary(uri) <- doc["jwks_uri"],
             {:ok, %{"keys" => keys}} <- get_json(uri) do
          Cache.put(cache_key, keys, ttl: @jwks_ttl_ms)
          {:ok, keys}
        else
          {:error, reason} -> {:error, reason}
          _ -> {:error, :no_jwks}
        end
    end
  end

  defp verify_signature(keys, id_token) do
    kid = peek_kid(id_token)

    candidates =
      case Enum.find(keys, fn k -> kid && k["kid"] == kid end) do
        nil -> keys
        key -> [key]
      end

    Enum.find_value(candidates, {:error, :signature_verification_failed}, fn jwk_map ->
      jwk = JOSE.JWK.from_map(jwk_map)

      case JOSE.JWT.verify_strict(jwk, allowed_algs(jwk_map), id_token) do
        {true, %JOSE.JWT{fields: claims}, _jws} -> {:ok, claims}
        _ -> false
      end
    end)
  end

  defp allowed_algs(%{"alg" => alg}) when is_binary(alg), do: [alg]
  defp allowed_algs(%{"kty" => "RSA"}), do: ["RS256", "RS384", "RS512"]
  defp allowed_algs(%{"kty" => "EC"}), do: ["ES256", "ES384", "ES512"]
  defp allowed_algs(_), do: ["RS256"]

  defp peek_kid(id_token) do
    with [header_b64 | _] <- String.split(id_token, "."),
         {:ok, json} <- Base.url_decode64(header_b64, padding: false),
         {:ok, %{"kid" => kid}} <- Jason.decode(json) do
      kid
    else
      _ -> nil
    end
  end

  defp validate_claims(claims, issuer, client_id) do
    now = SystemsClock.system_time(:second)
    expected_issuer = canonical_issuer(issuer)
    actual_issuer = canonical_issuer(claims["iss"])

    cond do
      expected_issuer == "" or actual_issuer == "" or actual_issuer != expected_issuer ->
        {:error, :issuer_mismatch}

      not non_empty_string?(client_id) or not audience_ok?(claims["aud"], client_id) ->
        {:error, :audience_mismatch}

      not is_integer(claims["exp"]) ->
        {:error, :missing_exp}

      claims["exp"] + @clock_skew_seconds < now ->
        {:error, :token_expired}

      not non_empty_string?(claims["sub"]) ->
        {:error, :missing_subject}

      true ->
        :ok
    end
  end

  defp validate_discovery_document(doc, canonical_issuer) do
    with true <- canonical_issuer(doc["issuer"]) == canonical_issuer,
         :ok <- URLPolicy.validate_endpoint_syntax(doc["authorization_endpoint"]),
         :ok <- URLPolicy.validate_endpoint_syntax(doc["token_endpoint"]),
         :ok <- URLPolicy.validate_endpoint_syntax(doc["jwks_uri"]) do
      :ok
    else
      _ -> {:error, :invalid_discovery_document}
    end
  end

  defp canonical_issuer(value) when is_binary(value) do
    value |> String.trim() |> String.trim_trailing("/")
  end

  defp canonical_issuer(_value), do: ""

  defp non_empty_string?(value), do: is_binary(value) and String.trim(value) != ""

  defp audience_ok?(aud, client_id) when is_binary(aud), do: aud == client_id
  defp audience_ok?(aud, client_id) when is_list(aud), do: client_id in aud
  defp audience_ok?(_, _), do: false

  # --- PKCE ---

  defp pkce_challenge(verifier) do
    :sha256
    |> :crypto.hash(verifier)
    |> Base.url_encode64(padding: false)
  end

  defp random_url_token(bytes \\ 32),
    do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(bytes), padding: false)

  # --- HTTP ---

  defp get_json(url) do
    with {:ok, target} <- URLPolicy.resolve_public_https(url) do
      opts =
        [
          headers: [{"accept", "application/json"}, {"host", target.host_header}],
          connect_options: target.connect_options,
          inet6: target.inet6,
          redirect: false,
          receive_timeout: @http_timeout,
          retry: false
        ]
        |> Keyword.merge(extra_req_options())

      case Req.get(target.url, opts) do
        {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
        {:ok, %{status: status}} -> {:error, {:http_status, status}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp post_form(url, form) do
    with {:ok, target} <- URLPolicy.resolve_public_https(url) do
      opts =
        [
          form: form,
          headers: [{"host", target.host_header}],
          connect_options: target.connect_options,
          inet6: target.inet6,
          redirect: false,
          receive_timeout: @http_timeout,
          retry: false
        ]
        |> Keyword.merge(extra_req_options())

      case Req.post(target.url, opts) do
        {:ok, %{status: status, body: body}} when status in 200..299 and is_map(body) ->
          {:ok, body}

        {:ok, %{status: status, body: body}} when status in 200..299 ->
          {:ok, %{"raw" => body}}

        {:ok, %{status: status, body: body}} ->
          {:error, {:token_endpoint, status, body}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp extra_req_options do
    SystemsRuntime.get_env(:bridge_for_teams_core, :oidc_req_options, [])
  end

  # --- helpers ---

  defp get(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, to_string(key))

  defp reject_nil(map), do: Map.reject(map, fn {_k, v} -> is_nil(v) end)
end
