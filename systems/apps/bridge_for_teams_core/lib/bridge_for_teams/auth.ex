defmodule BridgeForTeams.Auth do
  @moduledoc """
  Authentication facade (design §7): organization SSO, JIT user/membership
  provisioning, Postgres-backed sessions, and API-key auth for programmatic org
  access.

  Generic OIDC keeps the existing authorization-code + PKCE flow and verified
  email-domain admission. Feishu uses a provider-aware flow because Feishu users
  often have no email address; the durable key is an org-scoped Feishu subject
  recorded in `org_sso_identities`, with mobile/email stored only as profile
  attributes. Lark is a provider of its own with the same shape: an org-scoped
  Lark subject, and App ID and App Secret stored on the org's SSO connection.

  Provider implementations are resolved via `BridgeForTeams.Auth.OIDC.impl/0`,
  `BridgeForTeams.Auth.Feishu.impl/0` and `BridgeForTeams.Auth.Lark.impl/0`.
  The per-org IdP config lives in
  `org_sso_connections`; the stored client secret is handed to the provider
  as-is (no encryption at rest).
  """
  import Ecto.Query
  require Logger

  alias BridgeForTeams.Auth.{Feishu, Lark, OIDC, Sessions}
  alias BridgeForTeams.{Observability, Repo}

  alias BridgeForTeams.Schema.{
    ApiKey,
    AuthSession,
    MacMiniInstallCode,
    OrgMembership,
    OrgSsoConnection,
    OrgSsoIdentity,
    User
  }

  @doc """
  Build the IdP authorization-code + PKCE redirect URL for an org's SSO
  connection. Returns the URL plus the state/verifier to stash for the callback.
  """
  @spec authorize_url(org_id :: Ecto.UUID.t(), opts :: keyword()) ::
          {:ok, %{url: String.t(), state: String.t(), code_verifier: String.t()}}
          | {:error, term()}
  def authorize_url(org_id, opts \\ []) do
    with {:ok, conn} <- sso_connection(org_id),
         {:ok, sso} <- to_sso(conn) do
      authorize_with_provider(conn, sso, opts)
    end
  end

  @doc """
  Handle the OIDC callback: exchange `code` (+ PKCE verifier), verify the
  id_token, JIT-provision the user/membership, and create a session. Returns the
  user and the opaque session token to set as a cookie/bearer.

  `params` must carry `"code"`; `opts` must carry `:code_verifier` (the value
  stashed by `authorize_url/2`). `opts[:device]` is recorded on the session.
  """
  @spec callback(org_id :: Ecto.UUID.t(), params :: map(), opts :: keyword()) ::
          {:ok, %{user: User.t(), token: String.t(), session: AuthSession.t()}}
          | {:error, term()}
  def callback(org_id, params, opts \\ []) do
    result =
      do_callback(org_id, params, opts)

    case result do
      {:ok, _session} ->
        result

      {:error, reason} ->
        record_sso_login_failure(org_id, reason, Keyword.put_new(opts, :stage, "callback"))
        result
    end
  end

  @doc """
  Record a redacted SSO/OAuth login runtime failure for Operations.

  This stores only org-scoped, low-sensitive facts. Authorization codes,
  provider tokens, IdP profiles, email addresses, phone numbers, and provider
  subjects must stay out of the event evidence.
  """
  @spec record_sso_login_failure(Ecto.UUID.t() | nil, term(), keyword()) :: :ok
  def record_sso_login_failure(org_id, reason, opts \\ [])

  def record_sso_login_failure(org_id, reason, opts) when is_binary(org_id) do
    scope = sso_login_failure_scope(org_id)
    reason_class = auth_reason_class(reason)
    request_id = Keyword.get(opts, :request_id) || SystemsRuntime.Proc.uuid()
    stage = Keyword.get(opts, :stage, "callback")

    case Observability.create_event(%{
           org_id: org_id,
           domain: "sso",
           resource_type: scope.resource_type,
           resource_id: scope.resource_id,
           source: "bft.dashboard",
           event_type: "sso.login.failed",
           severity: auth_failure_severity(reason_class),
           status: "failed",
           reason_class: reason_class,
           summary: "SSO login failed",
           evidence:
             auth_login_failure_evidence(scope.provider, stage, request_id, reason_class, reason),
           correlation_id: request_id,
           occurred_at: Keyword.get(opts, :occurred_at, SystemsClock.utc_now())
         }) do
      {:ok, _event} ->
        :ok

      {:error, event_reason} ->
        Logger.warning("sso_login_failure_observability_failed reason=#{inspect(event_reason)}")
        :ok
    end
  end

  def record_sso_login_failure(_org_id, _reason, _opts), do: :ok

  defp do_callback(org_id, params, opts) do
    with {:ok, conn} <- sso_connection(org_id),
         {:ok, sso} <- to_sso(conn),
         {:ok, code} <- fetch_param(params, "code"),
         {:ok, user} <- callback_with_provider(conn, sso, code, params, opts),
         {:ok, %{token: token, session: session}} <-
           Sessions.create(
             user,
             opts |> Keyword.take([:device, :ttl_seconds]) |> Keyword.put(:sso_org_id, org_id)
           ) do
      {:ok, %{user: user, token: token, session: session}}
    end
  end

  defp callback_with_provider(
         %OrgSsoConnection{provider: "feishu"} = conn,
         sso,
         _code,
         params,
         opts
       ) do
    with provider = Feishu.impl(),
         {:ok, identity} <- provider.fetch_identity(sso, params, opts) do
      provision_from_feishu_identity(conn, identity, Keyword.put_new(opts, :audit, true))
    end
  end

  defp callback_with_provider(
         %OrgSsoConnection{provider: "lark"} = conn,
         sso,
         _code,
         params,
         opts
       ) do
    with {:ok, identity} <- Lark.impl().fetch_identity(sso, params, opts) do
      provision_from_lark_identity(conn, identity, Keyword.put_new(opts, :audit, true))
    end
  end

  defp callback_with_provider(%OrgSsoConnection{} = conn, sso, code, _params, opts) do
    with {:ok, verifier} <- fetch_verifier(opts),
         provider = OIDC.impl(),
         {:ok, tokens} <- provider.exchange_code(sso, code, verifier, opts),
         {:ok, id_token} <- fetch_id_token(tokens),
         {:ok, claims} <- provider.verify_id_token(sso, id_token) do
      provision_from_claims(conn, claims, Keyword.put_new(opts, :audit, true))
    end
  end

  @doc "Authenticate a request by session token. The web Auth plug uses this."
  @spec authenticate_session(token :: String.t()) :: {:ok, User.t()} | {:error, :unauthenticated}
  def authenticate_session(token) when is_binary(token) do
    with {:ok, %AuthSession{user_id: user_id}} <- Sessions.fetch(token),
         %User{} = user <- Repo.get(User, user_id),
         "active" <- user.status do
      {:ok, user}
    else
      _ -> {:error, :unauthenticated}
    end
  end

  def authenticate_session(_), do: {:error, :unauthenticated}

  @doc "Authenticate a request by API key. Returns its org, scopes, and bound runner identity."
  @spec authenticate_api_key(key :: String.t()) ::
          {:ok,
           %{
             org_id: Ecto.UUID.t(),
             scopes: [String.t()],
             runner_stable_id: String.t() | nil
           }}
          | {:error, :unauthenticated}
  def authenticate_api_key(key) when is_binary(key) do
    hash = Sessions.hash_token(key)

    case Repo.get_by(ApiKey, key_hash: hash) do
      %ApiKey{revoked_at: nil} = api_key ->
        with {:ok, runner_stable_id} <- runner_stable_id_for_api_key(api_key.id) do
          {:ok,
           %{
             org_id: api_key.org_id,
             scopes: api_key.scopes || [],
             runner_stable_id: runner_stable_id
           }}
        end

      _ ->
        {:error, :unauthenticated}
    end
  end

  def authenticate_api_key(_), do: {:error, :unauthenticated}

  defp runner_stable_id_for_api_key(api_key_id) do
    case Repo.one(
           from(c in MacMiniInstallCode,
             where: c.api_key_id == ^api_key_id,
             order_by: [desc: c.consumed_at],
             limit: 1
           )
         ) do
      %MacMiniInstallCode{runner_stable_id: runner_stable_id}
      when is_binary(runner_stable_id) and runner_stable_id != "" ->
        {:ok, runner_stable_id}

      %MacMiniInstallCode{} ->
        {:error, :unauthenticated}

      nil ->
        {:ok, nil}
    end
  end

  @doc """
  Create an org API key and return the raw token exactly once.

  The database stores only the token hash. Callers that need to show the token
  must do so from this return value; later reads cannot recover it.
  """
  @spec create_api_key(Ecto.UUID.t(), map(), keyword()) ::
          {:ok, %{token: String.t(), api_key: ApiKey.t()}} | {:error, term()}
  def create_api_key(org_id, attrs, opts \\ []) when is_binary(org_id) and is_map(attrs) do
    token = "bft_" <> Sessions.generate_token()

    attrs =
      attrs
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.put("org_id", org_id)
      |> Map.put("key_hash", Sessions.hash_token(token))

    insert_api_key_with_optional_audit(attrs, token, opts)
  end

  defp insert_api_key_with_optional_audit(attrs, token, opts) do
    result =
      if audit_enabled?(opts) do
        Repo.transaction(fn ->
          with {:ok, api_key} <- %ApiKey{} |> ApiKey.changeset(attrs) |> Repo.insert(),
               {:ok, _audit} <- record_api_key_audit("api_key.created", api_key, opts) do
            %{token: token, api_key: api_key}
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end)
      else
        case %ApiKey{} |> ApiKey.changeset(attrs) |> Repo.insert() do
          {:ok, api_key} -> {:ok, %{token: token, api_key: api_key}}
          {:error, changeset} -> {:error, changeset}
        end
      end

    maybe_record_api_key_write_attempt(
      result,
      "api_key.created",
      attrs["org_id"],
      nil,
      attrs,
      opts
    )
  end

  @doc "List org API keys newest first. Raw tokens are never available here."
  @spec list_api_keys(Ecto.UUID.t()) :: [ApiKey.t()]
  def list_api_keys(org_id) do
    Repo.all(
      from k in ApiKey,
        where: k.org_id == ^org_id,
        order_by: [desc: k.created_at]
    )
  end

  @doc "Soft-revoke an org API key."
  @spec revoke_api_key(Ecto.UUID.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, ApiKey.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def revoke_api_key(org_id, key_id, opts \\ []) do
    case Repo.get_by(ApiKey, id: key_id, org_id: org_id) do
      nil ->
        {:error, :not_found}
        |> maybe_record_api_key_write_attempt(
          "api_key.revoked",
          org_id,
          key_id,
          %{},
          opts
        )

      %ApiKey{} = api_key ->
        revoke_api_key_with_optional_audit(api_key, opts)
    end
  end

  defp revoke_api_key_with_optional_audit(%ApiKey{} = api_key, opts) do
    changeset = ApiKey.changeset(api_key, %{revoked_at: SystemsClock.utc_now()})

    result =
      if audit_enabled?(opts) do
        Repo.transaction(fn ->
          with {:ok, revoked} <- Repo.update(changeset),
               {:ok, _audit} <- record_api_key_audit("api_key.revoked", revoked, opts) do
            revoked
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end)
      else
        Repo.update(changeset)
      end

    maybe_record_api_key_write_attempt(
      result,
      "api_key.revoked",
      api_key.org_id,
      api_key.id,
      %{"name" => api_key.name, "scopes" => api_key.scopes || []},
      opts
    )
  end

  @doc """
  Rotate an active org API key.

  The replacement key preserves the old key's scopes, revokes the old key in
  the same transaction, and returns the new raw token exactly once.
  """
  @spec rotate_api_key(Ecto.UUID.t(), Ecto.UUID.t(), map(), keyword()) ::
          {:ok, %{token: String.t(), api_key: ApiKey.t(), revoked_api_key: ApiKey.t()}}
          | {:error, :not_found | :revoked | Ecto.Changeset.t()}
  def rotate_api_key(org_id, key_id, attrs \\ %{}, opts \\ []) do
    result =
      Repo.transaction(fn ->
        case Repo.get_by(ApiKey, id: key_id, org_id: org_id) do
          nil ->
            Repo.rollback(:not_found)

          %ApiKey{revoked_at: %DateTime{}} ->
            Repo.rollback(:revoked)

          %ApiKey{} = old_key ->
            token = "bft_" <> Sessions.generate_token()

            replacement_attrs =
              attrs
              |> Map.new(fn {key, value} -> {to_string(key), value} end)
              |> Map.put_new("name", rotated_api_key_name(old_key))
              |> Map.put("scopes", old_key.scopes || [])
              |> Map.put("org_id", org_id)
              |> Map.put("key_hash", Sessions.hash_token(token))

            with {:ok, replacement} <-
                   %ApiKey{} |> ApiKey.changeset(replacement_attrs) |> Repo.insert(),
                 {:ok, revoked} <-
                   old_key
                   |> ApiKey.changeset(%{revoked_at: SystemsClock.utc_now()})
                   |> Repo.update(),
                 {:ok, _audit} <-
                   maybe_record_api_key_rotation_audit(old_key, replacement, revoked, opts) do
              %{token: token, api_key: replacement, revoked_api_key: revoked}
            else
              {:error, reason} -> Repo.rollback(reason)
            end
        end
      end)

    maybe_record_api_key_write_attempt(result, "api_key.rotated", org_id, key_id, attrs, opts)
  end

  @doc "Revoke a session (logout)."
  @spec logout(token :: String.t()) :: :ok
  def logout(token), do: Sessions.revoke(token)

  # === JIT provisioning (design §7) ===

  @doc """
  Just-in-time provision a user (and org membership) from verified OIDC claims.
  Public so it can be unit-tested directly; `callback/3` is the normal caller.
  """
  @spec provision_from_claims(OrgSsoConnection.t(), map(), keyword()) ::
          {:ok, User.t()} | {:error, term()}
  def provision_from_claims(%OrgSsoConnection{} = conn, claims, opts \\ []) do
    with {:ok, email} <- claim_email(claims),
         {:ok, {canonical_issuer, bound_subject}} <- claim_subject(conn, claims),
         :ok <- check_domain(conn, email) do
      Repo.transaction(fn ->
        with {:ok, user} <-
               upsert_user_for_oidc_identity(conn, email, canonical_issuer, bound_subject, claims),
             {:ok, _membership} <- ensure_org_membership(conn, user, opts) do
          user
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  @doc """
  Just-in-time provision a user and org-scoped SSO identity from Feishu profile
  data. Email is optional and is not used as the durable Feishu login key.
  """
  @spec provision_from_feishu_identity(OrgSsoConnection.t(), map(), keyword()) ::
          {:ok, User.t()} | {:error, term()}

  def provision_from_feishu_identity(conn, identity, opts \\ [])

  def provision_from_feishu_identity(
        %OrgSsoConnection{provider: "feishu"} = conn,
        identity,
        opts
      ) do
    with {:ok, attrs} <- normalize_feishu_identity(identity),
         :ok <- check_feishu_tenant_binding(conn, attrs),
         :ok <- check_feishu_provisioning_policy(conn, attrs) do
      Repo.transaction(fn ->
        user = upsert_user_for_feishu_identity(conn, attrs)

        case ensure_org_membership(conn, user, opts) do
          {:ok, _membership} -> user
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  def provision_from_feishu_identity(%OrgSsoConnection{}, _identity, _opts),
    do: {:error, :not_feishu_sso_connection}

  @doc """
  Just-in-time provision a user and org-scoped SSO identity from a Lark
  profile. The identity has the provider `"lark"`, so it never matches a Feishu
  identity. Email is optional and is not the login key.
  """
  @spec provision_from_lark_identity(OrgSsoConnection.t(), map(), keyword()) ::
          {:ok, User.t()} | {:error, term()}

  def provision_from_lark_identity(conn, identity, opts \\ [])

  def provision_from_lark_identity(%OrgSsoConnection{provider: "lark"} = conn, identity, opts) do
    with {:ok, attrs} <- normalize_lark_identity(identity),
         :ok <- check_lark_tenant_binding(conn, attrs),
         :ok <- check_lark_provisioning_policy(conn, attrs) do
      Repo.transaction(fn ->
        user = upsert_user_for_lark_identity(conn, attrs)

        case ensure_org_membership(conn, user, opts) do
          {:ok, _membership} -> user
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  def provision_from_lark_identity(%OrgSsoConnection{}, _identity, _opts),
    do: {:error, :not_lark_sso_connection}

  # === private ===

  defp sso_connection(org_id) do
    case Repo.get_by(OrgSsoConnection, org_id: org_id) do
      nil -> {:error, :no_sso_connection}
      conn -> {:ok, conn}
    end
  end

  # Translate a stored connection into the provider-facing sso map. A connection
  # without a client secret (public client) simply has a nil secret.
  defp to_sso(%OrgSsoConnection{} = conn) do
    secret =
      case conn.client_secret do
        "" -> nil
        other -> other
      end

    {:ok,
     %{
       org_id: conn.org_id,
       provider: conn.provider || "generic_oidc",
       issuer: conn.issuer,
       client_id: conn.client_id,
       client_secret: secret,
       provider_config: conn.provider_config || %{}
     }}
  end

  defp sso_login_failure_scope(org_id) do
    case sso_connection(org_id) do
      {:ok, %OrgSsoConnection{} = conn} ->
        %{
          provider: conn.provider || "generic_oidc",
          resource_type: "org_sso_connection",
          resource_id: conn.id
        }

      {:error, _reason} ->
        %{
          provider: "unknown",
          resource_type: "organization",
          resource_id: org_id
        }
    end
  end

  defp authorize_with_provider(%OrgSsoConnection{provider: "feishu"}, sso, opts) do
    Feishu.impl().authorize_url(sso, opts)
  end

  defp authorize_with_provider(%OrgSsoConnection{provider: "lark"}, sso, opts) do
    Lark.impl().authorize_url(sso, opts)
  end

  defp authorize_with_provider(%OrgSsoConnection{}, sso, opts) do
    OIDC.impl().authorize_url(sso, opts)
  end

  defp fetch_param(params, key) do
    case Map.get(params, key) || Map.get(params, String.to_atom(key)) do
      nil -> {:error, :missing_code}
      "" -> {:error, :missing_code}
      value -> {:ok, value}
    end
  end

  defp fetch_verifier(opts) do
    case Keyword.get(opts, :code_verifier) do
      nil -> {:error, :missing_code_verifier}
      "" -> {:error, :missing_code_verifier}
      verifier -> {:ok, verifier}
    end
  end

  defp fetch_id_token(tokens) do
    case Map.get(tokens, "id_token") || Map.get(tokens, :id_token) do
      nil -> {:error, :no_id_token}
      id_token -> {:ok, id_token}
    end
  end

  defp auth_login_failure_evidence(provider, stage, request_id, reason_class, reason) do
    %{
      provider: provider,
      stage: stage,
      request_id: request_id,
      reason_class: reason_class,
      status_code: auth_status_code(reason)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp auth_reason_class(%Ecto.Changeset{}), do: "validation_failed"
  defp auth_reason_class({:http, status}) when is_integer(status), do: "provider_http_error"
  defp auth_reason_class({:status, status}) when is_integer(status), do: "provider_http_error"
  defp auth_reason_class({:error, reason}), do: auth_reason_class(reason)
  defp auth_reason_class({reason, _detail}) when is_atom(reason), do: Atom.to_string(reason)

  defp auth_reason_class(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp auth_reason_class(reason) when is_binary(reason) do
    reason = String.downcase(reason)

    cond do
      String.contains?(reason, "timeout") -> "timeout"
      String.contains?(reason, "http") -> "provider_http_error"
      String.contains?(reason, "token") -> "provider_token_error"
      String.contains?(reason, "state") -> "invalid_state"
      true -> "provider_error"
    end
  end

  defp auth_reason_class(_reason), do: "unknown"

  defp auth_failure_severity("invalid_state"), do: "warning"
  defp auth_failure_severity("missing_code"), do: "warning"
  defp auth_failure_severity("missing_code_verifier"), do: "warning"
  defp auth_failure_severity("no_sso_connection"), do: "warning"
  defp auth_failure_severity(_reason_class), do: "error"

  defp auth_status_code({:http, status}) when is_integer(status), do: status
  defp auth_status_code({:status, status}) when is_integer(status), do: status
  defp auth_status_code({:error, reason}), do: auth_status_code(reason)
  defp auth_status_code({_reason, status}) when is_integer(status), do: status
  defp auth_status_code(_reason), do: nil

  defp claim_email(claims) do
    email =
      case claims["email"] || claims[:email] do
        value when is_binary(value) -> String.trim(value)
        _ -> ""
      end

    verified = Map.get(claims, "email_verified", Map.get(claims, :email_verified, false))

    cond do
      email == "" -> {:error, :no_email_claim}
      verified !== true -> {:error, :email_not_verified}
      true -> {:ok, String.downcase(email)}
    end
  end

  defp claim_subject(%OrgSsoConnection{issuer: issuer}, claims) do
    sub =
      case claims["sub"] || claims[:sub] do
        value when is_binary(value) -> String.trim(value)
        _ -> ""
      end

    if sub == "" do
      {:error, :missing_subject}
    else
      canonical_issuer = issuer |> to_string() |> String.trim() |> String.trim_trailing("/")
      {:ok, {canonical_issuer, canonical_issuer <> " " <> sub}}
    end
  end

  defp check_domain(%OrgSsoConnection{allowed_domains: domains}, email)
       when is_list(domains) and domains != [] do
    domain = email |> String.split("@") |> List.last()

    if domain in domains do
      :ok
    else
      {:error, :domain_not_allowed}
    end
  end

  defp check_domain(_conn, _email), do: :ok

  defp upsert_user_for_oidc_identity(
         %OrgSsoConnection{org_id: org_id},
         email,
         canonical_issuer,
         bound_subject,
         claims
       ) do
    display_name = normalize_optional(claims["name"] || claims[:name])
    issuer_prefix = canonical_issuer <> " "

    identity_attrs = %{
      org_id: org_id,
      provider: "generic_oidc",
      provider_subject_type: "sub",
      provider_subject: bound_subject,
      email: email,
      display_name: display_name,
      provider_profile: oidc_provider_profile(claims),
      last_seen_at: SystemsClock.utc_now()
    }

    case Repo.get_by(OrgSsoIdentity,
           org_id: org_id,
           provider: "generic_oidc",
           provider_subject_type: "sub",
           provider_subject: bound_subject
         ) do
      %OrgSsoIdentity{} = identity ->
        user = Repo.get!(User, identity.user_id)

        with {:ok, _updated} <-
               identity
               |> OrgSsoIdentity.changeset(Map.put(identity_attrs, :user_id, user.id))
               |> Repo.update() do
          {:ok, maybe_backfill_user_name(user, display_name)}
        end

      nil ->
        link_or_provision_oidc_user(
          org_id,
          email,
          issuer_prefix,
          bound_subject,
          display_name,
          identity_attrs
        )
    end
  end

  defp link_or_provision_oidc_user(
         org_id,
         email,
         issuer_prefix,
         bound_subject,
         display_name,
         identity_attrs
       ) do
    case find_org_member_by_email(org_id, email) do
      %User{} = existing ->
        link_existing_org_user_for_oidc(
          org_id,
          existing,
          issuer_prefix,
          bound_subject,
          display_name,
          identity_attrs
        )

      nil ->
        rebind_or_create_isolated_oidc_user(
          org_id,
          email,
          issuer_prefix,
          bound_subject,
          display_name,
          identity_attrs
        )
    end
  end

  defp find_org_member_by_email(org_id, email) do
    case Repo.get_by(User, email: email) do
      %User{} = existing ->
        if Repo.exists?(
             from m in OrgMembership,
               where: m.org_id == ^org_id and m.user_id == ^existing.id
           ) do
          existing
        else
          nil
        end

      nil ->
        nil
    end
  end

  defp link_existing_org_user_for_oidc(
         org_id,
         existing,
         issuer_prefix,
         bound_subject,
         display_name,
         identity_attrs
       ) do
    existing_identities =
      Repo.all(
        from i in OrgSsoIdentity,
          where:
            i.org_id == ^org_id and i.user_id == ^existing.id and
              i.provider == "generic_oidc",
          order_by: [asc: i.created_at]
      )

    cond do
      Enum.any?(existing_identities, &String.starts_with?(&1.provider_subject, issuer_prefix)) ->
        {:error, :sso_identity_mismatch}

      existing_identities != [] ->
        rebind_oidc_identities(existing_identities, existing, display_name, identity_attrs)

      true ->
        insert_oidc_identity_for_user(
          org_id,
          existing,
          bound_subject,
          display_name,
          identity_attrs,
          false
        )
    end
  end

  defp rebind_or_create_isolated_oidc_user(
         org_id,
         email,
         issuer_prefix,
         bound_subject,
         display_name,
         identity_attrs
       ) do
    email_identities =
      Repo.all(
        from i in OrgSsoIdentity,
          where:
            i.org_id == ^org_id and i.provider == "generic_oidc" and
              i.email == ^email,
          order_by: [asc: i.created_at]
      )

    cond do
      Enum.any?(email_identities, &String.starts_with?(&1.provider_subject, issuer_prefix)) ->
        {:error, :sso_identity_mismatch}

      match?([_], email_identities) ->
        [old_identity] = email_identities
        user = Repo.get!(User, old_identity.user_id)
        rebind_oidc_identities([old_identity], user, display_name, identity_attrs)

      true ->
        # Never write global `users.email` for new generic_oidc users (matches
        # Feishu/Lark): prevents cross-org pre-squatting when another org later
        # invites the same email address.
        with {:ok, user} <-
               %User{}
               |> User.changeset(%{email: nil, name: display_name, status: "active"})
               |> Repo.insert() do
          insert_oidc_identity_for_user(
            org_id,
            user,
            bound_subject,
            display_name,
            identity_attrs,
            true
          )
        end
    end
  end

  defp rebind_oidc_identities([primary | extras], user, display_name, identity_attrs) do
    with {:ok, _updated} <-
           primary
           |> OrgSsoIdentity.changeset(Map.put(identity_attrs, :user_id, user.id))
           |> Repo.update() do
      Enum.each(extras, &Repo.delete!/1)
      {:ok, maybe_backfill_user_name(user, display_name)}
    end
  end

  defp insert_oidc_identity_for_user(
         org_id,
         user,
         bound_subject,
         display_name,
         identity_attrs,
         created_new_user?
       ) do
    changeset =
      %OrgSsoIdentity{}
      |> OrgSsoIdentity.changeset(Map.put(identity_attrs, :user_id, user.id))

    with {:ok, _} <-
           Repo.insert(changeset,
             on_conflict: :nothing,
             conflict_target: [:org_id, :provider, :provider_subject_type, :provider_subject]
           ) do
      case Repo.get_by(OrgSsoIdentity,
             org_id: org_id,
             provider: "generic_oidc",
             provider_subject_type: "sub",
             provider_subject: bound_subject
           ) do
        %OrgSsoIdentity{user_id: winner_user_id} when winner_user_id == user.id ->
          {:ok, maybe_backfill_user_name(user, display_name)}

        %OrgSsoIdentity{user_id: winner_user_id} ->
          if created_new_user?, do: Repo.delete!(user)
          winner = Repo.get!(User, winner_user_id)
          {:ok, maybe_backfill_user_name(winner, display_name)}

        nil ->
          {:error, changeset}
      end
    end
  end

  defp oidc_provider_profile(claims) when is_map(claims) do
    for key <- ["iss", "sub", "email", "email_verified", "name"],
        val = Map.get(claims, key, Map.get(claims, String.to_atom(key))),
        not is_nil(val),
        into: %{} do
      {key, val}
    end
  end

  defp oidc_provider_profile(_claims), do: %{}

  defp normalize_feishu_identity(identity) do
    with {:ok, {subject_type, subject}} <- feishu_subject(identity) do
      {:ok,
       %{
         provider: "feishu",
         provider_subject_type: subject_type,
         provider_subject: subject,
         email: normalize_optional_email(value(identity, "email")),
         mobile: normalize_optional(value(identity, "mobile")),
         display_name:
           normalize_optional(value(identity, "display_name") || value(identity, "name")),
         provider_profile: provider_profile(identity)
       }}
    end
  end

  defp feishu_subject(identity) do
    cond do
      valid_subject?(value(identity, "provider_subject")) ->
        subject_type = normalize_optional(value(identity, "provider_subject_type")) || "user_id"
        {:ok, {subject_type, value(identity, "provider_subject")}}

      valid_subject?(value(identity, "user_id")) ->
        {:ok, {"user_id", value(identity, "user_id")}}

      valid_subject?(value(identity, "union_id")) ->
        {:ok, {"union_id", value(identity, "union_id")}}

      valid_subject?(value(identity, "open_id")) ->
        {:ok, {"open_id", value(identity, "open_id")}}

      true ->
        {:error, :missing_provider_subject}
    end
  end

  defp valid_subject?(value), do: is_binary(value) and value != ""

  defp provider_profile(identity) do
    case value(identity, "profile") do
      profile when is_map(profile) -> profile
      _ -> identity
    end
  end

  defp value(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, String.to_atom(key))

  defp normalize_optional(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional(_), do: nil

  defp normalize_optional_email(value) do
    case normalize_optional(value) do
      nil -> nil
      email -> String.downcase(email)
    end
  end

  defp check_feishu_tenant_binding(%OrgSsoConnection{provider_config: config}, attrs) do
    expected = config_value(config || %{}, "tenant_key")
    actual = config_value(attrs.provider_profile || %{}, "tenant_key")

    cond do
      is_nil(expected) -> :ok
      actual == expected -> :ok
      true -> {:error, :feishu_tenant_mismatch}
    end
  end

  defp check_feishu_provisioning_policy(%OrgSsoConnection{} = conn, attrs) do
    case config_value(conn.provider_config || %{}, "provisioning_policy") do
      nil ->
        :ok

      "jit" ->
        :ok

      "existing_identity" ->
        if existing_feishu_identity?(conn, attrs) do
          :ok
        else
          {:error, :feishu_provisioning_policy_rejected}
        end

      _ ->
        {:error, :unsupported_feishu_provisioning_policy}
    end
  end

  defp existing_feishu_identity?(
         %OrgSsoConnection{org_id: org_id},
         %{provider_subject_type: subject_type, provider_subject: subject}
       ) do
    Repo.exists?(
      from i in OrgSsoIdentity,
        where:
          i.org_id == ^org_id and i.provider == "feishu" and
            i.provider_subject_type == ^subject_type and i.provider_subject == ^subject
    )
  end

  defp config_value(config, key) when is_map(config) do
    case Map.get(config, key) || Map.get(config, String.to_atom(key)) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp upsert_user_for_feishu_identity(
         %OrgSsoConnection{org_id: org_id} = conn,
         %{provider_subject_type: subject_type, provider_subject: subject} = attrs
       ) do
    case Repo.get_by(OrgSsoIdentity,
           org_id: org_id,
           provider: "feishu",
           provider_subject_type: subject_type,
           provider_subject: subject
         ) do
      %OrgSsoIdentity{} = identity ->
        user = Repo.get!(User, identity.user_id)

        identity
        |> OrgSsoIdentity.changeset(Map.merge(attrs, %{org_id: org_id, user_id: user.id}))
        |> Repo.update!()

        maybe_backfill_user_name(user, attrs.display_name)

      nil ->
        user =
          %User{}
          |> User.changeset(%{
            email: nil,
            name: attrs.display_name,
            status: "active"
          })
          |> Repo.insert!()

        %OrgSsoIdentity{}
        |> OrgSsoIdentity.changeset(Map.merge(attrs, %{org_id: conn.org_id, user_id: user.id}))
        |> Repo.insert!()

        user
    end
  end

  defp normalize_lark_identity(identity) do
    with {:ok, {subject_type, subject}} <- lark_subject(identity) do
      {:ok,
       %{
         provider: "lark",
         provider_subject_type: subject_type,
         provider_subject: subject,
         email: normalize_optional_email(value(identity, "email")),
         mobile: normalize_optional(value(identity, "mobile")),
         display_name:
           normalize_optional(value(identity, "display_name") || value(identity, "name")),
         provider_profile: provider_profile(identity)
       }}
    end
  end

  # The login key is one Lark always returns, so that a scope the app gets
  # later cannot change it: the `union_id`, which is the same person for every
  # app of one developer, or else the `open_id` of this app. The `user_id`
  # comes only with a contact scope and is never the key.
  defp lark_subject(identity) do
    Enum.find_value(~w(union_id open_id), {:error, :missing_provider_subject}, fn type ->
      subject = value(identity, type)
      if valid_subject?(subject), do: {:ok, {type, subject}}
    end)
  end

  # An operator can bind the connection to one Lark tenant with
  # `provider_config["tenant_key"]`. Lark states the user's tenant in the user
  # info, which the server reads with the token it got for the App Secret. A
  # user of another tenant gets no session. Without the key, every user the
  # Lark app lets through is accepted, as before the binding existed.
  defp check_lark_tenant_binding(%OrgSsoConnection{provider_config: config}, attrs) do
    expected = config_value(config || %{}, "tenant_key")
    actual = config_value(attrs.provider_profile || %{}, "tenant_key")

    cond do
      is_nil(expected) -> :ok
      actual == expected -> :ok
      true -> {:error, :lark_tenant_mismatch}
    end
  end

  defp check_lark_provisioning_policy(%OrgSsoConnection{} = conn, attrs) do
    case config_value(conn.provider_config || %{}, "provisioning_policy") do
      policy when policy in [nil, "jit"] ->
        :ok

      "existing_identity" ->
        if is_nil(lark_identity(conn, attrs)),
          do: {:error, :lark_provisioning_policy_rejected},
          else: :ok

      _ ->
        {:error, :unsupported_lark_provisioning_policy}
    end
  end

  defp lark_identity(
         %OrgSsoConnection{org_id: org_id},
         %{provider_subject_type: subject_type, provider_subject: subject}
       ) do
    Repo.get_by(OrgSsoIdentity,
      org_id: org_id,
      provider: "lark",
      provider_subject_type: subject_type,
      provider_subject: subject
    )
  end

  defp upsert_user_for_lark_identity(%OrgSsoConnection{org_id: org_id} = conn, attrs) do
    case lark_identity(conn, attrs) do
      %OrgSsoIdentity{} = identity ->
        user = Repo.get!(User, identity.user_id)

        identity
        |> OrgSsoIdentity.changeset(Map.merge(attrs, %{org_id: org_id, user_id: user.id}))
        |> Repo.update!()

        maybe_backfill_user_name(user, attrs.display_name)

      nil ->
        user =
          %User{}
          |> User.changeset(%{email: nil, name: attrs.display_name, status: "active"})
          |> Repo.insert!()

        %OrgSsoIdentity{}
        |> OrgSsoIdentity.changeset(Map.merge(attrs, %{org_id: org_id, user_id: user.id}))
        |> Repo.insert!()

        user
    end
  end

  defp maybe_backfill_user_name(%User{} = user, name) when is_binary(name) and name != "" do
    if is_nil(user.name) or user.name == "" do
      user |> User.changeset(%{name: name}) |> Repo.update!()
    else
      user
    end
  end

  defp maybe_backfill_user_name(%User{} = user, _name), do: user

  defp ensure_org_membership(
         %OrgSsoConnection{org_id: org_id, default_role: role} = conn,
         user,
         opts
       ) do
    exists? =
      Repo.exists?(from m in OrgMembership, where: m.org_id == ^org_id and m.user_id == ^user.id)

    if exists? do
      {:ok, nil}
    else
      with {:ok, membership} <-
             BridgeForTeams.Memberships.put_org_member(org_id, user.id, sso_member_role(role)),
           {:ok, _audit} <- maybe_record_sso_membership_audit(conn, user, membership, opts) do
        {:ok, membership}
      end
    end
  end

  # A row written before `OrgSsoConnection` refused `"owner"` still
  # provisions an ordinary member.
  defp sso_member_role(role) when role in ["admin", "member"], do: role
  defp sso_member_role(_role), do: "member"

  defp maybe_record_sso_membership_audit(
         %OrgSsoConnection{} = conn,
         %User{} = user,
         %OrgMembership{} = membership,
         opts
       ) do
    if audit_enabled?(opts) do
      Observability.record_audit(%{
        org_id: conn.org_id,
        actor_user_id: user.id,
        actor_label: audit_actor_label(user),
        action: "org_member.granted",
        resource_type: "org_member",
        resource_id: user.id,
        resource_label: "Org member #{short_id(user.id)}",
        result: "ok",
        request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
        metadata: %{
          "target_user_id" => user.id,
          "new_role" => membership.role,
          "previous_role" => nil,
          "source" => "sso_jit",
          "provider" => conn.provider || "generic_oidc",
          "sso_connection_id" => conn.id
        },
        redacted_diff: %{"role" => %{"from" => nil, "to" => membership.role}}
      })
    else
      {:ok, nil}
    end
  end

  defp rotated_api_key_name(%ApiKey{name: name}) when is_binary(name) and name != "",
    do: "#{name} rotation"

  defp rotated_api_key_name(_), do: "Runner key rotation"

  defp record_api_key_audit(action, %ApiKey{} = api_key, opts) do
    Observability.record_audit(%{
      org_id: api_key.org_id,
      actor_user_id: Keyword.get(opts, :actor_user_id),
      actor_label: Keyword.get(opts, :actor_label),
      action: action,
      resource_type: "api_key",
      resource_id: api_key.id,
      resource_label: api_key.name || "API key #{short_id(api_key.id)}",
      result: "ok",
      request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
      metadata: %{
        "key_id" => api_key.id,
        "name" => api_key.name,
        "scopes" => api_key.scopes || [],
        "revoked" => not is_nil(api_key.revoked_at),
        "revoked_at" => api_key.revoked_at
      },
      redacted_diff: api_key_audit_diff(action, api_key)
    })
  end

  defp maybe_record_api_key_rotation_audit(old_key, replacement, revoked, opts) do
    if audit_enabled?(opts) do
      Observability.record_audit(%{
        org_id: replacement.org_id,
        actor_user_id: Keyword.get(opts, :actor_user_id),
        actor_label: Keyword.get(opts, :actor_label),
        action: "api_key.rotated",
        resource_type: "api_key",
        resource_id: replacement.id,
        resource_label: replacement.name || "API key #{short_id(replacement.id)}",
        result: "ok",
        request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
        metadata: %{
          "old_key_id" => old_key.id,
          "replacement_key_id" => replacement.id,
          "old_name" => old_key.name,
          "replacement_name" => replacement.name,
          "scopes" => replacement.scopes || [],
          "old_key_revoked" => "true",
          "old_key_revoked_at" => revoked.revoked_at
        },
        redacted_diff: %{
          "credential" => %{"from" => old_key.id, "to" => replacement.id},
          "revoked_at" => %{"from" => nil, "to" => revoked.revoked_at}
        }
      })
    else
      {:ok, nil}
    end
  end

  defp maybe_record_api_key_write_attempt(
         {:error, reason} = result,
         action,
         org_id,
         key_id,
         attrs,
         opts
       ) do
    if audit_enabled?(opts) do
      case Observability.record_write_attempt(%{
             org_id: org_id,
             actor_user_id: Keyword.get(opts, :actor_user_id),
             actor_label: Keyword.get(opts, :actor_label),
             action: action,
             resource_type: "api_key",
             resource_id: key_id,
             resource_label: api_key_attempt_label(attrs, key_id),
             result: "failed",
             reason: reason,
             request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
             surface: "api_key",
             metadata: api_key_attempt_metadata(attrs, key_id)
           }) do
        {:ok, _audit} ->
          :ok

        {:error, audit_reason} ->
          Logger.warning("api_key_write_attempt_audit_failed reason=#{inspect(audit_reason)}")
      end
    end

    result
  end

  defp maybe_record_api_key_write_attempt(result, _action, _org_id, _key_id, _attrs, _opts),
    do: result

  defp api_key_attempt_label(attrs, key_id) do
    attrs = stringify_api_key_attrs(attrs)

    cond do
      present?(attrs["name"]) -> attrs["name"]
      present?(key_id) -> "API key #{short_id(key_id)}"
      true -> "API key"
    end
  end

  defp api_key_attempt_metadata(attrs, key_id) do
    attrs = stringify_api_key_attrs(attrs)

    %{
      "key_id" => key_id,
      "name_configured" => present?(attrs["name"]),
      "scopes" => scopes_metadata(attrs["scopes"])
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp scopes_metadata(scopes) when is_list(scopes), do: scopes
  defp scopes_metadata(_scopes), do: nil

  defp stringify_api_key_attrs(attrs) when is_map(attrs) do
    Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
  end

  defp stringify_api_key_attrs(_attrs), do: %{}

  defp api_key_audit_diff("api_key.revoked", %ApiKey{} = api_key) do
    %{"revoked_at" => %{"from" => nil, "to" => api_key.revoked_at}}
  end

  defp api_key_audit_diff("api_key.created", %ApiKey{} = api_key) do
    %{"credential" => %{"from" => nil, "to" => api_key.id}}
  end

  defp api_key_audit_diff(_action, _api_key), do: %{}

  defp audit_enabled?(opts) do
    Keyword.get(opts, :audit, false) ||
      present?(Keyword.get(opts, :actor_user_id)) ||
      present?(Keyword.get(opts, :actor_label))
  end

  defp audit_actor_label(user) do
    cond do
      present?(user.email) -> String.trim(user.email)
      present?(user.name) -> String.trim(user.name)
      true -> user.id
    end
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp short_id(value) when is_binary(value), do: String.slice(value, 0, 8)
  defp short_id(value), do: value
end
