defmodule SalixAgent.AppStoreConnect.JWT do
  @moduledoc """
  ES256 JWT signer and strict credential validator for App Store Connect API v1.

  Uses Erlang/OTP `:public_key` and `:crypto` to produce RFC 7515/7518 ES256 tokens
  (`alg: "ES256"`, `aud: "appstoreconnect-v1"`, no `bid` claim, 15-minute default
  expiry using `SystemsClock.system_time(:second)`).

  Private keys are never logged or included in error tuples.
  """

  @p256_oid {1, 2, 840, 10045, 3, 1, 7}
  @audience "appstoreconnect-v1"
  @default_ttl_seconds 900
  @max_ttl_seconds 1_200

  @uuid_regex ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/
  @key_id_regex ~r/\A[A-Za-z0-9]{8,12}\z/

  @type credentials :: %{
          optional(:key_type) => String.t(),
          optional(:issuer_id) => String.t() | nil,
          optional(:key_id) => String.t(),
          optional(:private_key) => String.t(),
          optional(String.t()) => String.t() | nil
        }

  @doc """
  Validate App Store Connect API Key credentials for either:
  - Team Key (`key_type: "team"`, default): requires `issuer_id` (UUID), `key_id` (8-12 alphanumeric), and `private_key` (EC P-256 PEM).
  - Individual Key (`key_type: "individual"`): requires `key_id` and `private_key`; `issuer_id` is omitted (`nil`).

  Accepts lowercase atom/string keys or `ASC_*` uppercase keys.
  """
  @spec validate_credentials(map()) ::
          {:ok,
           %{
             key_type: String.t(),
             issuer_id: String.t() | nil,
             key_id: String.t(),
             private_key: String.t()
           }}
          | {:error,
             :invalid_key_type | :invalid_issuer_id | :invalid_key_id | :invalid_private_key}
  def validate_credentials(params) when is_map(params) do
    with {:ok, key_type, valid_issuer, valid_key_id, normalized_pem, _ec_key} <-
           parse_credentials(params) do
      {:ok,
       %{
         key_type: key_type,
         issuer_id: valid_issuer,
         key_id: valid_key_id,
         private_key: normalized_pem
       }}
    end
  end

  def validate_credentials(_), do: {:error, :invalid_issuer_id}

  @doc "Validate an App Store Connect Issuer ID (UUID format)."
  @spec validate_issuer_id(term()) :: {:ok, String.t()} | {:error, :invalid_issuer_id}
  def validate_issuer_id(value) when is_binary(value) do
    trimmed = String.trim(value)
    if Regex.match?(@uuid_regex, trimmed), do: {:ok, trimmed}, else: {:error, :invalid_issuer_id}
  end

  def validate_issuer_id(_), do: {:error, :invalid_issuer_id}

  @doc "Validate an App Store Connect Key ID (8-12 alphanumeric characters)."
  @spec validate_key_id(term()) :: {:ok, String.t()} | {:error, :invalid_key_id}
  def validate_key_id(value) when is_binary(value) do
    trimmed = String.trim(value)
    if Regex.match?(@key_id_regex, trimmed), do: {:ok, trimmed}, else: {:error, :invalid_key_id}
  end

  def validate_key_id(_), do: {:error, :invalid_key_id}

  @doc "Validate an EC P-256 private key PEM (PKCS#8 `.p8` or SEC1 EC key)."
  @spec validate_private_key(term()) :: {:ok, String.t()} | {:error, :invalid_private_key}
  def validate_private_key(pem) do
    case parse_p256_private_key(pem) do
      {:ok, normalized_pem, _ec_key} -> {:ok, normalized_pem}
      {:error, _} -> {:error, :invalid_private_key}
    end
  end

  @doc """
  Sign an App Store Connect API v1 ES256 JWT.

  Options:
  - `:ttl_seconds` - token lifetime in seconds (default `900`, clamped to `1..1200`)
  """
  @spec sign(credentials(), keyword()) ::
          {:ok, String.t()}
          | {:error,
             :invalid_key_type | :invalid_issuer_id | :invalid_key_id | :invalid_private_key}
  def sign(credentials, opts \\ [])

  def sign(credentials, opts) when is_map(credentials) and is_list(opts) do
    with {:ok, key_type, valid_issuer, valid_key_id, _normalized_pem, ec_key} <-
           parse_credentials(credentials) do
      now = SystemsClock.system_time(:second)
      ttl = opts |> Keyword.get(:ttl_seconds, @default_ttl_seconds) |> clamp_ttl()

      header = %{"alg" => "ES256", "kid" => valid_key_id, "typ" => "JWT"}

      claims =
        case key_type do
          "individual" ->
            %{"sub" => "user", "iat" => now, "exp" => now + ttl, "aud" => @audience}

          "team" ->
            %{"iss" => valid_issuer, "iat" => now, "exp" => now + ttl, "aud" => @audience}
        end

      header_b64 = header |> Jason.encode!() |> Base.url_encode64(padding: false)
      payload_b64 = claims |> Jason.encode!() |> Base.url_encode64(padding: false)
      signing_input = header_b64 <> "." <> payload_b64

      der_sig = :public_key.sign(signing_input, :sha256, ec_key)
      {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der_sig)
      raw_sig = <<r::unsigned-big-integer-size(256), s::unsigned-big-integer-size(256)>>
      sig_b64 = Base.url_encode64(raw_sig, padding: false)

      {:ok, signing_input <> "." <> sig_b64}
    end
  end

  def sign(_, _), do: {:error, :invalid_issuer_id}

  @doc """
  Verify an ES256 JWT signature against the public key derived from `private_key_pem`.
  Returns `{:ok, header, claims}` on success.
  """
  @spec verify(String.t(), String.t()) ::
          {:ok, map(), map()}
          | {:error, :invalid_token | :invalid_private_key | :invalid_signature}
  def verify(token, private_key_pem) when is_binary(token) and is_binary(private_key_pem) do
    with {:ok, _normalized_pem, ec_key} <- parse_p256_private_key(private_key_pem),
         [header_b64, payload_b64, sig_b64] <- String.split(token, "."),
         {:ok, header_json} <- Base.url_decode64(header_b64, padding: false),
         {:ok, payload_json} <- Base.url_decode64(payload_b64, padding: false),
         {:ok, raw_sig} <- Base.url_decode64(sig_b64, padding: false),
         <<r::unsigned-big-integer-size(256), s::unsigned-big-integer-size(256)>> <- raw_sig,
         {:ok, header} <- Jason.decode(header_json),
         {:ok, claims} <- Jason.decode(payload_json) do
      public_key = derive_p256_public_key(ec_key)
      der_sig = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
      signing_input = header_b64 <> "." <> payload_b64

      if :public_key.verify(signing_input, :sha256, der_sig, public_key) do
        {:ok, header, claims}
      else
        {:error, :invalid_signature}
      end
    else
      {:error, :invalid_private_key} -> {:error, :invalid_private_key}
      _ -> {:error, :invalid_token}
    end
  rescue
    _ -> {:error, :invalid_token}
  end

  def verify(_, _), do: {:error, :invalid_token}

  # ---- Internal helpers ----

  defp parse_credentials(params) do
    raw_key_type = fetch_field(params, [:key_type, "key_type", "ASC_KEY_TYPE"])
    issuer_id = fetch_field(params, [:issuer_id, "issuer_id", "ASC_ISSUER_ID"])
    key_id = fetch_field(params, [:key_id, "key_id", "ASC_KEY_ID"])
    private_key = fetch_field(params, [:private_key, "private_key", "ASC_PRIVATE_KEY"])

    with {:ok, key_type} <- normalize_key_type(raw_key_type),
         {:ok, valid_issuer} <- validate_issuer_for_type(key_type, issuer_id),
         {:ok, valid_key_id} <- validate_key_id(key_id),
         {:ok, normalized_pem, ec_key} <- parse_p256_private_key(private_key) do
      {:ok, key_type, valid_issuer, valid_key_id, normalized_pem, ec_key}
    end
  end

  defp normalize_key_type(nil), do: {:ok, "team"}

  defp normalize_key_type(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> {:ok, "team"}
      "team" -> {:ok, "team"}
      "individual" -> {:ok, "individual"}
      _ -> {:error, :invalid_key_type}
    end
  end

  defp normalize_key_type(_), do: {:error, :invalid_key_type}

  defp validate_issuer_for_type("individual", _issuer_id), do: {:ok, nil}
  defp validate_issuer_for_type("team", issuer_id), do: validate_issuer_id(issuer_id)

  defp parse_p256_private_key(pem) when is_binary(pem) do
    normalized = normalize_pem(pem)

    if normalized == "" or not String.contains?(normalized, "PRIVATE KEY") do
      {:error, :invalid_private_key}
    else
      entries =
        normalized
        |> :public_key.pem_decode()
        |> Enum.reject(fn {type, _der, _cipher} -> type == :EcpkParameters end)

      case entries do
        [{_type, _der, :not_encrypted} = entry] ->
          case :public_key.pem_entry_decode(entry) do
            {:ECPrivateKey, _version, priv_bin, {:namedCurve, @p256_oid}, _pub, _attrs} = key
            when is_binary(priv_bin) and byte_size(priv_bin) > 0 and byte_size(priv_bin) <= 32 ->
              {:ok, normalized, key}

            {:ECPrivateKey, _version, priv_bin, {:namedCurve, @p256_oid}, _pub} = key
            when is_binary(priv_bin) and byte_size(priv_bin) > 0 and byte_size(priv_bin) <= 32 ->
              {:ok, normalized, key}

            _ ->
              {:error, :invalid_private_key}
          end

        _ ->
          {:error, :invalid_private_key}
      end
    end
  rescue
    _ -> {:error, :invalid_private_key}
  catch
    _, _ -> {:error, :invalid_private_key}
  end

  defp parse_p256_private_key(_), do: {:error, :invalid_private_key}

  defp normalize_pem(pem) do
    cleaned =
      pem
      |> strip_utf8_bom()
      |> String.replace("\r\n", "\n")
      |> String.replace("\r", "\n")
      |> String.trim()

    case Regex.scan(~r/-----BEGIN ([A-Z0-9 ]+)-----(.*?)-----END \1-----/s, cleaned) do
      [] ->
        cleaned

      blocks ->
        Enum.map_join(blocks, "\n", fn [_, label, body] ->
          wrapped =
            body
            |> then(&Regex.replace(~r/\s+/, &1, ""))
            |> String.codepoints()
            |> Enum.chunk_every(64)
            |> Enum.map_join("\n", &Enum.join/1)

          "-----BEGIN #{label}-----\n#{wrapped}\n-----END #{label}-----"
        end)
    end
  end

  defp strip_utf8_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_utf8_bom(bin), do: bin

  defp derive_p256_public_key(
         {:ECPrivateKey, _ver, priv, {:namedCurve, @p256_oid} = curve, pub, _}
       ),
       do: derive_p256_point(priv, pub, curve)

  defp derive_p256_public_key({:ECPrivateKey, _ver, priv, {:namedCurve, @p256_oid} = curve, pub}),
    do: derive_p256_point(priv, pub, curve)

  defp derive_p256_point(_priv, pub, curve) when is_binary(pub) and byte_size(pub) > 0,
    do: {{:ECPoint, pub}, curve}

  defp derive_p256_point(priv, _pub, curve) do
    {pub_bin, _} = SystemsRuntime.Proc.generate_key(:ecdh, :secp256r1, priv)
    {{:ECPoint, pub_bin}, curve}
  end

  defp clamp_ttl(ttl) when is_integer(ttl) and ttl >= 1, do: min(ttl, @max_ttl_seconds)
  defp clamp_ttl(_), do: @default_ttl_seconds

  defp fetch_field(map, keys) do
    Enum.find_value(keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, value} when is_binary(value) -> value
        _ -> nil
      end
    end)
  end
end
