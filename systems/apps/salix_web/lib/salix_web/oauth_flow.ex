defmodule SalixWeb.OAuthFlow do
  @moduledoc """
  OAuth authorization-flow orchestration (port of willow
  `internal/api/oauth.go`: startOAuthAuthorize, handleOAuthCallback,
  finishOAuthCallback, renderOAuthCallbackPage, writeOAuthCallbackError,
  cleanupOrphanedOAuthConnection, deleteGroupOAuthBinding revocation, and
  oauthCallbackURL).

  Flow: `start_authorization/4` builds the provider authorize URL through the
  tenant's provider app + a PKCE verifier and persists a pending
  `SalixStore.OAuth.AuthState` record. `handle_callback/2` is the browser
  redirect target: it atomically consumes the state (replays lose), exchanges
  the code via the provider adapter, persists the connection record
  (`SalixStore.OAuth`), upserts the (group, provider, alias) binding,
  cleans up the orphaned previous connection, records the terminal outcome on
  the auth-state record (agent-origin flows poll it), and either 303-redirects
  back to `redirect_after` or renders willow's self-contained completion page.

  Intentional divergences from willow:

    * The `redirect_uri` registered with the provider is persisted on the
      auth-state record at authorize time and reused at callback time; willow
      recomputes it from `server.api_base_url` on both legs.
    * `SalixWeb.Application.public_base_url/0` always resolves (it falls back
      to the local listener), so willow's 412 "server.api_base_url is not
      configured" path is unreachable here.
    * The 30s exchange / 15s revoke deadlines live inside the adapter HTTP
      clients rather than a per-request context.
    * Connection ids are `"conn-" <> 16-byte-hex` and binding ids
      `"oauth-" <> 16-byte-hex` (willow uses UUIDv7 for both).
    * Binding upsert is a scan + create-once/CAS sequence, not a SQLite
      transaction; two concurrent callbacks for the same brand-new alias can
      in principle each create a binding (willow serializes in SQL). The
      window is a single in-flight browser redirect, accepted for V1.
    * Missing / expired / already-consumed states are distinct AuthState
      errors but all render willow's "authorization session expired" page.
    * Internal failures return `{:json, 500, %{error: ...}}` shaped like the
      rest of the Salix router (willow's writeError).
  """

  require Logger

  alias Salix.Control.{OAuthApps, OAuthBindings, RemoteMCPOAuth}
  alias SalixStore.OAuth, as: Connections
  alias SalixStore.OAuth.{Adapters, AuthState, LarkDevice}
  alias SalixStore.OAuth.LarkSuite.{AppScopes, OrgPolicy, ScopeCatalog}
  alias SalixStore.PrivacyCftBindings

  @auth_state_ttl_ms 600_000

  @type callback_response ::
          {:redirect, String.t()}
          | {:page, non_neg_integer(), String.t()}
          | {:json, non_neg_integer(), map()}

  # ---- authorize (web origin) ----

  @doc """
  Willow's startOAuthAuthorize: validate provider + alias, require a
  configured tenant provider app, build the authorization URL, persist a
  pending web-origin auth state. Error tuples map to HTTP statuses:
  `{:bad_request, msg}` → 400, `{:precondition_failed, msg}` → 412,
  `{:internal, msg}` → 500.
  """
  @spec start_authorization(String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, {:bad_request | :precondition_failed | :internal, String.t()}}
  # Only authenticated product code can supply this context. HTTP params are
  # deliberately separate and cannot claim a Comma member identity.
  def start_authorization(tenant_id, group_id, provider, params, opts \\ []) do
    provider = normalize_provider(provider)
    params = if is_map(params), do: params, else: %{}

    with {:ok, adapter} <- lookup_adapter(provider),
         {:ok, alias_name} <- require_alias(params),
         {:ok, redirect_after} <- validate_redirect_after(params["redirect_after"]),
         {:ok, fields} <- secret_fields(provider, params["fields"]),
         :ok <- app_source_owner(opts),
         {:ok, app} <- require_app(tenant_id, provider, Keyword.get(opts, :app_source)),
         {:ok, scopes, exact_scopes?, app_unavailable_scopes} <-
           resolve_authorization_scopes(
             provider,
             group_id,
             alias_name,
             app,
             params,
             opts
           ) do
      state = new_token()
      verifier = new_token()
      redirect_uri = callback_url(provider)

      authorization_request = %{
        "redirect_uri" => redirect_uri,
        "state" => state,
        "scopes" => scopes,
        "exact_scopes" => exact_scopes?,
        "code_challenge" => code_challenge_s256(verifier)
      }

      case adapter.authorization_url(app, authorization_request) do
        {:ok, url} ->
          now = SystemsClock.system_time(:millisecond)

          record = %{
            "state" => state,
            "tenant" => tenant_id,
            "group_id" => group_id,
            "agent_id" => nil,
            "session_id" => nil,
            "provider" => provider,
            "alias" => alias_name,
            "fields" => fields,
            "scopes" => scopes,
            "app_unavailable_scopes" => app_unavailable_scopes,
            "app_client_id" => app["client_id"],
            "code_verifier" => verifier,
            "redirect_uri" => redirect_uri,
            "redirect_after" => redirect_after,
            "origin" => "web",
            "comma_member" => Keyword.get(opts, :comma_member),
            "workspace_name" => blank_to_nil(Keyword.get(opts, :workspace_name)),
            "bft_member" => Keyword.get(opts, :bft_member),
            "app_source" => Keyword.get(opts, :app_source),
            "owner" => Keyword.get(opts, :owner),
            # Who connects the account (product code only, never HTTP
            # params): strict Swarm governance uses it (`SalixAgent.SwarmGovernance`).
            "authorized_by" => Keyword.get(opts, :authorized_by),
            "comma_operation" => Keyword.get(opts, :comma_operation),
            "mcp_binding_ids" => Keyword.get(opts, :mcp_binding_ids, []),
            "status" => "pending",
            "error" => nil,
            "binding_id" => nil,
            "connection_id" => nil,
            "provider_account_name" => nil,
            "expires_at" =>
              case Keyword.get(opts, :expires_at) do
                value when is_integer(value) -> min(value, now + @auth_state_ttl_ms)
                _ -> now + @auth_state_ttl_ms
              end,
            "created_at" => now
          }

          case AuthState.create(record) do
            :ok ->
              {:ok, %{"authorization_url" => url, "state" => state}}

            {:error, reason} ->
              {:error, {:internal, "persist state: " <> format_reason(reason)}}
          end

        {:error, reason} ->
          {:error, {:bad_request, format_reason(reason)}}
      end
    end
  end

  # ---- callback ----

  @doc """
  Willow's handleOAuthCallback. `query` is the raw callback query-param map
  (`state`, `code`, `error`). Returns a response directive for the router.
  """
  @spec handle_callback(String.t(), map()) :: callback_response()
  def handle_callback(provider, query) do
    provider = normalize_provider(provider)
    state = blank_to_nil(query["state"])

    if is_nil(state) do
      finish(nil, provider, nil, "missing state")
    else
      case AuthState.consume(state) do
        {:ok, auth} ->
          continue_callback(
            auth,
            provider,
            callback_code(provider, query["code"]),
            blank_to_nil(query["error"])
          )

        {:error, reason} when reason in [:not_found, :expired, :already_consumed] ->
          finish(nil, provider, nil, "authorization session expired")

        {:error, reason} ->
          {:json, 500, %{error: format_reason(reason)}}
      end
    end
  end

  defp continue_callback(auth, provider, code, provider_error) do
    cond do
      normalize_provider(auth["provider"]) != provider ->
        finish(auth, provider, nil, "provider mismatch")

      not is_nil(provider_error) ->
        finish(auth, provider, nil, "authorization denied: " <> provider_error)

      is_nil(code) ->
        finish(auth, provider, nil, "missing code")

      true ->
        case lookup_adapter(provider) do
          {:ok, adapter} -> exchange(auth, provider, adapter, code)
          {:error, _} -> finish(auth, provider, nil, "unsupported provider")
        end
    end
  end

  defp exchange(auth, provider, adapter, code) do
    case require_app(auth["tenant"], provider, auth["app_source"]) do
      {:error, _} ->
        finish(auth, provider, nil, "provider app not configured")

      {:ok, app} ->
        ctx = %{
          "redirect_uri" => auth["redirect_uri"] || callback_url(provider),
          "code_verifier" => auth["code_verifier"],
          "scopes" => auth["scopes"] || [],
          "fields" => auth["fields"] || []
        }

        case adapter.exchange_code(app, ctx, code) do
          {:ok, %{"tokens" => tokens, "account" => account}} ->
            case SalixWeb.OAuthCommitGuard.run(auth, fn ->
                   persist_connection_and_binding(auth, provider, tokens, account || %{})
                 end) do
              {:ok, completion} ->
                result = finish(auth, provider, completion, nil)
                start_managed_mcp_refresh(auth, provider)
                result

              {:error, reason} ->
                finish(auth, provider, nil, reason)
            end

          {:error, reason} ->
            finish(auth, provider, nil, "token exchange: " <> format_reason(reason))
        end
    end
  end

  # MCP discovery can take minutes; it runs after the grant is recorded so a
  # slow or rejecting MCP server never delays or fails the OAuth completion.
  defp start_managed_mcp_refresh(auth, provider) do
    case auth["mcp_binding_ids"] do
      [_ | _] = binding_ids ->
        case SystemsRuntime.TaskSupervisor.start_child(SalixWeb.OAuthMCPRefreshSupervisor, fn ->
               refresh_managed_mcps(auth, provider, binding_ids)
             end) do
          {:ok, _pid} ->
            :ok

          {:error, reason} ->
            Logger.warning("OAuth MCP refresh not started: #{inspect(reason)}")
        end

      _ ->
        :ok
    end
  end

  defp refresh_managed_mcps(auth, provider, binding_ids) do
    Enum.each(binding_ids, fn binding_id ->
      with {:ok, binding} <-
             SalixMCP.Store.get_binding(auth["tenant"], auth["group_id"], binding_id),
           true <- binding["enabled"] != false,
           true <-
             Enum.any?(binding["oauth_binding_refs"] || %{}, fn {_name, ref} ->
               ref["provider"] == provider and ref["alias"] == auth["alias"]
             end) do
        _ = SalixMCP.Gateway.refresh_binding(auth["tenant"], auth["group_id"], binding_id)
      end
    end)
  end

  defp persist_connection_and_binding(auth, provider, tokens, account) do
    # Providers commonly omit granted scopes; fall back to what was requested.
    tokens =
      if clean_scopes(tokens["scopes"]) == [] and clean_scopes(auth["scopes"]) != [],
        do: Map.put(tokens, "scopes", auth["scopes"]),
        else: tokens

    connection_id = "conn-" <> random_hex()
    record = connection_record(connection_id, auth, provider, tokens, account)

    if is_map(auth["bft_member"]),
      do: persist_member_connection(connection_id, record, account),
      else: persist_group_connection(auth, provider, tokens, account, connection_id, record)
  end

  # A BFT member's personal grant belongs to that member, not to a Group: it
  # gets no Group binding, so no Agent can resolve it as a credential.
  defp persist_member_connection(connection_id, record, account) do
    case Connections.put(connection_id, record) do
      :ok ->
        {:ok,
         %{
           "binding_id" => nil,
           "connection_id" => connection_id,
           "provider_account_id" => account["provider_account_id"],
           "provider_account_name" => account["provider_account_name"]
         }}

      {:error, reason} ->
        {:error, "persist connection: " <> format_reason(reason)}
    end
  end

  defp persist_group_connection(auth, provider, tokens, account, connection_id, record) do
    with :ok <- verify_member_account_match(auth, provider, account) do
      record =
        record
        |> preserve_member_provenance(auth, provider)
        |> merge_incremental_lark_suite_scopes(auth, provider, account)

      case Connections.put(connection_id, record) do
        :ok ->
          case OAuthBindings.put(
                 auth["tenant"],
                 auth["group_id"],
                 provider,
                 auth["alias"],
                 connection_id
               ) do
            {:ok, binding, previous_connection_id} ->
              # V1 keeps one connection per binding: re-authorizing an alias
              # repointed the binding above, so the previous connection is now
              # unreferenced and must be revoked + deleted — unless the provider
              # re-issued the same token material (Slack additive grants,
              # classic GitHub OAuth Apps), in which case revoking it would kill
              # the token the new binding depends on.
              if previous_connection_id do
                cleanup_orphaned_connection(auth["tenant"], previous_connection_id, tokens)
              end

              {:ok,
               %{
                 "binding_id" => binding["binding_id"],
                 "connection_id" => connection_id,
                 "provider_account_id" => account["provider_account_id"],
                 "provider_account_name" => account["provider_account_name"]
               }}

            {:error, reason} ->
              # A Comma reauthorization can commit its binding even when the
              # response is lost. Preserve that credential for the fenced retry.
              if is_nil(auth["comma_operation"]) do
                _ = delete_connection_record(connection_id)
              end

              {:error, "persist binding: " <> format_reason(reason)}
          end

        {:error, reason} ->
          {:error, "persist connection: " <> format_reason(reason)}
      end
    end
  end

  defp verify_member_account_match(auth, provider, account) do
    actual_id = blank_to_nil(account["provider_account_id"])
    expected_id = blank_to_nil(auth["expected_open_id"])

    cond do
      is_binary(expected_id) and actual_id != expected_id ->
        {:error, "signed-in account does not match the verified member account"}

      is_nil(auth["comma_member"]) ->
        with {:ok, %{"connection_id" => prev_id}}
             when is_binary(prev_id) and prev_id != "" <-
               OAuthBindings.get_by_alias(auth["group_id"], provider, auth["alias"]),
             {:ok,
              %{
                "comma_member" => %{"user_id" => uid, "workspace_id" => wid},
                "provider_account_id" => prev_open_id
              }}
             when is_binary(uid) and uid != "" and is_binary(wid) and wid != "" and
                    is_binary(prev_open_id) and prev_open_id != "" <-
               Connections.get(prev_id) do
          if actual_id == prev_open_id,
            do: :ok,
            else: {:error, "signed-in account does not match the verified member account"}
        else
          _ -> :ok
        end

      true ->
        # Even for Plugins browser OAuth fallback (`comma_member` present),
        # refuse silently overwriting an existing directory-email-verified
        # connection with a different open_id; the member must disconnect first.
        with {:ok, %{"connection_id" => prev_id}}
             when is_binary(prev_id) and prev_id != "" <-
               OAuthBindings.get_by_alias(auth["group_id"], provider, auth["alias"]),
             {:ok,
              %{
                "verification_method" => "device_directory_email",
                "provider_account_id" => prev_open_id
              }}
             when is_binary(prev_open_id) and prev_open_id != "" <-
               Connections.get(prev_id) do
          if actual_id == prev_open_id,
            do: :ok,
            else:
              {:error,
               "signed-in account does not match the verified member account; disconnect the existing account first"}
        else
          _ -> :ok
        end
    end
  end

  # Connection record (willow oauth_connections columns): token fields stay
  # flat ("access_token", "refresh_token", "expires_at" ms, ... — the shape
  # `SalixStore.OAuth.valid_token/3` refreshes), account ids/names are
  # top-level, remaining account fields land under "metadata".
  defp connection_record(connection_id, auth, provider, tokens, account) do
    now = SystemsClock.system_time(:millisecond)

    extra_metadata =
      account
      |> Map.drop(["provider_account_id", "provider_account_name"])

    verification_method =
      cond do
        is_binary(auth["verification_method"]) and auth["verification_method"] != "" ->
          auth["verification_method"]

        is_map(auth["comma_member"]) ->
          "browser_oauth"

        true ->
          nil
      end

    tokens
    |> Map.merge(%{
      "connection_id" => connection_id,
      "tenant" => auth["tenant"],
      "provider" => provider,
      "comma_member" => auth["comma_member"],
      "bft_member" => auth["bft_member"],
      "app_source" => auth["app_source"],
      "owner" => auth["owner"],
      "authorized_by" => auth["authorized_by"],
      "provider_account_id" => account["provider_account_id"] || "",
      "provider_account_name" => account["provider_account_name"] || "",
      "metadata" => extra_metadata,
      "status" => "active",
      "created_at" => now,
      "updated_at" => now
    })
    |> then(fn rec ->
      if verification_method,
        do: Map.put(rec, "verification_method", verification_method),
        else: rec
    end)
    |> then(fn rec ->
      case clean_scopes(auth["app_unavailable_scopes"]) do
        [_ | _] = unavailable -> Map.put(rec, "app_unavailable_scopes", unavailable)
        _ -> Map.delete(rec, "app_unavailable_scopes")
      end
    end)
    |> then(fn rec ->
      if present?(auth["app_client_id"]),
        do: Map.put(rec, "app_client_id", auth["app_client_id"]),
        else: rec
    end)
  end

  defp preserve_member_provenance(
         %{"comma_member" => nil} = record,
         %{"tenant" => tenant, "group_id" => group_id, "alias" => alias_name} = auth,
         provider
       ) do
    with requester when is_binary(requester) <- requester_principal(auth),
         "comma_user|" <> user_id <- requester,
         true <- user_id != "",
         {:ok, %{"connection_id" => prev_id} = binding}
         when is_binary(prev_id) and prev_id != "" <-
           OAuthBindings.get_by_alias(group_id, provider, alias_name),
         true <- binding["tenant_id"] in [nil, tenant],
         {:ok,
          %{
            "tenant" => ^tenant,
            "provider" => ^provider,
            "provider_account_id" => prev_open_id,
            "comma_member" => %{"user_id" => ^user_id, "workspace_id" => workspace_id} = member
          } = prev_conn}
         when is_binary(workspace_id) and workspace_id != "" and is_binary(prev_open_id) and
                prev_open_id != "" <-
           Connections.get(prev_id),
         true <- record["provider_account_id"] == prev_open_id do
      verification_method =
        blank_to_nil(prev_conn["verification_method"]) ||
          blank_to_nil(record["verification_method"]) ||
          "browser_oauth"

      record
      |> Map.put("comma_member", member)
      |> Map.put("verification_method", verification_method)
    else
      _ -> record
    end
  end

  defp preserve_member_provenance(record, _auth, _provider), do: record

  defp requester_principal(auth) do
    case auth["owner"] do
      value when is_binary(value) and value != "" -> value
      _ -> auth["authorized_by"]
    end
  end

  # ---- binding deletion (willow deleteGroupOAuthBinding) ----

  @doc """
  Delete a group binding; when it was the last reference to its connection,
  best-effort revoke at the provider and delete the connection record.
  Tenant-scoped 404 covers missing bindings and cross-tenant ids alike.
  """
  @spec delete_binding(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def delete_binding(tenant_id, group_id, binding_id) do
    case OAuthBindings.get(group_id, binding_id) do
      {:error, :not_found} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}

      {:ok, binding} ->
        if binding["tenant_id"] not in [nil, tenant_id] do
          {:error, :not_found}
        else
          with :ok <- OAuthBindings.delete(group_id, binding_id) do
            connection_id = binding["connection_id"]

            if is_binary(connection_id) and connection_id != "" and
                 OAuthBindings.count_for_connection(connection_id) == 0 do
              # V1: connections are group-local — revoke (best-effort) + delete.
              case Connections.get(connection_id) do
                {:ok, conn} -> revoke_unless_shared(tenant_id, connection_id, conn)
                _ -> :ok
              end

              _ = delete_connection_record(connection_id)
            end

            :ok
          end
        end
    end
  end

  @doc """
  Revoke and delete a BFT member's personal connection. The owner must match,
  so one member's request can never remove another's grant.
  """
  @spec delete_member_connection(String.t(), String.t(), map()) :: :ok | {:error, term()}
  def delete_member_connection(tenant_id, connection_id, bft_member) when is_map(bft_member) do
    case Connections.get(connection_id) do
      {:ok, %{"tenant" => ^tenant_id, "bft_member" => owner} = conn} when owner == bft_member ->
        revoke_unless_shared(tenant_id, connection_id, conn)

        case delete_connection_record(connection_id) do
          {:error, reason} -> {:error, reason}
          _deleted -> :ok
        end

      {:ok, _other} ->
        {:error, :not_found}

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ---- orphan cleanup (willow cleanupOrphanedOAuthConnection) ----

  defp cleanup_orphaned_connection(tenant_id, connection_id, new_tokens) do
    if OAuthBindings.count_for_connection(connection_id) == 0 do
      case Connections.get(connection_id) do
        {:ok, conn} ->
          share_token =
            present?(conn["access_token"]) and conn["access_token"] == new_tokens["access_token"]

          share_refresh =
            present?(conn["refresh_token"]) and
              conn["refresh_token"] == new_tokens["refresh_token"]

          if share_token or share_refresh do
            Logger.info(
              "skipping oauth provider revoke; new binding shares token material connection_id=#{connection_id} provider=#{conn["provider"]}"
            )
          else
            revoke_unless_shared(tenant_id, connection_id, conn)
          end

        {:error, reason} ->
          Logger.warning(
            "load orphan oauth connection connection_id=#{connection_id}: #{format_reason(reason)}"
          )
      end

      case delete_connection_record(connection_id) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "delete orphan oauth connection connection_id=#{connection_id}: #{format_reason(reason)}"
          )
      end
    else
      # Future-proofing: a shared connection must outlive this binding.
      :ok
    end
  end

  # Slack gives one user the same token on every grant of an app, so another
  # binding's connection can hold the token this one holds. Revoking it would
  # cut that credential off while it still shows as connected. When that
  # cannot be read, the provider grant is left alone; only our record goes.
  defp revoke_unless_shared(tenant_id, connection_id, conn) do
    case token_holders(tenant_id, connection_id, conn) do
      :none ->
        best_effort_revoke(tenant_id, conn)

      :shared ->
        Logger.info(
          "skipping oauth provider revoke; another connection shares token material connection_id=#{connection_id} provider=#{conn["provider"]}"
        )

      :unknown ->
        Logger.warning(
          "skipping oauth provider revoke; could not read which connections share token material connection_id=#{connection_id} provider=#{conn["provider"]}"
        )
    end
  end

  defp token_holders(tenant_id, connection_id, conn) do
    tokens = Enum.filter([conn["access_token"], conn["refresh_token"]], &present?/1)

    with [_ | _] <- tokens,
         {:ok, ids} <-
           OAuthBindings.connection_ids(tenant_id, normalize_provider(conn["provider"])) do
      ids
      |> Enum.reject(&(&1 == connection_id))
      |> Enum.reduce_while(:none, fn id, :none ->
        case Connections.get(id) do
          {:ok, other} ->
            if other["access_token"] in tokens or other["refresh_token"] in tokens,
              do: {:halt, :shared},
              else: {:cont, :none}

          {:error, :not_found} ->
            {:cont, :none}

          {:error, _reason} ->
            {:halt, :unknown}
        end
      end)
    else
      [] -> :none
      {:error, _reason} -> :unknown
    end
  end

  defp best_effort_revoke(tenant_id, conn) do
    with {:ok, adapter} <- lookup_adapter(normalize_provider(conn["provider"])) do
      app =
        case OAuthApps.get(tenant_id, conn["provider"]) do
          {:ok, app} -> app
          _ -> %{"client_id" => "", "client_secret" => ""}
        end

      case adapter.revoke(app, conn) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("oauth provider revoke failed: #{format_reason(reason)}")
      end
    end

    :ok
  rescue
    error ->
      Logger.warning("oauth provider revoke raised: #{Exception.message(error)}")
      :ok
  end

  # `SalixStore.OAuth` has no delete; the record key is public via Keys.
  defp delete_connection_record(connection_id),
    do: SalixStore.S3.delete(SalixStore.Keys.oauth_connection(connection_id))

  @doc "The form a secret's link opens. Showing it consumes nothing; posting it does."
  def secret_form(query) do
    with state when is_binary(state) <- blank_to_nil(query["state"]),
         {:ok, %{"provider" => "secret", "status" => "pending", "alias" => alias_name} = auth} <-
           AuthState.get(state) do
      {:page, 200,
       SalixWeb.OAuthCallbackPage.render_secret_form(state, alias_name, auth["fields"] || [])}
    else
      _ -> finish(nil, "secret", nil, "authorization session expired")
    end
  end

  @doc """
  The value a person typed on a request's card, for `state`: the secret's
  callback, as its form posts it. The callback's own ending ends the request.
  """
  def submit_secret(state, value),
    do: handle_callback("secret", %{"state" => state, "code" => value})

  @doc """
  The app a person gave on a request's card: the tenant's own from now on,
  unless it got one meanwhile, which stands. Returns the provider's page for
  `state`; the flow goes on from there as any other does.
  """
  def submit_app(state, client_id, client_secret) do
    with {:ok, %{"status" => "pending", "tenant" => tenant, "provider" => provider} = auth} <-
           AuthState.get(state),
         {:ok, app} <- own_app(tenant, provider, client_id, client_secret),
         {:ok, adapter} <- lookup_adapter(provider),
         {:ok, scopes, exact_scopes?, app_unavailable_scopes} <-
           negotiate_submitted_app_scopes(provider, app, auth) do
      if exact_scopes?,
        do:
          _ =
            AuthState.update_scopes(state, scopes,
              app_unavailable_scopes: app_unavailable_scopes,
              app_client_id: app["client_id"]
            )

      challenge =
        Base.url_encode64(:crypto.hash(:sha256, auth["code_verifier"]), padding: false)

      adapter.authorization_url(app, %{
        "redirect_uri" => auth["redirect_uri"],
        "state" => state,
        "scopes" => scopes,
        "exact_scopes" => exact_scopes?,
        "code_challenge" => challenge
      })
    end
  end

  @doc """
  Keeps a CLI login's files for `owner`, as a secret credential of theirs with
  the alias `cli-login-<program>`: they can see it among their credentials and
  delete it. Keeping again replaces it.
  """
  def keep_login(tenant, group, owner, program, archive) do
    auth = %{
      "tenant" => tenant,
      "group_id" => group,
      "provider" => "secret",
      "alias" => login_alias(program),
      "owner" => owner,
      "scopes" => []
    }

    with {:ok, adapter} <- lookup_adapter("secret"),
         {:ok, %{"tokens" => tokens, "account" => account}} <-
           adapter.exchange_code(%{}, %{}, archive) do
      persist_connection_and_binding(auth, "secret", tokens, account)
    end
  end

  @doc "What `keep_login/5` kept for `owner`: `{:ok, archive}`, or `:none`."
  def kept_login(_tenant, group, owner, program) do
    with {:ok, bindings} <- SalixAgent.OAuthStore.bindings_for_group(group),
         %{"connection_id" => connection} <-
           Enum.find(bindings, fn binding ->
             binding["provider"] == "secret" and binding["alias"] == login_alias(program) and
               SalixAgent.OAuthCredentials.usable_by?(binding, owner)
           end),
         {:ok, %{"access_token" => archive}} when is_binary(archive) <-
           Connections.get(connection) do
      {:ok, archive}
    else
      _none -> :none
    end
  end

  defp login_alias(program), do: "cli-login-" <> program

  defp own_app(tenant, provider, client_id, client_secret) do
    case OAuthApps.get_own(tenant, provider) do
      {:ok, app} ->
        {:ok, app}

      {:error, :not_configured} ->
        attrs = %{"client_id" => client_id, "client_secret" => client_secret}

        with {:ok, _saved} <- OAuthApps.put(tenant, provider, attrs),
             do: OAuthApps.get_own(tenant, provider)

      error ->
        error
    end
  end

  # ---- device authorization (RFC 8628) ----

  @doc """
  One poll of a device authorization, asked for by `oauth.complete_authorization`:
  there is no callback, and nothing polls on its own. Confirmed, it connects the
  account as a callback does. A state another poll consumed answers as it stands.
  """
  def poll_device(
        %{"state" => state, "provider" => "custom." <> _ = provider, "device_code" => code} =
          record
      ) do
    with {:ok, app} <- OAuthApps.get(record["tenant"], provider) do
      case SalixWeb.OAuthCustomAdapter.device_poll(app, code) do
        :pending ->
          {:ok, record}

        {:ok, %{"tokens" => tokens, "account" => account}} ->
          with {:ok, auth} <- AuthState.consume(state) do
            case persist_connection_and_binding(auth, provider, tokens, account) do
              {:ok, completion} -> finish(auth, provider, completion, nil)
              {:error, reason} -> finish(auth, provider, nil, reason)
            end
          end

          AuthState.get(state)

        {:error, reason} ->
          with {:ok, auth} <- AuthState.consume(state),
               do: finish(auth, provider, nil, format_reason(reason))

          AuthState.get(state)
      end
    end
  end

  # ---- a member's Feishu or Lark sign-in with their own bot app ----

  @doc """
  Begins a Comma member's Feishu or Lark sign-in by a device code
  (`SalixStore.OAuth.LarkDevice`) with the app `source` names: the bot app
  their scan made (kind `lark_im_connect`), or, in a Team Workspace, the
  organization's own Feishu or Lark OAuth app (kind `tenant_oauth_app`, the
  tenant's provider app and never the deployment default, with the member's
  `member_email`). The answer has the link the member confirms.
  """
  def begin_member_device(tenant_id, provider, scopes, source, opts \\ [])
      when provider in ~w(feishu lark) and is_map(source) do
    group_id = Keyword.get(opts, :group_id) || source["group_id"]

    with {:ok, app} <- require_app(tenant_id, provider, source),
         {:ok, disabled_caps} <- member_disabled_capabilities(group_id, source),
         {:ok, desired} <- member_device_desired_scopes(scopes, disabled_caps),
         disabled_only = ScopeCatalog.disabled_only_scopes(disabled_caps),
         baseline = ScopeCatalog.member_baseline_scopes() -- disabled_only,
         {:ok, %{effective: effective, source: scope_source, app_user_scopes: app_user_scopes}} <-
           AppScopes.negotiate_user_scopes(provider, app, desired,
             baseline: baseline,
             fallback_mode: :baseline_cap,
             include_offline_access: false
           ) do
      unavailable = AppScopes.unavailable_member_baseline_scopes(scope_source, app_user_scopes)

      case SalixStore.OAuth.LarkDevice.begin(provider, app, effective) do
        {:ok, begun} ->
          {:ok,
           Map.merge(begun, %{
             requested_scopes: effective,
             app_unavailable_scopes: unavailable,
             app_client_id: app["client_id"]
           })}

        {:error, {:device_refused, _}} = refused ->
          if effective -- baseline != [] do
            AppScopes.invalidate(provider, app["client_id"])

            case SalixStore.OAuth.LarkDevice.begin(provider, app, baseline) do
              {:ok, begun} ->
                {:ok,
                 Map.merge(begun, %{
                   requested_scopes: baseline,
                   app_unavailable_scopes: [],
                   app_client_id: app["client_id"]
                 })}

              other ->
                other
            end
          else
            refused
          end

        other ->
          other
      end
    end
  end

  @doc """
  Asks once whether the member confirmed a sign-in `begin_member_device/4`
  began. Confirmed, it becomes the Group's `provider` binding under
  `alias_name` for `comma_member`, refreshed with the same bot app, and
  replaces that binding's earlier grant.

  Only the member's own account can confirm it: a sign-in by anyone else
  (the code forwarded to them) is refused. With a bot app, that is the
  person whose scan made the app. With the organization's app, it is the
  account that app's directory names for the member's email
  (`contact/v3/users/batch_get_id`): no email, no such account, or a failed
  lookup refuses the sign-in. The binding belongs to the member: an Agent
  uses it only for work done for them
  (`SalixAgent.OAuthCredentials.usable_by?/2`).
  """
  def poll_member_device(
        tenant_id,
        group_id,
        provider,
        device_code,
        source,
        comma_member,
        alias_name,
        opts \\ []
      )
      when provider in ~w(feishu lark) and is_map(source) and is_map(comma_member) and
             is_list(opts) do
    with {:ok, app} <- require_app(tenant_id, provider, source) do
      case SalixStore.OAuth.LarkDevice.poll(provider, app, device_code) do
        {:ok, %{"tokens" => tokens, "account" => account}} ->
          if present?(app["owner_open_id"]) and
               account["provider_account_id"] == app["owner_open_id"] do
            expected_client_id = Keyword.get(opts, :app_client_id)

            same_app? =
              not present?(expected_client_id) or expected_client_id == app["client_id"]

            requested_scopes =
              if same_app?, do: clean_scopes(Keyword.get(opts, :requested_scopes, [])), else: []

            app_unavailable_scopes =
              if same_app?,
                do: clean_scopes(Keyword.get(opts, :app_unavailable_scopes, [])),
                else: []

            auth = %{
              "tenant" => tenant_id,
              "group_id" => group_id,
              "alias" => alias_name,
              "scopes" => requested_scopes,
              "app_unavailable_scopes" => app_unavailable_scopes,
              "app_client_id" => app["client_id"],
              "comma_member" => comma_member,
              "verification_method" => "device_directory_email",
              "owner" => SalixAgent.Principal.encode!({:comma_user, comma_member["user_id"]}),
              "app_source" => Map.delete(source, "member_email")
            }

            persist_connection_and_binding(auth, provider, tokens, account)
          else
            {:error, {:device_refused, "not_app_owner"}}
          end

        other ->
          other
      end
    end
  end

  # ---- a person's read-only sign-in with a privacy bot's app ----

  @doc """
  Begins the read-only Feishu or Lark sign-in of a person who writes to the
  privacy connect `connect_id` of the `privacy` Group `group_id`, by a device
  code (`SalixStore.OAuth.LarkDevice`) with that connect's own app and only
  the read-only user scopes (`LarkDevice.privacy_readonly_scopes/1`). The
  answer has the link the person confirms. An app that does not offer the
  device-code sign-in or those user scopes answers `{:device_refused, code}`.
  """
  def begin_privacy_device(tenant_id, group_id, provider, connect_id)
      when provider in ~w(feishu lark) do
    with {:ok, app} <- require_app(tenant_id, provider, privacy_source(group_id, connect_id)) do
      LarkDevice.begin(provider, app, LarkDevice.privacy_readonly_scopes(provider))
    end
  end

  @doc """
  Asks once whether the person `open_id` confirmed a sign-in
  `begin_privacy_device/4` began. Only that person's own account can confirm
  it: an open_id is one person to one app, and the connect's app is the one
  the person writes to. Anyone else's confirmation (the link forwarded to
  them) is refused and nothing is kept, and so is a token granted any scope
  beyond the read-only ones. Confirmed, it becomes the Group's
  OAuth Binding `PrivacyCftBindings.sign_in_alias/3`, with a fixed id, owned
  by that person, refreshed with the same app, and replacing their earlier
  sign-in.
  """
  def poll_privacy_device(tenant_id, group_id, provider, connect_id, open_id, device_code)
      when provider in ~w(feishu lark) and is_binary(device_code) do
    source = privacy_source(group_id, connect_id)

    with {:ok, app} <- require_app(tenant_id, provider, source) do
      case LarkDevice.poll(provider, app, device_code) do
        {:ok, %{"tokens" => tokens, "account" => account}} ->
          cond do
            not present?(open_id) or account["provider_account_id"] != open_id ->
              {:error, {:device_refused, "not_requester"}}

            not privacy_readonly_grant?(provider, tokens) ->
              {:error, {:device_refused, "grant_not_read_only"}}

            true ->
              persist_privacy_sign_in(tenant_id, provider, source, open_id, tokens, account)
          end

        other ->
          other
      end
    end
  end

  # Feishu and Lark keep what a person granted the app before, so the token
  # can hold more than this sign-in asked for. A token whose granted scopes
  # name anything beyond the read-only ones is not kept. A response that names
  # no scopes holds what was asked.
  defp privacy_readonly_grant?(provider, tokens) do
    allowed = ["offline_access" | LarkDevice.privacy_readonly_scopes(provider)]
    Enum.all?(clean_scopes(tokens["scopes"]), &(&1 in allowed))
  end

  defp privacy_source(group_id, connect_id),
    do: %{"kind" => "privacy_im_connect", "group_id" => group_id, "connect_id" => connect_id}

  defp persist_privacy_sign_in(tenant_id, provider, source, open_id, tokens, account) do
    %{"group_id" => group_id, "connect_id" => connect_id} = source
    alias_name = PrivacyCftBindings.sign_in_alias(provider, connect_id, open_id)
    binding_id = PrivacyCftBindings.sign_in_binding_id(provider, alias_name)
    owner = SalixAgent.Principal.encode!({:provider_user, connect_id, open_id})

    tokens =
      if clean_scopes(tokens["scopes"]) == [],
        do: Map.put(tokens, "scopes", LarkDevice.privacy_readonly_scopes(provider)),
        else: tokens

    auth = %{
      "tenant" => tenant_id,
      "group_id" => group_id,
      "owner" => owner,
      "authorized_by" => owner,
      "app_source" => source
    }

    connection_id = "conn-" <> random_hex()

    with :ok <-
           Connections.put(
             connection_id,
             connection_record(connection_id, auth, provider, tokens, account)
           ) do
      case OAuthBindings.put_fixed(
             tenant_id,
             group_id,
             provider,
             alias_name,
             connection_id,
             binding_id
           ) do
        {:ok, binding, previous} ->
          # Only this binding ever names the earlier sign-in, and Feishu and
          # Lark have no revocation: its record goes.
          if previous, do: delete_connection_record(previous)

          {:ok,
           %{
             "binding_id" => binding["binding_id"],
             "connection_id" => connection_id,
             "provider_account_name" => account["provider_account_name"]
           }}

        {:error, reason} ->
          _ = delete_connection_record(connection_id)
          {:error, "persist binding: " <> format_reason(reason)}
      end
    else
      {:error, reason} -> {:error, "persist connection: " <> format_reason(reason)}
    end
  end

  # ---- terminal outcome + response rendering (willow finishOAuthCallback) ----

  defp finish(auth, provider, completion, error_message) do
    if auth do
      if record_outcome(auth["state"], completion, error_message) == :ok do
        # The verified OAuth state, not a chat button, is the success authority.
        # A native check-result button can retry delivery after an outage.
        SalixIM.TelegramInteractions.oauth_completed(auth["state"])
        if is_nil(error_message), do: end_capability_requests(auth, completion)
      end
    end

    redirect_after =
      case auth && blank_to_nil(auth["redirect_after"]) do
        value when is_binary(value) ->
          if RemoteMCPOAuth.redirect_after_allowed?(value), do: value, else: nil

        _ ->
          nil
      end

    cond do
      error_message && redirect_after ->
        {:redirect, append_oauth_error(redirect_after, error_message)}

      is_nil(error_message) && redirect_after ->
        {:redirect, redirect_after}

      true ->
        status = if error_message, do: 400, else: 200
        {:page, status, result_page(provider, auth, completion, error_message)}
    end
  end

  defp result_page("secret", %{"alias" => alias_name}, _completion, nil)
       when is_binary(alias_name),
       do: SalixWeb.OAuthCallbackPage.render_secret_saved(alias_name)

  defp result_page(provider, auth, completion, nil)
       when provider in ~w(feishu lark) and is_map(completion) do
    account_summary = %{
      "name" => completion["provider_account_name"],
      "open_id" => completion["provider_account_id"],
      "alias" => if(is_map(auth), do: auth["alias"]),
      "workspace_name" => if(is_map(auth), do: auth["workspace_name"])
    }

    SalixWeb.OAuthCallbackPage.render(provider, nil, account_summary)
  end

  defp result_page(provider, _auth, _completion, error_message),
    do: SalixWeb.OAuthCallbackPage.render(provider, error_message)

  # A Comma conversation's request card for this account ends here, and the
  # Agent waiting on it goes on (SalixAgent.CapabilityRequests).
  defp end_capability_requests(%{"group_id" => group, "tenant" => tenant} = auth, completion)
       when is_binary(group) and is_binary(tenant) do
    flow = %{
      "state" => auth["state"],
      "provider" => auth["provider"],
      "alias" => auth["alias"],
      "provider_account_name" => if(is_map(completion), do: completion["provider_account_name"])
    }

    case SalixAgent.CapabilityRequests.complete_oauth_authorization(group, tenant, flow) do
      {:ok, _ended} ->
        :ok

      {:error, reason} ->
        Logger.warning("end oauth capability requests: #{format_reason(reason)}")
    end
  end

  defp end_capability_requests(_auth, _completion), do: :ok

  defp record_outcome(state, completion, error_message) do
    cond do
      is_binary(error_message) ->
        case AuthState.record_failure(state, error_message) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning("record oauth auth state failure: #{format_reason(reason)}")
        end

      is_map(completion) ->
        case AuthState.record_completion(state, completion) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning("record oauth auth state completion: #{format_reason(reason)}")
        end

      true ->
        :ok
    end
  end

  defp append_oauth_error(redirect_after, message) do
    uri = URI.parse(redirect_after)

    query =
      (uri.query || "")
      |> URI.decode_query()
      |> Map.put("oauth_error", message)
      |> URI.encode_query()

    URI.to_string(%{uri | query: query})
  end

  # ---- helpers ----

  defp lookup_adapter(provider) do
    case Adapters.for_provider(provider) do
      {:ok, adapter} -> {:ok, adapter}
      {:error, :unsupported_provider} -> {:error, {:bad_request, "unsupported oauth provider"}}
    end
  end

  defp require_alias(params) do
    case blank_to_nil(params["alias"]) do
      nil -> {:error, {:bad_request, "alias is required"}}
      alias_name -> {:ok, alias_name}
    end
  end

  defp validate_redirect_after(value) do
    case blank_to_nil(value) do
      nil ->
        {:ok, nil}

      redirect_after ->
        if RemoteMCPOAuth.redirect_after_allowed?(redirect_after) do
          {:ok, redirect_after}
        else
          {:error, {:bad_request, "redirect_after must use a configured Comma web origin"}}
        end
    end
  end

  # A trusted caller may name the Swarm's own Slack bot app instead of the
  # tenant's provider app. Its credentials are read from the connect at each
  # leg and never stored in the authorization state.
  # A bot-app grant is only ever a member's personal grant: it must never
  # become a Group binding that Agents resolve.
  defp app_source_owner(opts) do
    if is_nil(Keyword.get(opts, :app_source)) or is_map(Keyword.get(opts, :bft_member)) or
         is_map(Keyword.get(opts, :comma_member)),
       do: :ok,
       else: {:error, {:bad_request, "app source requires a member grant"}}
  end

  @doc """
  The client app of a connection made with an app source (a member's own bot
  app), for its refresh: the source as it stands now, or an error when the
  app is gone.
  """
  def source_app(tenant_id, provider, source) when is_map(source) do
    case require_app(tenant_id, provider, source) do
      {:ok, app} -> {:ok, app}
      {:error, {_kind, message}} -> {:error, message}
    end
  end

  # A secret's form posts its fields together, by name; any other code is text.
  defp callback_code("secret", %{} = fields), do: fields
  defp callback_code(_provider, code), do: blank_to_nil(code)

  defp secret_fields("secret", fields) do
    case SalixStore.OAuth.Adapters.Secret.fields(fields) do
      {:ok, fields} -> {:ok, fields}
      {:error, message} -> {:error, {:bad_request, message}}
    end
  end

  defp secret_fields(_provider, _fields), do: {:ok, []}

  # Checked at both legs: the bot app must still differ from the tenant's
  # Slack OAuth app, or the grant's scopes would join a Group-bound token.
  defp require_app(tenant_id, "slack", %{"kind" => "slack_im_connect"} = source) do
    with {:ok, connect} <-
           SalixIM.ProviderConnects.get_active_connect_by_id(
             source["group_id"],
             source["connect_id"],
             "slack"
           ),
         true <- connect["tenant_id"] == tenant_id,
         id when is_binary(id) and id != "" <- connect["client_id"],
         secret when is_binary(secret) and secret != "" <- connect["client_secret"],
         false <- tenant_app_client_id(tenant_id) == id do
      {:ok, %{"client_id" => id, "client_secret" => secret, "source" => "slack_im_connect"}}
    else
      _unavailable ->
        {:error, {:precondition_failed, "slack bot app is not usable for a member grant"}}
    end
  end

  # A member's own Feishu or Lark bot app, made by their scan: only its
  # owner's connect in the Group, and only for the brand the app is on.
  defp require_app(tenant_id, provider, %{"kind" => "lark_im_connect"} = source)
       when provider in ~w(feishu lark) do
    with {:ok, connect} <-
           SalixIM.ProviderConnects.get_active_connect_by_id(
             source["group_id"],
             source["connect_id"],
             provider
           ),
         true <- connect["tenant_id"] == tenant_id and connect["owner_only"] == true,
         id when is_binary(id) and id != "" <- connect["app_id"],
         secret when is_binary(secret) and secret != "" <-
           SalixIM.ProviderConnects.app_secret(connect) do
      {:ok,
       %{
         "client_id" => id,
         "client_secret" => secret,
         "source" => "lark_im_connect",
         "owner_open_id" => connect["owner_open_id"]
       }}
    else
      _unavailable ->
        {:error, {:precondition_failed, "#{provider} bot app is not usable for a member grant"}}
    end
  end

  # A Team Workspace member's own sign-in with the organization's Feishu or
  # Lark app: the org tenant's own provider app. Without one the sign-in
  # fails closed: never the deployment default, never another tenant's app.
  # A sign-in names the member's email: the app's own directory gives the
  # account that may confirm it. A refresh names none and needs no owner.
  defp require_app(tenant_id, provider, %{"kind" => "tenant_oauth_app"} = source)
       when provider in ~w(feishu lark) do
    case OAuthApps.get_own(tenant_id, provider) do
      {:ok, app} ->
        app = Map.put(app, "source", "tenant_oauth_app")

        if Map.has_key?(source, "member_email"),
          do: member_owner(tenant_id, provider, app, source["member_email"]),
          else: {:ok, app}

      {:error, :not_configured} ->
        {:error, {:precondition_failed, "#{provider} organization app is not configured"}}

      {:error, reason} ->
        {:error, {:internal, format_reason(reason)}}
    end
  end

  # A privacy bot's own app: the active connect of a `privacy` Group, of this
  # tenant, on this brand. A person's read-only sign-in begins, is confirmed
  # and refreshes with it, never with the tenant's provider app or the
  # deployment default.
  defp require_app(tenant_id, provider, %{"kind" => "privacy_im_connect"} = source)
       when provider in ~w(feishu lark) do
    with {:ok, %{"project_kind" => "privacy"}} <- Salix.Control.Groups.get(source["group_id"]),
         {:ok, connect} <-
           SalixIM.ProviderConnects.get_active_connect_by_id(
             source["group_id"],
             source["connect_id"],
             provider
           ),
         true <- connect["tenant_id"] == tenant_id,
         id when is_binary(id) and id != "" <- connect["app_id"],
         secret when is_binary(secret) and secret != "" <-
           SalixIM.ProviderConnects.app_secret(connect) do
      {:ok, %{"client_id" => id, "client_secret" => secret, "source" => "privacy_im_connect"}}
    else
      _unavailable ->
        {:error,
         {:precondition_failed, "#{provider} privacy bot app is not usable for a sign-in"}}
    end
  end

  defp require_app(_tenant_id, _provider, source) when not is_nil(source),
    do: {:error, {:bad_request, "unsupported app source"}}

  # A secret is typed into Salix's own form: there is no provider app.
  defp require_app(_tenant_id, "secret", nil), do: {:ok, %{}}
  defp require_app(tenant_id, provider, nil), do: require_provider_app(tenant_id, provider)

  # The open_id the organization's app gives the member's email, read with
  # that app's own tenant token (scope `contact:user.id:readonly`).
  # `batch_get_id` matches `email` only and ignores `enterprise_email`, so an
  # empty result falls back to the app's Contacts directory walk for an exact
  # `email` or `enterprise_email` match.
  defp member_owner(tenant_id, provider, app, email) do
    email = if is_binary(email), do: email |> String.trim() |> String.downcase(), else: ""

    connect = %{
      "provider" => provider,
      "tenant_id" => tenant_id,
      "app_id" => app["client_id"],
      "app_secret" => app["client_secret"]
    }

    api = if provider == "lark", do: SalixIM.Provider.Lark.API, else: SalixIM.Provider.Feishu.API

    directory =
      if provider == "lark",
        do: SalixIM.Provider.Lark.Directory,
        else: SalixIM.Provider.Feishu.Directory

    with true <- email != "" || {:error, {:device_refused, "member_email_missing"}},
         {:ok, data} <-
           api.post(connect, "/contact/v3/users/batch_get_id?user_id_type=open_id", %{
             "emails" => [email]
           })
           |> directory_answer() do
      found =
        for %{"email" => listed, "user_id" => "ou_" <> _ = open_id} <-
              List.wrap(data["user_list"]),
            is_binary(listed) and String.downcase(String.trim(listed)) == email,
            do: open_id

      case Enum.uniq(found) do
        [open_id] ->
          {:ok, Map.put(app, "owner_open_id", open_id)}

        [] ->
          case directory.find_open_id_by_email(connect, email) do
            {:ok, open_id} -> {:ok, Map.put(app, "owner_open_id", open_id)}
            :none -> {:error, {:device_refused, "member_not_in_directory"}}
          end

        _multiple ->
          {:error, {:device_refused, "member_not_in_directory"}}
      end
    end
  end

  defp directory_answer({:ok, data}) when is_map(data), do: {:ok, data}
  defp directory_answer(_failed), do: {:error, {:device_refused, "directory_unavailable"}}

  defp tenant_app_client_id(tenant_id) do
    case OAuthApps.get(tenant_id, "slack") do
      {:ok, %{"client_id" => client_id}} -> client_id
      _none -> nil
    end
  end

  defp require_provider_app(tenant_id, provider) do
    case OAuthApps.get(tenant_id, provider) do
      {:ok, app} ->
        {:ok, app}

      {:error, :not_configured} ->
        {:error, {:precondition_failed, "oauth provider #{provider} is not configured"}}

      {:error, reason} ->
        {:error, {:internal, format_reason(reason)}}
    end
  end

  # Willow's oauthCallbackURL: public API origin + /v1/oauth/{provider}/callback.
  defp callback_url(provider) do
    String.trim_trailing(SalixWeb.Application.public_base_url(), "/") <>
      "/v1/oauth/#{provider}/callback"
  end

  defp normalize_provider(provider),
    do: provider |> to_string() |> String.trim() |> String.downcase()

  defp resolve_authorization_scopes(provider, group_id, alias_name, app, params, opts)
       when provider in ~w(feishu lark) do
    owner = Keyword.get(opts, :owner)
    existing = existing_lark_granted_scopes(group_id, provider, alias_name, owner)

    with {:ok, disabled_caps} <-
           if(alias_name == "#{provider}-member",
             do: team_disabled_capabilities(group_id),
             else: {:ok, []}
           ) do
      negotiate_opts =
        [
          scopes: clean_scopes(params["scopes"]),
          capabilities: clean_scopes(params["capabilities"]),
          disabled_capabilities: disabled_caps,
          existing_scopes: existing
        ]
        |> then(fn list ->
          case Keyword.fetch(opts, :baseline) do
            {:ok, baseline} -> Keyword.put(list, :baseline, baseline)
            :error -> list
          end
        end)
        |> then(fn list ->
          case Keyword.fetch(opts, :desired_default) do
            {:ok, desired_default} -> Keyword.put(list, :desired_default, desired_default)
            :error -> list
          end
        end)
        |> then(fn list ->
          case Keyword.fetch(opts, :fallback_mode) do
            {:ok, mode} -> Keyword.put(list, :fallback_mode, mode)
            :error -> list
          end
        end)

      case AppScopes.resolve_and_negotiate(provider, app, negotiate_opts) do
        {:ok, %{effective: effective, source: source} = res} ->
          unavailable =
            AppScopes.unavailable_member_baseline_scopes(source, Map.get(res, :app_user_scopes))

          {:ok, effective, true, unavailable}

        {:error, _} = err ->
          err
      end
    end
  end

  defp resolve_authorization_scopes(_provider, _group_id, _alias_name, _app, params, _opts) do
    {:ok, clean_scopes(params["scopes"]), false, []}
  end

  defp negotiate_submitted_app_scopes(provider, app, auth) when provider in ~w(feishu lark) do
    existing =
      existing_lark_granted_scopes(auth["group_id"], provider, auth["alias"], auth["owner"])

    req_caps = clean_scopes(auth["requested_capabilities"])

    req_scopes =
      case auth["negotiation_mode"] do
        "default" -> []
        "explicit" when req_caps != [] -> []
        _ -> clean_scopes(auth["scopes"])
      end

    with {:ok, disabled_caps} <-
           if(auth["alias"] == "#{provider}-member",
             do: team_disabled_capabilities(auth["group_id"]),
             else: {:ok, []}
           ) do
      case AppScopes.resolve_and_negotiate(provider, app,
             scopes: req_scopes,
             capabilities: req_caps,
             disabled_capabilities: disabled_caps,
             existing_scopes: existing
           ) do
        {:ok, %{effective: effective, source: source} = res} ->
          unavailable =
            AppScopes.unavailable_member_baseline_scopes(source, Map.get(res, :app_user_scopes))

          {:ok, effective, true, unavailable}

        {:error, {_kind, msg}} ->
          {:error, msg}
      end
    else
      {:error, {_kind, msg}} -> {:error, msg}
    end
  end

  defp negotiate_submitted_app_scopes(_provider, _app, auth),
    do: {:ok, auth["scopes"], false, []}

  defp team_disabled_capabilities(group_id) do
    case OrgPolicy.for_group(group_id) do
      {:ok, :not_team} ->
        {:ok, []}

      {:ok, {:team, policy}} ->
        {:ok, policy.disabled_personal_im_capabilities}

      {:error, :org_policy_unavailable} ->
        {:error,
         {:precondition_failed,
          "organization member IM policy is currently unavailable; try again later"}}
    end
  end

  defp member_disabled_capabilities(group_id, _source)
       when is_binary(group_id) and group_id != "",
       do: team_disabled_capabilities(group_id)

  defp member_disabled_capabilities(_group_id, _source), do: {:ok, []}

  defp member_device_desired_scopes(scopes, disabled_caps) do
    cleaned = clean_scopes(scopes)
    baseline = ScopeCatalog.member_baseline_scopes()
    desired = ScopeCatalog.desired_member_scopes()
    disabled_only = ScopeCatalog.disabled_only_scopes(disabled_caps)

    cond do
      cleaned == [] or cleaned == baseline or cleaned == desired ->
        {:ok, desired -- disabled_only}

      true ->
        case ScopeCatalog.normalize_user_scopes(cleaned) do
          {:ok, valid} ->
            case ScopeCatalog.blocked_scopes_by_disabled_capabilities(valid, disabled_caps) do
              {[], _} ->
                {:ok, (valid -- ["offline_access"]) -- disabled_only}

              {blocked_scopes, owning_caps} ->
                {:error,
                 {:precondition_failed,
                  "organization policy disables capability #{Enum.join(owning_caps, ", ")} (requested scopes: #{Enum.join(blocked_scopes, ", ")})"}}
            end

          {:error, {:invalid_user_scopes, details}} ->
            {:error, {:bad_request, ScopeCatalog.format_invalid_user_scopes(details)}}
        end
    end
  end

  defp existing_lark_granted_scopes(group_id, provider, alias_name, owner) do
    with {:ok, %{"connection_id" => prev_id}} when is_binary(prev_id) and prev_id != "" <-
           OAuthBindings.get_by_alias(group_id, provider, alias_name),
         {:ok, prev} <- Connections.get(prev_id),
         true <- prev["status"] in [nil, "active"],
         true <- prev["owner"] == owner do
      prev["scopes"]
      |> clean_scopes()
      |> Enum.filter(&ScopeCatalog.user_grantable?/1)
    else
      _ -> []
    end
  end

  defp merge_incremental_lark_suite_scopes(record, auth, provider, account)
       when provider in ~w(feishu lark) do
    with {:ok, %{"connection_id" => prev_id}} when is_binary(prev_id) and prev_id != "" <-
           OAuthBindings.get_by_alias(auth["group_id"], provider, auth["alias"]),
         {:ok, prev} <- Connections.get(prev_id),
         true <- prev["status"] in [nil, "active"],
         true <- same_lark_owner_or_account?(prev, auth, account) do
      prev_scopes =
        prev["scopes"]
        |> clean_scopes()
        |> Enum.filter(&ScopeCatalog.user_grantable?/1)

      new_scopes = clean_scopes(record["scopes"])
      Map.put(record, "scopes", Enum.uniq(prev_scopes ++ new_scopes))
    else
      _ -> record
    end
  end

  defp merge_incremental_lark_suite_scopes(record, _auth, _provider, _account), do: record

  defp same_lark_owner_or_account?(prev, auth, account) do
    same_account? =
      present?(account["provider_account_id"]) and
        prev["provider_account_id"] == account["provider_account_id"]

    same_owner? =
      if present?(auth["owner"]) or present?(prev["owner"]),
        do: prev["owner"] == auth["owner"],
        else: true

    same_app_source? =
      normalize_app_source(prev["app_source"]) == normalize_app_source(auth["app_source"])

    same_account? and same_owner? and same_app_source?
  end

  defp normalize_app_source(nil), do: nil

  defp normalize_app_source(source) when is_map(source) do
    %{
      "kind" => source["kind"],
      "group_id" => source["group_id"],
      "connect_id" => source["connect_id"]
    }
  end

  defp normalize_app_source(other), do: other

  defp clean_scopes(scopes) when is_list(scopes) do
    scopes
    |> Enum.map(&(&1 |> to_string() |> String.trim()))
    |> Enum.reject(&(&1 == ""))
  end

  defp clean_scopes(_scopes), do: []

  defp new_token, do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

  defp random_hex, do: SystemsRuntime.Proc.random_bytes(16) |> Base.encode16(case: :lower)

  defp code_challenge_s256(verifier),
    do: Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  defp present?(value), do: is_binary(value) and value != ""

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
