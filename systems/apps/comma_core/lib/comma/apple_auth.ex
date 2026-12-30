defmodule Comma.AppleAuth do
  @moduledoc """
  Apple subject login through existing Login Identity and Auth Session owners.

  Apple's signed issuer/subject identifies the account, never a submitted
  email. A first login matching an existing account requires that account's
  email OTP before linking. This prevents account takeover by email reuse.
  """
  import Ecto.Query
  alias Comma.Accounts.{Email, Identity, Repository, SessionClientMetadata, SessionIssuer, User}
  alias Comma.Auth.{AppleToken, OneTimeCredentials, Registration}
  alias Comma.{AuthChallenges, Repo}

  @issuer "https://appleid.apple.com"
  @purpose "apple_attempt"
  @token_url "https://appleid.apple.com/auth/token"
  @client_secret_ttl_seconds 300
  @max_token_response_bytes 16_384

  def start_attempt(attrs \\ %{}) do
    with {:ok, client_id} <- client_id(),
         nonce =
           :crypto.hash(:sha256, SystemsRuntime.Proc.random_bytes(32))
           |> Base.encode16(case: :lower),
         {:ok, grant} <-
           OneTimeCredentials.issue(
             @purpose,
             %{
               "client_id" => client_id,
               "nonce" => nonce,
               "issued_at" => SystemsClock.system_time(:second)
             },
             300,
             attrs["remote_ip"] || "unknown"
           ) do
      {:ok,
       %{
         "attempt_id" => grant.id <> "." <> grant.secret,
         "nonce" => nonce,
         "client_id" => client_id,
         "expires_at" => grant.expires_at
       }}
    end
  end

  def complete(attrs) when is_map(attrs) do
    with {:ok, client_id} <- client_id(),
         [id, secret] <- split_attempt(attrs["attempt_id"]),
         {:ok, attempt} <- OneTimeCredentials.consume(@purpose, id, secret),
         true <- attempt["client_id"] == client_id,
         {:ok, claims} <- AppleToken.verify(attrs["identity_token"], attempt),
         {:ok, outcome} <-
           transaction(fn -> resolve_claims(claims, not Registration.required?("ios", attrs)) end) do
      finish(outcome, claims, attrs, "ios")
    else
      {:error, :invalid_one_time_credential} -> {:error, :invalid_apple_attempt}
      {:error, _} = error -> error
      _ -> {:error, :invalid_apple_attempt}
    end
  end

  def complete(_attrs), do: {:error, :invalid_apple_credential}

  @doc """
  True when the Sign in with Apple web Services ID and its signing key are
  configured, so the hosted IdP login page (`CommaWeb.OauthIdpLogin`) can
  offer Apple.
  """
  def web_configured?, do: match?({:ok, _config}, web_config())

  @doc "The web Services ID used as `client_id` and as the expected ID-token audience."
  def web_client_id do
    with {:ok, config} <- web_config(), do: {:ok, config.client_id}
  end

  @doc """
  Completes the hosted IdP login page's Apple redirect. The caller owns the
  one-time state and passes the `nonce` and `issued_at` it bound to it.
  The code is exchanged with a short-lived ES256 client secret; the
  returned ID token is verified by `AppleToken.verify/2` with the web
  Services ID as audience, and the account resolves exactly as `complete/1`
  does: a first login whose email matches an existing account returns the
  mailbox OTP challenge and links nothing.
  """
  def complete_web(attrs) when is_map(attrs) do
    with {:ok, config} <- web_config(),
         {:ok, id_token} <- exchange_web_code(config, attrs["code"], attrs["redirect_uri"]),
         {:ok, claims} <-
           AppleToken.verify(id_token, %{
             "client_id" => config.client_id,
             "nonce" => attrs["nonce"],
             "issued_at" => attrs["issued_at"]
           }),
         {:ok, outcome} <-
           transaction(fn -> resolve_claims(claims, not Registration.required?("web", attrs)) end) do
      finish(outcome, claims, attrs, "web")
    end
  end

  def complete_web(_attrs), do: {:error, :invalid_apple_credential}

  defp exchange_web_code(config, code, redirect_uri)
       when is_binary(code) and byte_size(code) in 1..4_096 and is_binary(redirect_uri) do
    with {:ok, client_secret} <- web_client_secret(config) do
      opts = SystemsRuntime.get_env(:comma_core, :apple_auth, [])[:request_options] || []

      case Req.post(
             @token_url,
             Keyword.merge(opts,
               form: [
                 client_id: config.client_id,
                 client_secret: client_secret,
                 code: code,
                 grant_type: "authorization_code",
                 redirect_uri: redirect_uri
               ],
               connect_options: [timeout: 5_000],
               receive_timeout: 5_000,
               retry: false,
               redirect: false,
               decode_body: false
             )
           ) do
        {:ok, %{status: 200, body: body}}
        when is_binary(body) and byte_size(body) <= @max_token_response_bytes ->
          case Jason.decode(body) do
            {:ok, %{"id_token" => id_token}} when is_binary(id_token) -> {:ok, id_token}
            _other -> {:error, :invalid_apple_credential}
          end

        {:ok, %{status: status}} when status in 400..499 ->
          {:error, :invalid_apple_credential}

        _unavailable ->
          {:error, :apple_provider_unavailable}
      end
    end
  rescue
    _error -> {:error, :apple_provider_unavailable}
  end

  defp exchange_web_code(_config, _code, _redirect_uri), do: {:error, :invalid_apple_credential}

  # Apple's client secret is an ES256 JWT signed by the team's key; it is
  # minted per exchange and lives for five minutes.
  defp web_client_secret(config) do
    now = SystemsClock.system_time(:second)

    jwk = JOSE.JWK.from_pem(config.private_key)

    {_alg, secret} =
      jwk
      |> JOSE.JWT.sign(%{"alg" => "ES256", "kid" => config.key_id}, %{
        "iss" => config.team_id,
        "iat" => now,
        "exp" => now + @client_secret_ttl_seconds,
        "aud" => @issuer,
        "sub" => config.client_id
      })
      |> JOSE.JWS.compact()

    {:ok, secret}
  rescue
    _error -> {:error, :apple_not_configured}
  end

  defp web_config do
    config = SystemsRuntime.get_env(:comma_core, :apple_auth, [])

    values =
      for key <- [:web_client_id, :team_id, :key_id, :private_key],
          into: %{},
          do: {key, config[key]}

    if Enum.all?(values, fn {_key, value} -> is_binary(value) and byte_size(value) in 1..8_192 end) do
      {:ok,
       %{
         client_id: values.web_client_id,
         team_id: values.team_id,
         key_id: values.key_id,
         private_key: values.private_key
       }}
    else
      {:error, :apple_not_configured}
    end
  end

  def verify_link(attrs) do
    with {:ok, state} <- AuthChallenges.verify_apple_link_challenge(attrs),
         {:ok, {user, identity}} <-
           transaction(fn ->
             lock_identity!(state["subject"])

             user =
               Repo.one(
                 from(user in User, where: user.id == ^state["user_id"], lock: "FOR UPDATE")
               )

             require_active!(user)
             if user.email != state["email"], do: Repo.rollback(:apple_link_changed)
             identity = link_identity!(user, state["subject"], state["email"])
             {user, identity}
           end) do
      issue_session(user, identity, state)
    end
  end

  @doc false
  def finish_registration(claims, attrs) do
    with {:ok, outcome} <- transaction(fn -> resolve_claims(claims, true) end) do
      finish(outcome, claims, attrs, "ios")
    end
  end

  defp finish(outcome, claims, attrs, platform) do
    case outcome do
      {:registration_required, email} ->
        Registration.start(
          "apple",
          %{"sub" => claims["sub"], "email" => email, "email_verified" => true},
          email,
          platform,
          attrs
        )

      {%User{} = user, identity, creation} ->
        # The account and identity transaction has committed before capture.
        if creation == :created, do: Comma.Analytics.registered(user.id, attrs)
        issue_session(user, identity, attrs)

      {user, identity} ->
        issue_session(user, identity, attrs)

      {:otp, user, email} ->
        AuthChallenges.request_apple_link_verification(
          %{
            "user_id" => user.id,
            "issuer" => @issuer,
            "subject" => claims["sub"],
            "email" => email,
            "email_verified" => true,
            "request_locale" => attrs["request_locale"],
            "remote_ip" => attrs["remote_ip"] || "unknown"
          }
          |> Map.merge(SessionClientMetadata.attributes(attrs))
        )
    end
  end

  defp resolve_claims(claims, allow_create) do
    lock_identity!(claims["sub"])

    email =
      case Email.normalize(claims["email"]) do
        {:ok, value} -> value
        _ -> nil
      end

    case identity_for_update(claims["sub"]) do
      %Identity{disabled_at: nil} = identity ->
        user =
          Repo.one(from(user in User, where: user.id == ^identity.user_id, lock: "FOR UPDATE"))

        require_active!(user)
        updates = %{last_authenticated_at: SystemsClock.utc_now()}

        updates =
          if email != nil and claims["email_verified"] in [true, "true"],
            do: Map.merge(updates, %{email_snapshot: email, email_verified: true}),
            else: updates

        {:ok, identity} = Repository.update_identity_metadata(identity, updates)
        {user, identity}

      %Identity{} ->
        Repo.rollback(:disabled)

      nil ->
        if email == nil or claims["email_verified"] not in [true, "true"],
          do: Repo.rollback(:apple_email_required)

        case Repo.one(from(user in User, where: user.email == ^email, lock: "FOR UPDATE")) do
          %User{} = user ->
            require_active!(user)
            {:otp, user, email}

          nil ->
            # The same switch as email login (`AuthChallenges`).
            if get_in(SystemsRuntime.get_env(:comma_core, :auth, []), [:auto_create_users]) ==
                 false,
               do: Repo.rollback(:signup_disabled)

            if not allow_create do
              {:registration_required, email}
            else
              {:ok, user, creation} =
                Repository.ensure_user_by_email(email, %{email_verified: true})

              require_active!(user)
              {user, link_identity!(user, claims["sub"], email), creation}
            end
        end
    end
  end

  defp link_identity!(user, subject, email) do
    case identity_for_update(subject) do
      %Identity{user_id: user_id, disabled_at: nil} = identity when user_id == user.id ->
        identity

      %Identity{} ->
        Repo.rollback(:identity_conflict)

      nil ->
        case Repo.get_by(Identity, user_id: user.id, provider: "apple") do
          nil ->
            case Repository.ensure_identity(user.id, %{
                   provider: "apple",
                   issuer: @issuer,
                   subject: subject,
                   email_snapshot: email,
                   email_verified: true
                 }) do
              {:ok, identity} -> identity
              {:error, reason} -> Repo.rollback(reason)
            end

          _ ->
            Repo.rollback(:provider_already_linked)
        end
    end
  end

  defp identity_for_update(subject),
    do:
      Repo.one(
        from(identity in Identity,
          where:
            identity.provider == "apple" and identity.issuer == @issuer and
              identity.subject == ^subject,
          lock: "FOR UPDATE"
        )
      )

  defp lock_identity!(subject),
    do:
      Ecto.Adapters.SQL.query!(Repo, "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
        "apple:" <> subject
      ])

  defp transaction(fun, attempts \\ 3) do
    Repo.transaction(fn ->
      Ecto.Adapters.SQL.query!(Repo, "SET TRANSACTION ISOLATION LEVEL SERIALIZABLE", [])
      fun.()
    end)
  rescue
    error in Postgrex.Error ->
      if match?(%{postgres: %{code: :serialization_failure}}, error) and attempts > 1,
        do: transaction(fun, attempts - 1),
        else: reraise(error, __STACKTRACE__)
  end

  defp issue_session(user, identity, attrs),
    do:
      SessionIssuer.issue(
        user,
        Keyword.merge(
          [auth_method: "apple", login_identity_id: identity.id],
          SessionClientMetadata.options(attrs)
        )
      )

  defp require_active!(%User{status: "active"}), do: :ok
  defp require_active!(_), do: Repo.rollback(:disabled)

  defp client_id do
    case SystemsRuntime.get_env(:comma_core, :apple_auth, [])[:client_id] do
      id when is_binary(id) and byte_size(id) in 1..500 -> {:ok, id}
      _ -> {:error, :apple_not_configured}
    end
  end

  defp split_attempt(value) when is_binary(value) and byte_size(value) <= 200,
    do: String.split(value, ".", parts: 2)

  defp split_attempt(_), do: []
end
