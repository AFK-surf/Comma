defmodule Comma.GoogleAuth do
  @moduledoc "Google social login, exact-email convergence, and conditional OTP account linking."

  import Ecto.Query

  alias Comma.Accounts.{Identity, Repository, SessionClientMetadata, SessionIssuer, User}
  alias Comma.Auth.{GoogleClaims, GoogleEmailAuthority, GoogleLoginAttempts, Registration}
  alias Comma.{AuthChallenges, Repo}
  alias CommaProduct.Telemetry

  @max_credential_bytes 16_384
  @max_authorization_code_bytes 16_384
  @pkce_verifier ~r/\A[A-Za-z0-9._~-]{43,128}\z/
  @desktop_redirect_uri ~r/\Ahttp:\/\/127\.0\.0\.1:([1-9][0-9]{0,4})\/oauth2\/callback\z/
  @serializable_transaction_attempts 3

  @spec start_attempt(map()) :: {:ok, map()} | {:error, term()}
  def start_attempt(attrs \\ %{}) when is_map(attrs) do
    GoogleLoginAttempts.create(trim(value(attrs, "platform")) || "web", attrs)
  end

  @spec complete(map()) :: {:ok, map()} | {:error, term()}
  def complete(attrs) when is_map(attrs) do
    with {:ok, platform} <- google_completion_platform(attrs),
         {:ok, attempt} <- GoogleLoginAttempts.consume(attrs, platform),
         {:ok, raw_claims} <- verified_claims(attempt, attrs) do
      complete_verified(raw_claims, attempt["platform"], attrs)
    else
      {:error, _reason} = error -> error
    end
  end

  def complete(_attrs), do: {:error, :invalid_google_credential}

  @doc """
  Completes the hosted IdP login page's server-side Google redirect
  (`CommaWeb.OauthIdpLogin`). The caller owns the one-time state, nonce,
  and PKCE verifier; this exchanges the code with the web client's secret
  and then resolves the account exactly as `complete/1` does: an existing
  email links at once only when Google is its authority
  (`Comma.Auth.GoogleEmailAuthority`), otherwise after the mailbox OTP.
  """
  @spec complete_hosted(map()) :: {:ok, map()} | {:error, term()} | {:challenge, term(), map()}
  def complete_hosted(attrs) when is_map(attrs) do
    with {:ok, client_id, client_secret} <- hosted_client(),
         code when is_binary(code) and code != "" <- trim(value(attrs, "authorization_code")),
         true <- bounded?(code, @max_authorization_code_bytes),
         {:ok, raw_claims} <-
           adapter().exchange_authorization_code(code,
             client_id: client_id,
             client_secret: client_secret,
             nonce: trim(value(attrs, "nonce")),
             pkce_verifier: trim(value(attrs, "code_verifier")),
             platform: "web",
             redirect_uri: trim(value(attrs, "redirect_uri"))
           ) do
      complete_verified(raw_claims, "web", attrs)
    else
      {:error, _reason} = error -> error
      _invalid -> {:error, :invalid_google_credential}
    end
  end

  @doc "The web client id and secret for `complete_hosted/1`, when both are configured."
  @spec hosted_client() :: {:ok, String.t(), String.t()} | {:error, :google_not_configured}
  def hosted_client do
    with id when is_binary(id) and id != "" <- trim(google_config()[:web_client_id]),
         secret when is_binary(secret) and secret != "" <-
           trim(google_config()[:web_client_secret]) do
      {:ok, id, secret}
    else
      _missing -> {:error, :google_not_configured}
    end
  end

  defp complete_verified(raw_claims, platform, attrs) do
    with {:ok, claims} <- GoogleClaims.from_verified(raw_claims),
         {:ok, outcome} <-
           resolve_claims(claims, not Registration.required?(platform, attrs)) do
      case outcome do
        :registration_required ->
          Registration.start("google", registration_claims(claims), claims.email, platform, attrs)

        _ ->
          finish(outcome, claims, attrs)
      end
    end
  end

  defp verified_claims(%{"platform" => platform} = attempt, attrs)
       when platform in ["web", "ios"] do
    adapter().verify_id_token(trim(value(attrs, "credential")),
      client_id: attempt["client_id"],
      nonce: attempt["nonce"],
      platform: platform
    )
  end

  defp verified_claims(%{"platform" => "android"} = attempt, attrs) do
    authorized_parties = GoogleLoginAttempts.android_client_ids()

    with {:ok, claims} <-
           adapter().verify_id_token(trim(value(attrs, "credential")),
             authorized_parties: authorized_parties,
             client_id: attempt["client_id"],
             nonce: attempt["nonce"],
             platform: "android"
           ) do
      # Credential Manager sets azp to the Android client; require it explicitly.
      if claims["azp"] in authorized_parties,
        do: {:ok, claims},
        else: {:error, :invalid_google_credential}
    end
  end

  defp verified_claims(%{"platform" => "electron"} = attempt, attrs) do
    started_at = SystemsClock.monotonic_time()

    result =
      adapter().exchange_authorization_code(trim(value(attrs, "authorization_code")),
        client_id: attempt["client_id"],
        client_secret: google_config()[:electron_client_secret],
        nonce: attempt["nonce"],
        pkce_verifier: trim(value(attrs, "code_verifier")),
        platform: "electron",
        redirect_uri: trim(value(attrs, "redirect_uri"))
      )

    Telemetry.emit_operation(
      :google_desktop_exchange,
      exchange_outcome(result),
      SystemsClock.monotonic_time() - started_at
    )

    result
  end

  defp verified_claims(_attempt, _attrs), do: {:error, :invalid_google_credential}

  defp exchange_outcome({:ok, _claims}), do: :ok
  defp exchange_outcome({:error, :invalid_google_credential}), do: :rejected
  defp exchange_outcome({:error, :google_provider_unavailable}), do: :unavailable
  defp exchange_outcome(_other), do: :error

  defp google_completion_platform(attrs) do
    credential = trim(value(attrs, "credential")) || ""
    authorization_code = trim(value(attrs, "authorization_code")) || ""
    code_verifier = trim(value(attrs, "code_verifier")) || ""
    redirect_uri = trim(value(attrs, "redirect_uri")) || ""

    web? = valid_credential?(credential)

    electron? =
      bounded?(authorization_code, @max_authorization_code_bytes) and
        Regex.match?(@pkce_verifier, code_verifier) and valid_desktop_redirect?(redirect_uri)

    case {web?, electron?} do
      {true, false} -> {:ok, credential_platform(attrs)}
      {false, true} -> {:ok, "electron"}
      _invalid_or_ambiguous -> {:error, :invalid_google_credential}
    end
  end

  # ID-token clients share completion. The stored attempt still verifies the platform and audience.
  defp credential_platform(attrs) do
    case trim(value(attrs, "attempt_id")) do
      "gla_android_" <> _ -> "android"
      "gla_ios_" <> _ -> "ios"
      _ -> "web"
    end
  end

  defp valid_desktop_redirect?(redirect_uri) do
    case Regex.run(@desktop_redirect_uri, redirect_uri, capture: :all_but_first) do
      [port] ->
        case Integer.parse(port) do
          {parsed, ""} -> parsed <= 65_535
          _other -> false
        end

      _other ->
        false
    end
  end

  defp bounded?(value, maximum) when is_binary(value),
    do: value != "" and byte_size(value) <= maximum

  defp bounded?(_value, _maximum), do: false

  @spec verify_link(map()) :: {:ok, map()} | {:error, term()}
  def verify_link(attrs) when is_map(attrs) do
    with {:ok, state} <- AuthChallenges.verify_google_link_challenge(attrs),
         {:ok, claims} <- GoogleClaims.from_link_state(state),
         {:ok, user} <- link_after_otp(state["user_id"], state["email"], claims) do
      issue_session(user, state)
    end
  end

  def verify_link(_attrs), do: {:error, :invalid_verification_code}

  @doc false
  def finish_registration(state, attrs) do
    with {:ok, claims} <- GoogleClaims.from_verified(state),
         {:ok, outcome} <- resolve_claims(claims, true) do
      finish(outcome, claims, attrs)
    end
  end

  defp registration_claims(claims) do
    %{
      "iss" => claims.issuer,
      "sub" => claims.subject,
      "email" => claims.email,
      "email_verified" => claims.email_verified,
      # JSON false preserves the conservative invalid hosted-domain state.
      "hd" => if(claims.hosted_domain == :invalid, do: false, else: claims.hosted_domain),
      "name" => claims.name
    }
  end

  defp resolve_claims(%GoogleClaims{} = claims, allow_create) do
    serializable_transaction(fn ->
      lock_identity_key!(claims)

      case identity_for_update(claims) do
        %Identity{} = identity -> resolve_returning_identity(identity, claims)
        nil -> resolve_first_identity(claims, allow_create)
      end
    end)
    |> normalize_transaction()
  end

  defp resolve_returning_identity(identity, claims) do
    user = user_for_update!(identity.user_id)
    require_active!(user)

    case Repository.update_identity_metadata(identity, metadata_updates(claims), repo: Repo) do
      {:ok, _identity} -> {:signed_in, user}
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp resolve_first_identity(%GoogleClaims{email: nil}, _allow_create),
    do: Repo.rollback(:invalid_google_identity)

  defp resolve_first_identity(%GoogleClaims{email: email} = claims, allow_create) do
    case Repo.one(from(user in User, where: user.email == ^email, lock: "FOR UPDATE")) do
      %User{} = user ->
        require_active!(user)

        case GoogleEmailAuthority.classify(claims) do
          :authoritative -> {:signed_in, link_identity_locked!(user, claims)}
          :requires_otp -> {:otp_required, user}
        end

      nil ->
        if claims.email_verified == true do
          cond do
            not signup_allowed?() -> Repo.rollback(:signup_disabled)
            not allow_create -> :registration_required
            true -> create_user_locked!(claims)
          end
        else
          Repo.rollback(:invalid_google_identity)
        end
    end
  end

  # The same switch as email login (`AuthChallenges`): with
  # `auto_create_users: false` a provider login creates no account.
  defp signup_allowed?,
    do: get_in(SystemsRuntime.get_env(:comma_core, :auth, []), [:auto_create_users]) != false

  defp create_user_locked!(claims) do
    case Repository.ensure_user_by_email(
           claims.email,
           %{name: claims.name, email_verified: true},
           repo: Repo
         ) do
      {:ok, user, creation} ->
        user = user_for_update!(user.id)
        {:signed_in, link_identity_locked!(user, claims), creation}

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp link_after_otp(user_id, expected_email, claims)
       when is_binary(user_id) and is_binary(expected_email) do
    serializable_transaction(fn ->
      lock_identity_key!(claims)
      user = user_for_update!(user_id)
      require_active!(user)

      if user.email != expected_email or claims.email != expected_email do
        Repo.rollback(:google_link_changed)
      end

      link_identity_locked!(user, claims)
    end)
    |> normalize_transaction()
  end

  defp link_after_otp(_user_id, _expected_email, _claims),
    do: {:error, :invalid_google_identity}

  defp link_identity_locked!(%User{} = user, %GoogleClaims{} = claims) do
    case identity_for_update(claims) do
      %Identity{user_id: user_id} = identity when user_id == user.id ->
        update_identity!(identity, claims)
        user

      %Identity{} ->
        Repo.rollback(:identity_conflict)

      nil ->
        case Repo.one(
               from(identity in Identity,
                 where: identity.user_id == ^user.id and identity.provider == "google",
                 lock: "FOR UPDATE"
               )
             ) do
          %Identity{subject: subject, issuer: issuer} = identity
          when subject == claims.subject and issuer == claims.issuer ->
            update_identity!(identity, claims)
            user

          %Identity{} ->
            Repo.rollback(:provider_already_linked)

          nil ->
            case Repository.ensure_identity(user.id, GoogleClaims.identity_attrs(claims),
                   repo: Repo
                 ) do
              {:ok, _identity} -> user
              {:error, reason} -> Repo.rollback(reason)
            end
        end
    end
  end

  defp update_identity!(identity, claims) do
    case Repository.update_identity_metadata(identity, metadata_updates(claims), repo: Repo) do
      {:ok, updated} -> updated
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp metadata_updates(claims) do
    %{last_authenticated_at: SystemsClock.utc_now()}
    |> maybe_put(:email_snapshot, claims.email, &is_binary/1)
    |> maybe_put(:email_verified, claims.email_verified, &is_boolean/1)
    |> maybe_put_hosted_domain(claims.hosted_domain)
  end

  defp maybe_put_hosted_domain(attrs, value) when is_binary(value),
    do: Map.put(attrs, :hosted_domain, value)

  defp maybe_put_hosted_domain(attrs, nil), do: Map.put(attrs, :hosted_domain, nil)
  defp maybe_put_hosted_domain(attrs, :invalid), do: attrs

  defp maybe_put(attrs, key, value, predicate) do
    if predicate.(value), do: Map.put(attrs, key, value), else: attrs
  end

  defp identity_for_update(claims) do
    Repo.one(
      from(identity in Identity,
        where:
          identity.provider == "google" and identity.issuer == ^claims.issuer and
            identity.subject == ^claims.subject,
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

  defp lock_identity_key!(claims) do
    key = "google:" <> claims.issuer <> ":" <> claims.subject

    Ecto.Adapters.SQL.query!(
      Repo,
      "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
      [key]
    )

    :ok
  end

  defp serializable_transaction(fun, attempts_left \\ @serializable_transaction_attempts) do
    Repo.transaction(fn ->
      Ecto.Adapters.SQL.query!(
        Repo,
        "SET TRANSACTION ISOLATION LEVEL SERIALIZABLE",
        []
      )

      fun.()
    end)
  rescue
    error in Postgrex.Error ->
      if serialization_failure?(error) and attempts_left > 1 do
        serializable_transaction(fun, attempts_left - 1)
      else
        reraise error, __STACKTRACE__
      end
  end

  defp serialization_failure?(%Postgrex.Error{postgres: %{code: :serialization_failure}}),
    do: true

  defp serialization_failure?(_error), do: false

  defp finish({:signed_in, %User{} = user}, _claims, attrs), do: issue_session(user, attrs)

  defp finish({:signed_in, %User{} = user, creation}, _claims, attrs) do
    # The account and identity transaction has committed before capture.
    if creation == :created, do: Comma.Analytics.registered(user.id, attrs)
    issue_session(user, attrs)
  end

  defp finish({:otp_required, %User{} = user}, claims, attrs) do
    claims
    |> GoogleClaims.link_state(user.id)
    |> Map.put("request_locale", value(attrs, "request_locale"))
    |> Map.put("remote_ip", trim(value(attrs, "remote_ip")) || "unknown")
    |> Map.merge(SessionClientMetadata.attributes(attrs))
    |> AuthChallenges.request_google_link_verification()
  end

  defp issue_session(%User{} = user, attrs) do
    SessionIssuer.issue(
      user,
      Keyword.merge(
        [auth_method: "google"],
        SessionClientMetadata.options(attrs)
      )
    )
  end

  defp normalize_transaction({:ok, result}), do: {:ok, result}
  defp normalize_transaction({:error, reason}), do: {:error, reason}

  defp adapter do
    google_config()[:adapter] || Comma.Auth.GoogleAdapter.Oidcc
  end

  defp google_config, do: SystemsRuntime.get_env(:comma_core, :google_auth, [])

  defp valid_credential?(credential),
    do:
      is_binary(credential) and credential != "" and
        byte_size(credential) <= @max_credential_bytes

  defp value(map, key), do: Map.get(map, key, Map.get(map, String.to_atom(key)))
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(_value), do: nil
end
