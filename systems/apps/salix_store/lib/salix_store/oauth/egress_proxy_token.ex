defmodule SalixStore.OAuth.EgressProxyToken do
  @moduledoc """
  Short-lived, HMAC-SHA256-signed proxy credentials (`cpx1.<payload>.<mac>`)
  for sandbox scripts calling Feishu / Lark APIs through `SalixWeb.OAuthEgressProxy`.

  Each token is strictly bound to `(tenant_id, group_id, provider, alias,
  connection_id, owner)` and signed with a key derived via
  `SalixStore.Crypto.derived_key("oauth-egress-proxy-v1")`. Raw `u-...` tokens
  never enter the sandbox; the proxy verifies the signature, expiry, and live
  authorization/policy state on every request before injecting the real token
  server-side.
  """

  alias SalixStore.Crypto

  @prefix "cpx1"
  @key_purpose "oauth-egress-proxy-v1"
  @default_ttl_seconds 900
  @min_ttl_seconds 30
  @max_ttl_seconds 3_600
  @allowed_providers ["feishu", "lark", "slack"]

  @doc """
  Mint a `cpx1.<payload>.<mac>` token bound to `claims`.

  Required non-empty string claims (atom or string keys):
    * `tenant_id`
    * `group_id`
    * `provider` (`"feishu"` | `"lark"`)
    * `alias` (must equal `"\#{provider}-member"`)
    * `connection_id`
    * `owner`

  Options:
    * `:ttl_seconds` — integer in `30..3600`, default `900` (15 minutes).
    * `:now` — current Unix timestamp in seconds (default `SystemsClock.system_time(:second)`).
    * `:jti` — deterministic token id for tests (default 12 random bytes base64url).
  """
  @spec mint(map(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def mint(claims, opts \\ [])

  def mint(claims, opts) when is_map(claims) and is_list(opts) do
    with {:ok, normalized} <- validate_claims(claims),
         {:ok, ttl} <- validate_ttl(Keyword.get(opts, :ttl_seconds, @default_ttl_seconds)),
         {:ok, now} <- validate_now(Keyword.get(opts, :now)),
         {:ok, jti} <- resolve_jti(Keyword.get(opts, :jti)),
         {:ok, key} <- Crypto.derived_key(@key_purpose) do
      payload = %{
        "v" => 1,
        "jti" => jti,
        "iat" => now,
        "exp" => now + ttl,
        "tenant_id" => normalized.tenant_id,
        "group_id" => normalized.group_id,
        "provider" => normalized.provider,
        "alias" => normalized.alias,
        "connection_id" => normalized.connection_id,
        "owner" => normalized.owner
      }

      encoded_payload = payload |> Jason.encode!() |> Base.url_encode64(padding: false)
      mac = sign(key, encoded_payload)
      {:ok, "#{@prefix}.#{encoded_payload}.#{Base.url_encode64(mac, padding: false)}"}
    end
  end

  def mint(_claims, _opts), do: {:error, :invalid_claims}

  @doc """
  Verify a `cpx1.<payload>.<mac>` token's format, constant-time HMAC, schema,
  and expiry (`exp > now`).

  Options:
    * `:now` — current Unix timestamp in seconds (default `SystemsClock.system_time(:second)`).
  """
  @spec verify(term(), keyword()) :: {:ok, map()} | {:error, atom()}
  def verify(token, opts \\ [])

  def verify(token, opts) when is_binary(token) and is_list(opts) do
    with [@prefix, encoded_payload, encoded_mac] <- String.split(token, "."),
         true <- encoded_payload != "" and encoded_mac != "",
         {:ok, key} <- Crypto.derived_key(@key_purpose),
         {:ok, mac} <- Base.url_decode64(encoded_mac, padding: false),
         true <- byte_size(mac) == 32,
         expected_mac = sign(key, encoded_payload),
         true <- :crypto.hash_equals(expected_mac, mac),
         {:ok, raw_json} <- Base.url_decode64(encoded_payload, padding: false),
         {:ok, payload} when is_map(payload) <- Jason.decode(raw_json),
         {:ok, now} <- validate_now(Keyword.get(opts, :now)),
         :ok <- validate_decoded_payload(payload, now) do
      {:ok, payload}
    else
      {:error, :credential_sealer_unavailable} -> {:error, :credential_sealer_unavailable}
      {:error, :expired} -> {:error, :expired}
      _ -> {:error, :invalid_token}
    end
  end

  def verify(_token, _opts), do: {:error, :invalid_token}

  defp sign(key, encoded_payload) do
    :crypto.mac(:hmac, :sha256, key, "#{@prefix}.#{encoded_payload}")
  end

  defp validate_claims(claims) do
    tenant_id = fetch_str(claims, "tenant_id", :tenant_id)
    group_id = fetch_str(claims, "group_id", :group_id)
    provider = fetch_str(claims, "provider", :provider)
    alias_name = fetch_str(claims, "alias", :alias)
    connection_id = fetch_str(claims, "connection_id", :connection_id)
    owner = fetch_str(claims, "owner", :owner)

    cond do
      Enum.any?([tenant_id, group_id, provider, alias_name, connection_id, owner], &(&1 == "")) ->
        {:error, :missing_claim}

      provider not in @allowed_providers ->
        {:error, :unsupported_provider}

      not valid_alias?(provider, alias_name) ->
        {:error, :invalid_alias}

      true ->
        {:ok,
         %{
           tenant_id: tenant_id,
           group_id: group_id,
           provider: provider,
           alias: alias_name,
           connection_id: connection_id,
           owner: owner
         }}
    end
  end

  defp validate_decoded_payload(
         %{
           "v" => 1,
           "jti" => jti,
           "iat" => iat,
           "exp" => exp,
           "tenant_id" => tenant_id,
           "group_id" => group_id,
           "provider" => provider,
           "alias" => alias_name,
           "connection_id" => connection_id,
           "owner" => owner
         },
         now
       )
       when is_binary(jti) and is_integer(iat) and is_integer(exp) and
              is_binary(tenant_id) and is_binary(group_id) and
              is_binary(provider) and is_binary(alias_name) and
              is_binary(connection_id) and is_binary(owner) do
    cond do
      Enum.any?(
        [jti, tenant_id, group_id, provider, alias_name, connection_id, owner],
        &(String.trim(&1) == "")
      ) ->
        {:error, :invalid_token}

      provider not in @allowed_providers ->
        {:error, :invalid_token}

      not valid_alias?(provider, alias_name) ->
        {:error, :invalid_token}

      exp <= now ->
        {:error, :expired}

      true ->
        :ok
    end
  end

  defp validate_decoded_payload(_payload, _now), do: {:error, :invalid_token}

  defp valid_alias?("slack", alias_name) when is_binary(alias_name),
    do: String.trim(alias_name) != ""

  defp valid_alias?(provider, alias_name),
    do: alias_name == "#{provider}-member"

  defp validate_ttl(ttl)
       when is_integer(ttl) and ttl >= @min_ttl_seconds and ttl <= @max_ttl_seconds,
       do: {:ok, ttl}

  defp validate_ttl(_ttl), do: {:error, :invalid_ttl}

  defp validate_now(nil), do: {:ok, SystemsClock.system_time(:second)}
  defp validate_now(now) when is_integer(now), do: {:ok, now}
  defp validate_now(_now), do: {:error, :invalid_now}

  defp resolve_jti(nil),
    do: {:ok, Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)}

  defp resolve_jti(jti) when is_binary(jti) do
    trimmed = String.trim(jti)
    if trimmed == "", do: {:error, :invalid_jti}, else: {:ok, trimmed}
  end

  defp resolve_jti(_jti), do: {:error, :invalid_jti}

  defp fetch_str(map, str_key, atom_key) do
    case Map.get(map, str_key, Map.get(map, atom_key)) do
      v when is_binary(v) -> String.trim(v)
      _ -> ""
    end
  end
end
