defmodule Comma.AfkIdAuth do
  @moduledoc """
  AFK ID (`auth.afk.surf`) OIDC code exchange, native OTP 29 ML-DSA-87 JWS
  verification, automatic Comma account/workspace provisioning, and session
  issuance.
  """

  import Ecto.Query

  require Logger

  alias Comma.Accounts.{Email, Identity, Repository, SessionClientMetadata, SessionIssuer, User}
  alias Comma.AfkIdAuth.JWKS
  alias Comma.{Repo, WorkspaceBootstrap}

  @provider "afk_id"
  @alg "ML-DSA-87"
  @max_token_bytes 32_768
  @max_response_bytes 65_536
  @max_code_bytes 16_384
  @max_verifier_bytes 256
  @max_redirect_uri_bytes 2_048
  @max_sub_bytes 256
  @max_kid_bytes 200
  @max_nonce_bytes 500
  @max_name_bytes 200
  @max_ttl_seconds 86_400
  @clock_skew_seconds 60
  @mldsa87_pub_bytes 2_592
  @mldsa87_sig_bytes 4_627
  @forbidden_headers ["crit", "jwk", "jku", "x5c", "x5u"]
  @expected_typ "JWT"
  @loopback_hosts ["127.0.0.1", "localhost", "::1"]
  @serializable_transaction_attempts 3
  # Compiled in only for test builds; production and dev releases never contain
  # any verifier hook and always require native OTP :crypto ML-DSA-87.
  @test_verifier_allowed_in_build Mix.env() == :test

  @spec complete(map()) :: {:ok, map()} | {:error, term()}
  def complete(attrs) when is_map(attrs) do
    with {:ok, config} <- load_config(),
         {:ok, req} <- validate_request(attrs, config),
         {:ok, token_response} <- exchange_code(req, config),
         {:ok, token} <- select_id_token(token_response),
         {:ok, claims} <-
           verify_token(token, Keyword.merge(config, client_id: req.client_id, nonce: req.nonce)),
         {:ok, {user, identity, creation}} <- resolve_account(claims, req, config),
         :ok <- record_registration(creation, user, attrs),
         {:ok, bootstrap} <- ensure_workspace_bootstrap(user.id),
         {:ok, session} <- issue_session(user, identity, attrs) do
      {:ok, attach_workspace_bootstrap(session, bootstrap)}
    end
  end

  def complete(_attrs), do: {:error, :invalid_afk_id_request}

  @doc """
  Strictly verifies a standard OIDC AFK ID `id_token` (`typ: "JWT"`) signed
  with ML-DSA-87.
  """
  @spec verify_token(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def verify_token(token, opts) when is_binary(token) and is_list(opts) do
    expected_client_id = Keyword.get(opts, :client_id)
    expected_nonce = Keyword.get(opts, :nonce)
    now = Keyword.get(opts, :now, SystemsClock.system_time(:second))

    with {:ok, issuer} <- normalize_issuer(opts[:issuer]),
         {:ok, header_b64, payload_b64, sig_b64} <- split_jws(token),
         {:ok, header_json} <- decode_b64url(header_b64),
         {:ok, header} <- decode_json_strict(header_json, false),
         {:ok, kid} <- validate_header(header),
         {:ok, sig} when byte_size(sig) == @mldsa87_sig_bytes <- decode_b64url(sig_b64),
         {:ok, pub} when byte_size(pub) == @mldsa87_pub_bytes <- JWKS.get_key(kid, opts),
         true <- verify_mldsa87(header_b64 <> "." <> payload_b64, sig, pub, opts),
         {:ok, payload_json} <- decode_b64url(payload_b64),
         {:ok, claims} <- decode_json_strict(payload_json, false),
         {:ok, normalized} <-
           validate_claims(claims, %{
             issuer: issuer,
             client_id: expected_client_id,
             nonce: expected_nonce,
             now: now
           }) do
      {:ok, normalized}
    else
      {:error, :afk_id_provider_unavailable} = error -> error
      {:error, :email_not_verified} = error -> error
      _other -> {:error, :invalid_afk_id_token}
    end
  rescue
    _exception -> {:error, :invalid_afk_id_token}
  end

  def verify_token(_token, _opts), do: {:error, :invalid_afk_id_token}

  @doc false
  @spec normalize_issuer(term()) :: {:ok, String.t()} | {:error, :afk_id_not_configured}
  def normalize_issuer(issuer) when is_binary(issuer) do
    normalized = issuer |> String.trim() |> String.trim_trailing("/")
    uri = URI.parse(normalized)

    if normalized != "" and uri.scheme in ["http", "https"] and is_binary(uri.host) and
         uri.host != "" and is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) do
      {:ok, normalized}
    else
      {:error, :afk_id_not_configured}
    end
  end

  def normalize_issuer(_issuer), do: {:error, :afk_id_not_configured}

  @doc false
  @spec decode_b64url(term()) :: {:ok, binary()} | {:error, :invalid_base64url}
  def decode_b64url(value) when is_binary(value) and value != "" do
    with {:ok, decoded} <- Base.url_decode64(value, padding: false),
         true <- Base.url_encode64(decoded, padding: false) == value do
      {:ok, decoded}
    else
      _other -> {:error, :invalid_base64url}
    end
  end

  def decode_b64url(_value), do: {:error, :invalid_base64url}

  @doc false
  @spec decode_json_strict(binary(), boolean()) :: {:ok, map()} | {:error, :invalid_json}
  def decode_json_strict(binary, allow_trailing_whitespace? \\ false)

  def decode_json_strict(binary, allow_trailing_whitespace?) when is_binary(binary) do
    decoders = %{
      object_start: fn _acc -> [] end,
      object_push: fn key, value, acc ->
        if :lists.keymember(key, 1, acc), do: throw(:duplicate_key)
        [{key, value} | acc]
      end,
      object_finish: fn acc, old_acc -> {Map.new(acc), old_acc} end
    }

    case :json.decode(binary, :ok, decoders) do
      {map, :ok, rest} when is_map(map) ->
        if rest == "" or (allow_trailing_whitespace? and String.trim_leading(rest) == ""),
          do: {:ok, map},
          else: {:error, :invalid_json}

      _other ->
        {:error, :invalid_json}
    end
  catch
    :throw, :duplicate_key -> {:error, :invalid_json}
    :error, _reason -> {:error, :invalid_json}
  end

  def decode_json_strict(_binary, _allow_trailing_whitespace?), do: {:error, :invalid_json}

  @doc false
  @spec http_request(:get | :post, String.t(), keyword(), keyword()) ::
          {:ok, %{status: integer(), body: binary()}} | {:error, term()}
  def http_request(method, url, opts, config) do
    case config[:http_client] do
      fun when is_function(fun, 3) ->
        fun.(method, url, opts)

      mod when is_atom(mod) and not is_nil(mod) ->
        mod.request(method, url, opts)

      nil ->
        default_http_request(method, url, opts, config)
    end
  end

  defp default_http_request(method, url, opts, config) do
    base_opts =
      Keyword.merge(
        config[:request_options] || [],
        method: method,
        url: url,
        connect_options: [timeout: 5_000],
        receive_timeout: 5_000,
        retry: false,
        redirect: false,
        decode_body: false,
        compressed: false,
        into: &collect_bounded/2
      )

    case Req.request(Keyword.merge(base_opts, opts)) do
      {:ok, %{status: status, body: body}} when is_integer(status) and is_binary(body) ->
        {:ok, %{status: status, body: body}}

      {:ok, _other} ->
        {:error, :invalid_response}

      {:error, _reason} = error ->
        error
    end
  end

  defp collect_bounded({:data, data}, {request, response}) do
    if is_binary(response.body) and
         byte_size(response.body) + byte_size(data) <= @max_response_bytes,
       do: {:cont, {request, %{response | body: response.body <> data}}},
       else: {:halt, {request, %{response | body: nil}}}
  end

  defp load_config do
    config = SystemsRuntime.get_env(:comma_core, :afk_id_auth, [])

    with {:ok, issuer} <- normalize_issuer(config[:issuer]),
         client_ids when is_list(client_ids) and client_ids != [] <- config[:client_ids],
         true <- Enum.all?(client_ids, &(is_binary(&1) and String.trim(&1) != "")) do
      normalized_clients = Enum.map(client_ids, &String.trim/1)
      jwks_url = trim_nonempty(config[:jwks_url]) || issuer <> "/.well-known/jwks.json"
      token_url = trim_nonempty(config[:token_url]) || issuer <> "/oauth2/token"

      {:ok,
       config
       |> Keyword.put(:issuer, issuer)
       |> Keyword.put(:client_ids, normalized_clients)
       |> Keyword.put(:jwks_url, jwks_url)
       |> Keyword.put(:token_url, token_url)}
    else
      _other -> {:error, :afk_id_not_configured}
    end
  end

  defp validate_request(attrs, config) do
    code = value(attrs, "code")
    code_verifier = value(attrs, "code_verifier")
    redirect_uri = value(attrs, "redirect_uri")
    client_id = value(attrs, "client_id")
    nonce = value(attrs, "nonce")
    name = value(attrs, "name")

    with true <- valid_bounded_string?(code, @max_code_bytes),
         true <- valid_bounded_string?(code_verifier, @max_verifier_bytes),
         true <- valid_redirect_uri?(redirect_uri),
         true <- is_binary(client_id) and String.trim(client_id) in config[:client_ids],
         {:ok, normalized_nonce} <- validate_optional_string(nonce, @max_nonce_bytes),
         {:ok, normalized_name} <- normalize_optional_name(name) do
      {:ok,
       %{
         code: String.trim(code),
         code_verifier: String.trim(code_verifier),
         redirect_uri: String.trim(redirect_uri),
         client_id: String.trim(client_id),
         nonce: normalized_nonce,
         name: normalized_name
       }}
    else
      _other -> {:error, :invalid_afk_id_request}
    end
  end

  defp valid_bounded_string?(value, max_bytes) when is_binary(value) do
    trimmed = String.trim(value)
    trimmed != "" and byte_size(trimmed) <= max_bytes and not control_chars?(trimmed)
  end

  defp valid_bounded_string?(_value, _max_bytes), do: false

  defp validate_optional_string(nil, _max_bytes), do: {:ok, nil}

  defp validate_optional_string(value, max_bytes) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" -> {:ok, nil}
      byte_size(trimmed) <= max_bytes and not control_chars?(trimmed) -> {:ok, trimmed}
      true -> :error
    end
  end

  defp validate_optional_string(_value, _max_bytes), do: :error

  defp normalize_optional_name(nil), do: {:ok, nil}

  defp normalize_optional_name(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed == "" do
      {:ok, nil}
    else
      {:ok, String.slice(trimmed, 0, @max_name_bytes)}
    end
  end

  defp normalize_optional_name(_value), do: :error

  defp valid_redirect_uri?(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed != "" and byte_size(trimmed) <= @max_redirect_uri_bytes and
         not control_chars?(trimmed) and not String.contains?(trimmed, [" ", "\t"]) do
      uri = URI.parse(trimmed)

      is_binary(uri.host) and uri.host != "" and is_nil(uri.userinfo) and is_nil(uri.fragment) and
        (uri.scheme == "https" or (uri.scheme == "http" and uri.host in @loopback_hosts))
    else
      false
    end
  end

  defp valid_redirect_uri?(_value), do: false

  defp exchange_code(req, config) do
    form = [
      {"grant_type", "authorization_code"},
      {"code", req.code},
      {"code_verifier", req.code_verifier},
      {"redirect_uri", req.redirect_uri},
      {"client_id", req.client_id}
    ]

    case http_request(:post, config[:token_url], [form: form], config) do
      {:ok, %{status: 200, body: body}}
      when is_binary(body) and byte_size(body) <= @max_response_bytes ->
        case decode_json_strict(body, true) do
          {:ok, map} -> {:ok, map}
          {:error, _} -> {:error, :invalid_afk_id_token}
        end

      {:ok, %{status: status}} when status in 400..499 ->
        {:error, :invalid_afk_id_code}

      {:ok, %{status: status}} when status >= 500 ->
        {:error, :afk_id_provider_unavailable}

      {:error, _reason} ->
        {:error, :afk_id_provider_unavailable}

      _other ->
        {:error, :afk_id_provider_unavailable}
    end
  rescue
    _exception -> {:error, :afk_id_provider_unavailable}
  end

  defp select_id_token(token_response) do
    case token_response["id_token"] do
      token when is_binary(token) and token != "" -> {:ok, token}
      _other -> {:error, :invalid_afk_id_token}
    end
  end

  defp split_jws(token) when byte_size(token) in 1..@max_token_bytes do
    case String.split(token, ".") do
      [header_b64, payload_b64, sig_b64] -> {:ok, header_b64, payload_b64, sig_b64}
      _other -> {:error, :invalid_afk_id_token}
    end
  end

  defp split_jws(_token), do: {:error, :invalid_afk_id_token}

  defp validate_header(header) when is_map(header) do
    forbidden? = Enum.any?(@forbidden_headers, &Map.has_key?(header, &1))
    alg = header["alg"]
    kid = header["kid"]
    typ = header["typ"]

    if not forbidden? and alg == @alg and typ == @expected_typ and valid_kid?(kid) do
      {:ok, kid}
    else
      {:error, :invalid_afk_id_token}
    end
  end

  defp valid_kid?(kid) when is_binary(kid) do
    byte_size(kid) in 1..@max_kid_bytes and String.valid?(kid) and String.trim(kid) == kid and
      not control_chars?(kid)
  end

  defp valid_kid?(_kid), do: false

  @doc false
  @spec native_mldsa87_supported?() :: boolean()
  def native_mldsa87_supported? do
    :mldsa87 in :crypto.supports(:public_keys)
  rescue
    _exception -> false
  catch
    _kind, _reason -> false
  end

  if @test_verifier_allowed_in_build do
    defp verify_mldsa87(signing_input, sig, pub, opts) do
      case Keyword.fetch(opts, :test_verifier) do
        {:ok, fun} when is_function(fun, 3) ->
          fun.(signing_input, sig, pub) === true

        {:ok, _other} ->
          false

        :error ->
          verify_mldsa87_with_support(signing_input, sig, pub, native_mldsa87_supported?())
      end
    end
  else
    defp verify_mldsa87(signing_input, sig, pub, _opts),
      do: verify_mldsa87_with_support(signing_input, sig, pub, native_mldsa87_supported?())
  end

  @doc false
  @spec verify_mldsa87_with_support(binary(), binary(), binary(), boolean()) :: boolean()
  def verify_mldsa87_with_support(_signing_input, _sig, _pub, false), do: false

  def verify_mldsa87_with_support(signing_input, sig, pub, true) do
    :crypto.verify(:mldsa87, :none, signing_input, sig, pub) === true
  rescue
    _exception -> false
  catch
    _kind, _reason -> false
  end

  defp validate_claims(claims, expected) when is_map(claims) do
    with true <- claims["iss"] == expected.issuer,
         {:ok, sub} <- validate_sub(claims["sub"]),
         true <- valid_audience?(claims, expected),
         true <- valid_timestamps?(claims, expected.now),
         true <- valid_nonce?(claims, expected.nonce),
         :ok <- require_verified_email(claims),
         {:ok, email} <- Email.normalize(claims["email"]) do
      {:ok,
       %{
         issuer: expected.issuer,
         subject: sub,
         email: email,
         email_verified: true,
         name: trim_nonempty(claims["name"])
       }}
    else
      {:error, :email_not_verified} = error -> error
      _other -> {:error, :invalid_afk_id_token}
    end
  end

  defp validate_sub(sub) when is_binary(sub) do
    if sub != "" and byte_size(sub) <= @max_sub_bytes and String.valid?(sub) and
         not control_chars?(sub) do
      {:ok, sub}
    else
      :error
    end
  end

  defp validate_sub(_sub), do: :error

  defp valid_audience?(claims, %{client_id: client_id})
       when is_binary(client_id) and client_id != "" do
    azp = claims["azp"]
    azp_ok? = is_nil(azp) or azp == client_id

    case claims["aud"] do
      ^client_id ->
        azp_ok?

      list when is_list(list) and list != [] ->
        Enum.all?(list, &(is_binary(&1) and &1 != "")) and client_id in list and
          ((length(list) == 1 and azp_ok?) or azp == client_id)

      _other ->
        false
    end
  end

  defp valid_audience?(_claims, _expected), do: false

  defp valid_timestamps?(claims, now) do
    exp = claims["exp"]
    iat = claims["iat"]

    nbf_ok? =
      case Map.fetch(claims, "nbf") do
        :error -> true
        {:ok, nbf} -> is_integer(nbf) and nbf <= now + @clock_skew_seconds
      end

    is_integer(exp) and is_integer(iat) and exp > now and iat <= now + @clock_skew_seconds and
      exp > iat and exp - iat <= @max_ttl_seconds and nbf_ok?
  end

  defp valid_nonce?(_claims, nil), do: true

  defp valid_nonce?(claims, expected_nonce) when is_binary(expected_nonce) do
    case claims["nonce"] do
      actual when is_binary(actual) and byte_size(actual) == byte_size(expected_nonce) ->
        Plug.Crypto.secure_compare(actual, expected_nonce)

      _other ->
        false
    end
  end

  defp require_verified_email(claims) do
    if Map.get(claims, "email_verified") === true do
      :ok
    else
      {:error, :email_not_verified}
    end
  end

  defp resolve_account(claims, req, _config) do
    name = req.name || claims.name
    restricted = Comma.Auth.EmailRestriction.restricted?(claims.email)

    serializable_transaction(fn ->
      lock_identity!(claims.issuer, claims.subject)

      case identity_for_update(claims.issuer, claims.subject) do
        %Identity{disabled_at: nil} = identity ->
          user = user_for_update!(identity.user_id)
          require_active!(user)

          case Repository.update_identity_metadata(
                 identity,
                 %{
                   email_snapshot: claims.email,
                   email_verified: true,
                   last_authenticated_at: SystemsClock.utc_now()
                 },
                 repo: Repo
               ) do
            {:ok, updated} -> {user, updated, :existing}
            {:error, changeset} -> Repo.rollback(changeset)
          end

        %Identity{} ->
          Repo.rollback(:disabled)

        nil ->
          resolve_first_login(claims, name, restricted)
      end
    end)
  end

  defp resolve_first_login(claims, name, restricted) do
    case Repo.one(from(user in User, where: user.email == ^claims.email, lock: "FOR UPDATE")) do
      %User{} = user ->
        require_active!(user)
        identity = link_identity!(user, claims)
        {user, identity, :existing}

      nil ->
        if get_in(SystemsRuntime.get_env(:comma_core, :auth, []), [:auto_create_users]) == false do
          Repo.rollback(:signup_disabled)
        end

        case Repository.ensure_user_by_email(
               claims.email,
               %{email_verified: true, name: name},
               repo: Repo,
               restricted: restricted
             ) do
          {:ok, user, creation} ->
            require_active!(user)
            identity = link_identity!(user, claims)
            {user, identity, creation}

          {:error, reason} ->
            Repo.rollback(reason)
        end
    end
  end

  defp link_identity!(user, claims) do
    case Repo.one(
           from(identity in Identity,
             where: identity.user_id == ^user.id and identity.provider == @provider,
             lock: "FOR UPDATE"
           )
         ) do
      %Identity{issuer: issuer, subject: subject, disabled_at: nil} = existing
      when issuer == claims.issuer and subject == claims.subject ->
        existing

      %Identity{issuer: issuer, subject: subject}
      when issuer == claims.issuer and subject == claims.subject ->
        Repo.rollback(:disabled)

      %Identity{} ->
        Repo.rollback(:provider_already_linked)

      nil ->
        case Repository.ensure_identity(
               user.id,
               %{
                 provider: @provider,
                 issuer: claims.issuer,
                 subject: claims.subject,
                 email_snapshot: claims.email,
                 email_verified: true
               },
               repo: Repo
             ) do
          {:ok, identity} -> identity
          {:error, reason} -> Repo.rollback(reason)
        end
    end
  end

  defp identity_for_update(issuer, subject) do
    Repo.one(
      from(identity in Identity,
        where:
          identity.provider == @provider and identity.issuer == ^issuer and
            identity.subject == ^subject,
        lock: "FOR UPDATE"
      )
    )
  end

  defp user_for_update!(user_id) do
    case Repo.one(from(user in User, where: user.id == ^user_id, lock: "FOR UPDATE")) do
      %User{} = user -> user
      nil -> Repo.rollback(:not_found)
    end
  end

  defp require_active!(%User{status: "active"}), do: :ok
  defp require_active!(%User{}), do: Repo.rollback(:disabled)

  defp lock_identity!(issuer, subject) do
    key = "afk_id:" <> issuer <> ":" <> subject

    Ecto.Adapters.SQL.query!(
      Repo,
      "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
      [key]
    )

    :ok
  end

  defp serializable_transaction(fun, attempts_left \\ @serializable_transaction_attempts) do
    Repo.transaction(fn ->
      Ecto.Adapters.SQL.query!(Repo, "SET TRANSACTION ISOLATION LEVEL SERIALIZABLE", [])
      fun.()
    end)
  rescue
    error in Postgrex.Error ->
      if match?(%{postgres: %{code: :serialization_failure}}, error) and attempts_left > 1 do
        serializable_transaction(fun, attempts_left - 1)
      else
        reraise error, __STACKTRACE__
      end
  end

  defp record_registration(:created, %User{} = user, attrs) do
    Comma.Analytics.registered(user.id, attrs)
    :ok
  end

  defp record_registration(_creation, _user, _attrs), do: :ok

  defp issue_session(%User{} = user, %Identity{} = identity, attrs) do
    SessionIssuer.issue(
      user,
      Keyword.merge(
        [auth_method: @provider, login_identity_id: identity.id],
        SessionClientMetadata.options(attrs)
      )
    )
  end

  defp ensure_workspace_bootstrap(user_id) do
    case WorkspaceBootstrap.ensure_default(user_id) do
      {:ok, bootstrap} ->
        {:ok, bootstrap}

      {:error, :disabled} ->
        {:error, :disabled}

      {:error, reason} ->
        Logger.warning("AFK ID workspace bootstrap failed", reason: safe_reason(reason))
        {:error, :workspace_unavailable}
    end
  end

  defp attach_workspace_bootstrap(session, bootstrap),
    do: Map.put(session, "workspace_bootstrap", bootstrap)

  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason(_reason), do: "unexpected"

  defp control_chars?(str), do: Regex.match?(~r/[\x00-\x1F\x7F]/, str)

  defp trim_nonempty(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_nonempty(_value), do: nil

  defp value(map, key), do: Map.get(map, key, Map.get(map, String.to_atom(key)))
end
