defmodule SalixAgent.AppStoreConnect.Account do
  @moduledoc """
  Single-authority PostgreSQL lifecycle management for App Store Connect API Key
  plugin accounts (`asc_plugin_accounts`).

  - Uses AES-256-GCM envelope encryption (`:subscription_storage_key`) with AAD
    scoped to `(tenant_id, group_id, binding_id)`.
  - Lock-Outside-HTTP: `connect/4` validates credentials and verifies live access
    via `Client.list_apps/2` BEFORE opening any PostgreSQL transaction.
  - Lock hierarchy (strictly ordered to prevent deadlocks under Read Committed):
    1. Tenant lock (`pg_advisory_xact_lock_shared` for group ops;
       `pg_advisory_xact_lock` exclusive for `retire_tenant`) on
       `hashtextextended('asc_tenant:' || tenant_id, 0)`.
    2. Group lock (`pg_advisory_xact_lock`) on
       `hashtextextended('asc_group:' || tenant_id || ':' || group_id, 0)`.
  - Invokes the configured scope cache invalidator on connect/reconnect,
    `set_default_app`, `disconnect`, `mark_auth_failed`, and retirement.
  - Private keys and ciphertexts are NEVER included in public account maps.
  """

  alias SalixAgent.AppStoreConnect.{Client, JWT}
  alias SalixStore.Repo

  @account_columns """
  binding_id, tenant_id, group_id, key_type, issuer_id, key_id, credentials_ciphertext,
  default_app_id, default_app_name, default_bundle_id, discovered_apps,
  status, state, created_at, updated_at
  """

  @doc """
  Validate and live-verify App Store Connect API Key credentials outside any DB
  transaction, encrypt with AES-256-GCM, and upsert the active account for
  `(tenant_id, group_id)`.

  Returns a public account summary map with ZERO private key fields.
  """
  @spec connect(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def connect(tenant_id, group_id, params, opts \\ [])

  def connect(tenant_id, group_id, params, opts)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_map(params) and is_list(opts) do
    with {:ok, valid_creds} <- JWT.validate_credentials(params),
         {:ok, apps} <- verify_live_credentials(valid_creds, opts) do
      now = SystemsClock.utc_now()

      tx_result =
        Repo.transaction(fn ->
          with :ok <- lock_tenant_shared(tenant_id),
               :ok <- lock_group_exclusive(tenant_id, group_id),
               :ok <- ensure_scope_not_retired(tenant_id, group_id),
               :ok <- ensure_plugin_enabled_for_connect(tenant_id, group_id),
               {:ok, existing} <- fetch_active_row_for_update(tenant_id, group_id) do
            default_app = pick_default_app(apps, opts, params, existing)

            binding_id =
              case existing do
                %{binding_id: existing_id} -> existing_id
                nil -> "asc_acc_" <> random_id()
              end

            vendor_number =
              clean_string(Map.get(params, "vendor_number") || Map.get(params, :vendor_number))

            secret_payload =
              %{
                "key_type" => valid_creds.key_type,
                "issuer_id" => valid_creds.issuer_id,
                "key_id" => valid_creds.key_id,
                "private_key" => valid_creds.private_key
              }
              |> then(fn map ->
                if is_binary(vendor_number),
                  do: Map.put(map, "vendor_number", vendor_number),
                  else: map
              end)

            with {:ok, ciphertext} <-
                   seal_payload(tenant_id, group_id, binding_id, secret_payload),
                 {:ok, _} <-
                   upsert_account_in_tx(
                     existing,
                     binding_id,
                     tenant_id,
                     group_id,
                     valid_creds,
                     ciphertext,
                     default_app,
                     apps,
                     now
                   ) do
              {:ok,
               build_public_map(%{
                 binding_id: binding_id,
                 key_type: valid_creds.key_type,
                 key_id: valid_creds.key_id,
                 issuer_id: valid_creds.issuer_id,
                 status: "ok",
                 default_app_id: default_app && default_app["id"],
                 default_app_name: default_app && default_app["name"],
                 default_bundle_id: default_app && default_app["bundle_id"],
                 discovered_apps: apps
               })}
            else
              {:error, reason} -> Repo.rollback(reason)
            end
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end)

      case tx_result do
        {:ok, {:ok, account}} ->
          notify_scope_changed(tenant_id, group_id)
          {:ok, account}

        {:ok, {:error, reason}} ->
          {:error, reason}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def connect(_, _, _, _), do: {:error, :invalid_input}

  @doc "Fast fail-closed check whether `(tenant_id, group_id)` has an active ASC account."
  @spec has_active_account?(String.t(), String.t()) :: boolean()
  def has_active_account?(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    case query(
           """
           SELECT 1
           FROM asc_plugin_accounts
           WHERE tenant_id = $1 AND group_id = $2 AND state = 'active' AND status = 'ok'
           LIMIT 1
           """,
           [tenant_id, group_id]
         ) do
      {:ok, %{rows: [[1]]}} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  def has_active_account?(_, _), do: false

  @doc """
  Return the plugin setup connection state for `(tenant_id, group_id)`:
  `"connected"`, `"reauthorization_required"`, or `"not_connected"`.
  """
  @spec connection_state(String.t(), String.t()) :: String.t()
  def connection_state(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    case query(
           """
           SELECT status
           FROM asc_plugin_accounts
           WHERE tenant_id = $1 AND group_id = $2 AND state = 'active'
           LIMIT 1
           """,
           [tenant_id, group_id]
         ) do
      {:ok, %{rows: [["ok"]]}} -> "connected"
      {:ok, %{rows: [[status]]}} when is_binary(status) -> "reauthorization_required"
      _ -> "not_connected"
    end
  rescue
    _ -> "not_connected"
  end

  def connection_state(_, _), do: "not_connected"

  @doc "Return the public summary of the active ASC account for `(tenant_id, group_id)`."
  @spec get_active_account(String.t(), String.t()) :: {:ok, map()} | {:error, :not_found | term()}
  def get_active_account(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    case query(
           """
           SELECT #{@account_columns}
           FROM asc_plugin_accounts
           WHERE tenant_id = $1 AND group_id = $2 AND state = 'active'
           LIMIT 1
           """,
           [tenant_id, group_id]
         ) do
      {:ok, %{rows: [row]}} ->
        {:ok, row |> decode_account() |> build_public_map()}

      {:ok, %{rows: []}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def get_active_account(_, _), do: {:error, :not_found}

  @doc "List non-retired ASC accounts for `(tenant_id, group_id)`."
  @spec list_group_accounts(String.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_group_accounts(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    case query(
           """
           SELECT #{@account_columns}
           FROM asc_plugin_accounts
           WHERE tenant_id = $1 AND group_id = $2 AND state != 'retired'
           ORDER BY created_at ASC
           """,
           [tenant_id, group_id]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, &(&1 |> decode_account() |> build_public_map()))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def list_group_accounts(_, _), do: {:ok, []}

  @doc "Set the default app for the active ASC account of `(tenant_id, group_id)`."
  @spec set_default_app(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def set_default_app(tenant_id, group_id, app_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_binary(app_id) and app_id != "" do
    now = SystemsClock.utc_now()

    tx_result =
      Repo.transaction(fn ->
        with :ok <- lock_tenant_shared(tenant_id),
             :ok <- lock_group_exclusive(tenant_id, group_id),
             {:ok, account} <- fetch_active_row_for_update(tenant_id, group_id) do
          case account do
            nil ->
              {:error, :not_found}

            %{binding_id: binding_id, discovered_apps: apps} = acc ->
              case Enum.find(apps, &(Map.get(&1, "id") == app_id)) do
                nil ->
                  {:error, :app_not_found}

                app ->
                  case query(
                         """
                         UPDATE asc_plugin_accounts
                         SET default_app_id = $4,
                             default_app_name = $5,
                             default_bundle_id = $6,
                             updated_at = $7
                         WHERE binding_id = $1 AND tenant_id = $2 AND group_id = $3
                         """,
                         [
                           binding_id,
                           tenant_id,
                           group_id,
                           app["id"],
                           app["name"],
                           app["bundle_id"],
                           now
                         ]
                       ) do
                    {:ok, _} ->
                      {:ok,
                       build_public_map(%{
                         acc
                         | default_app_id: app["id"],
                           default_app_name: app["name"],
                           default_bundle_id: app["bundle_id"]
                       })}

                    {:error, reason} ->
                      Repo.rollback(reason)
                  end
              end
          end
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case tx_result do
      {:ok, {:ok, updated}} ->
        notify_scope_changed(tenant_id, group_id)
        {:ok, updated}

      {:ok, {:error, reason}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def set_default_app(_, _, _), do: {:error, :invalid_input}

  @doc """
  Disconnect the active ASC account for `(tenant_id, group_id)` locally by
  marking it `retired` and zeroing `credentials_ciphertext`.
  """
  @spec disconnect(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def disconnect(tenant_id, group_id, opts \\ [])

  def disconnect(tenant_id, group_id, opts)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_list(opts) do
    now = SystemsClock.utc_now()
    binding_id = clean_string(Keyword.get(opts, :binding_id))

    tx_result =
      Repo.transaction(fn ->
        with :ok <- lock_tenant_shared(tenant_id),
             :ok <- lock_group_exclusive(tenant_id, group_id) do
          {sql, params} =
            if is_binary(binding_id) do
              {"""
               UPDATE asc_plugin_accounts
               SET state = 'retired',
                   credentials_ciphertext = $4,
                   updated_at = $5
               WHERE tenant_id = $1 AND group_id = $2 AND binding_id = $3 AND state != 'retired'
               """, [tenant_id, group_id, binding_id, <<>>, now]}
            else
              {"""
               UPDATE asc_plugin_accounts
               SET state = 'retired',
                   credentials_ciphertext = $3,
                   updated_at = $4
               WHERE tenant_id = $1 AND group_id = $2 AND state != 'retired'
               """, [tenant_id, group_id, <<>>, now]}
            end

          case query(sql, params) do
            {:ok, _} -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case tx_result do
      {:ok, :ok} ->
        notify_scope_changed(tenant_id, group_id)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  def disconnect(_, _, _), do: {:error, :invalid_input}

  @doc """
  Mark the active ASC account for `(tenant_id, group_id)` as
  `"reauthorization_required"` after an authenticated Apple API 401 failure.

  Supports optional fencing by `:key_id`, `:updated_at`, and `:binding_id` so an
  in-flight 401 from a rotated key cannot invalidate a newly connected key.
  """
  @spec mark_auth_failed(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def mark_auth_failed(tenant_id, group_id, opts \\ [])

  def mark_auth_failed(tenant_id, group_id, opts)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_list(opts) do
    now = SystemsClock.utc_now()
    binding_id = clean_string(Keyword.get(opts, :binding_id))
    key_id = clean_string(Keyword.get(opts, :key_id))
    expected_updated_at = Keyword.get(opts, :updated_at)

    tx_result =
      Repo.transaction(fn ->
        with :ok <- lock_tenant_shared(tenant_id),
             :ok <- lock_group_exclusive(tenant_id, group_id) do
          {where_clauses, params} =
            {[
               "tenant_id = $1",
               "group_id = $2",
               "state = 'active'",
               "status = 'ok'"
             ], [tenant_id, group_id, now]}
            |> maybe_add_fence("binding_id", binding_id)
            |> maybe_add_fence("key_id", key_id)
            |> maybe_add_datetime_fence("updated_at", expected_updated_at)

          sql = """
          UPDATE asc_plugin_accounts
          SET status = 'reauthorization_required',
              updated_at = $3
          WHERE #{Enum.join(where_clauses, " AND ")}
          """

          case query(sql, params) do
            {:ok, _} -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case tx_result do
      {:ok, :ok} ->
        notify_scope_changed(tenant_id, group_id)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  def mark_auth_failed(_, _, _), do: {:error, :invalid_input}

  @doc """
  Pure-PostgreSQL group retirement (ZERO HTTP).
  Safe to call inside `Salix.Control.Groups.delete`'s outer transaction or standalone.
  Inserts a durable fence in `asc_retired_scopes`, wipes credentials, marks accounts
  `retired`, and purges `asc_aso_nudges`.
  """
  @spec retire_group_in_tx(String.t(), String.t()) :: :ok | {:error, term()}
  def retire_group_in_tx(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    result =
      if Repo.in_transaction?() do
        do_retire_group_in_tx(tenant_id, group_id)
      else
        case Repo.transaction(fn ->
               case do_retire_group_in_tx(tenant_id, group_id) do
                 :ok -> :ok
                 {:error, reason} -> Repo.rollback(reason)
               end
             end) do
          {:ok, :ok} -> :ok
          {:error, reason} -> {:error, reason}
        end
      end

    if result == :ok, do: notify_scope_changed(tenant_id, group_id)
    result
  end

  def retire_group_in_tx(_, _), do: :ok

  @doc "Retire all ASC accounts and purge ASO nudge records for `(tenant_id, group_id)`."
  @spec retire_group(String.t(), String.t()) :: :ok | {:error, term()}
  def retire_group(tenant_id, group_id), do: retire_group_in_tx(tenant_id, group_id)

  @doc "Retire all ASC accounts and purge ASO nudge records for `tenant_id`."
  @spec retire_tenant(String.t()) :: :ok | {:error, term()}
  def retire_tenant(tenant_id) when is_binary(tenant_id) and tenant_id != "" do
    now = SystemsClock.utc_now()

    tx_result =
      Repo.transaction(fn ->
        with :ok <- lock_tenant_exclusive(tenant_id),
             {:ok, _} <-
               query(
                 """
                 INSERT INTO asc_retired_scopes (scope_key, retired_at)
                 VALUES ($1, $2)
                 ON CONFLICT (scope_key) DO NOTHING
                 """,
                 ["tenant:" <> tenant_id, now]
               ),
             {:ok, _} <-
               query(
                 """
                 UPDATE asc_plugin_accounts
                 SET state = 'retired',
                     credentials_ciphertext = $2,
                     updated_at = $3
                 WHERE tenant_id = $1 AND state != 'retired'
                 """,
                 [tenant_id, <<>>, now]
               ),
             {:ok, _} <-
               query(
                 "DELETE FROM asc_aso_nudges WHERE tenant_id = $1",
                 [tenant_id]
               ) do
          :ok
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case tx_result do
      {:ok, :ok} ->
        notify_tenant_changed(tenant_id)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  def retire_tenant(_), do: :ok

  @doc """
  Decrypt and return active credentials for `(tenant_id, group_id)` for
  authenticated `Client` calls. Never expose the returned map to users or tools.
  """
  @spec load_credentials(String.t(), String.t()) ::
          {:ok,
           %{
             key_type: String.t(),
             issuer_id: String.t() | nil,
             key_id: String.t(),
             private_key: String.t(),
             vendor_number: String.t() | nil,
             binding_id: String.t(),
             updated_at: DateTime.t() | nil,
             account: map()
           }}
          | {:error, :not_found | :reauthorization_required | term()}
  def load_credentials(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    case query(
           """
           SELECT #{@account_columns}
           FROM asc_plugin_accounts
           WHERE tenant_id = $1 AND group_id = $2 AND state = 'active'
           LIMIT 1
           """,
           [tenant_id, group_id]
         ) do
      {:ok, %{rows: [row]}} ->
        account = decode_account(row)

        if account.status != "ok" do
          {:error, :reauthorization_required}
        else
          case open_payload(
                 account.tenant_id,
                 account.group_id,
                 account.binding_id,
                 account.credentials_ciphertext
               ) do
            {:ok, %{"private_key" => private_key} = creds}
            when is_binary(private_key) and private_key != "" ->
              {:ok,
               %{
                 key_type: Map.get(creds, "key_type", account.key_type),
                 issuer_id: Map.get(creds, "issuer_id", account.issuer_id),
                 key_id: Map.get(creds, "key_id", account.key_id),
                 private_key: private_key,
                 vendor_number: Map.get(creds, "vendor_number"),
                 binding_id: account.binding_id,
                 updated_at: account.updated_at,
                 account: build_public_map(account)
               }}

            {:ok, _} ->
              {:error, :unavailable}

            {:error, reason} ->
              {:error, reason}
          end
        end

      {:ok, %{rows: []}} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def load_credentials(_, _), do: {:error, :not_found}

  # ---- AES-256-GCM credential envelope ----

  @doc false
  def seal_payload(tenant_id, group_id, entity_id, value) do
    with {:ok, key} <- storage_key() do
      nonce = SystemsRuntime.Proc.random_bytes(12)
      aad = "asc:" <> tenant_id <> ":" <> group_id <> ":" <> entity_id

      {body, tag} =
        :crypto.crypto_one_time_aead(
          :aes_256_gcm,
          key,
          nonce,
          Jason.encode!(value),
          aad,
          true
        )

      {:ok, nonce <> tag <> body}
    end
  end

  @doc false
  def open_payload(tenant_id, group_id, entity_id, ciphertext) when is_binary(ciphertext) do
    with {:ok, key} <- storage_key(),
         <<nonce::binary-size(12), tag::binary-size(16), body::binary>> <- ciphertext,
         aad = "asc:" <> tenant_id <> ":" <> group_id <> ":" <> entity_id,
         plain when is_binary(plain) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, body, aad, tag, false),
         {:ok, value} <- Jason.decode(plain) do
      {:ok, value}
    else
      _ -> {:error, :unavailable}
    end
  end

  def open_payload(_, _, _, _), do: {:error, :unavailable}

  # ---- Cache invalidation hook ----

  defp ensure_plugin_enabled_for_connect(tenant_id, group_id) do
    case SystemsRuntime.get_env(:salix_agent, :plugin_store_mod) do
      nil ->
        :ok

      _mod ->
        if SalixAgent.PluginStore.enabled?(tenant_id, group_id, "app-store-connect") do
          :ok
        else
          {:error, :plugin_disabled}
        end
    end
  end

  defp notify_scope_changed(tenant_id, group_id) do
    case SystemsRuntime.get_env(:salix_agent, :asc_cache_invalidator) do
      fun when is_function(fun, 2) ->
        fun.(tenant_id, group_id)

      mod when is_atom(mod) and not is_nil(mod) ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :invalidate_scope, 2) do
          mod.invalidate_scope(tenant_id, group_id)
        end

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp notify_tenant_changed(tenant_id) do
    case SystemsRuntime.get_env(:salix_agent, :asc_cache_invalidator) do
      fun when is_function(fun, 2) ->
        fun.(tenant_id, nil)

      mod when is_atom(mod) and not is_nil(mod) ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :invalidate_tenant, 1) do
          mod.invalidate_tenant(tenant_id)
        end

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  # ---- Internal helpers ----

  defp do_retire_group_in_tx(tenant_id, group_id) do
    now = SystemsClock.utc_now()

    with :ok <- lock_tenant_shared(tenant_id),
         :ok <- lock_group_exclusive(tenant_id, group_id),
         {:ok, _} <-
           query(
             """
             INSERT INTO asc_retired_scopes (scope_key, retired_at)
             VALUES ($1, $2)
             ON CONFLICT (scope_key) DO NOTHING
             """,
             ["group:" <> group_id, now]
           ),
         {:ok, _} <-
           query(
             """
             UPDATE asc_plugin_accounts
             SET state = 'retired',
                 credentials_ciphertext = $3,
                 updated_at = $4
             WHERE tenant_id = $1 AND group_id = $2 AND state != 'retired'
             """,
             [tenant_id, group_id, <<>>, now]
           ),
         {:ok, _} <-
           query(
             "DELETE FROM asc_aso_nudges WHERE tenant_id = $1 AND group_id = $2",
             [tenant_id, group_id]
           ) do
      :ok
    end
  end

  defp maybe_add_fence({clauses, params}, _col, nil), do: {clauses, params}

  defp maybe_add_fence({clauses, params}, col, value) when is_binary(value) do
    idx = length(params) + 1
    {clauses ++ ["#{col} = $#{idx}"], params ++ [value]}
  end

  defp maybe_add_datetime_fence({clauses, params}, col, %DateTime{} = dt) do
    idx = length(params) + 1
    {clauses ++ ["#{col} = $#{idx}"], params ++ [dt]}
  end

  defp maybe_add_datetime_fence({clauses, params}, _col, _other), do: {clauses, params}

  defp verify_live_credentials(valid_creds, opts) do
    case Client.list_apps(valid_creds, opts) do
      {:ok, apps} when is_list(apps) -> {:ok, apps}
      {:error, :unauthorized} -> {:error, :invalid_credentials}
      {:error, :forbidden} -> {:error, :permission_denied}
      {:error, {:http_error, 401, _}} -> {:error, :invalid_credentials}
      {:error, {:http_error, 403, _}} -> {:error, :permission_denied}
      {:error, {:transport_error, _}} -> {:error, :platform_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp pick_default_app([], _opts, _params, _existing), do: nil

  defp pick_default_app(apps, opts, params, existing) do
    requested_id =
      clean_string(Keyword.get(opts, :default_app_id)) ||
        clean_string(Map.get(params, "default_app_id")) ||
        clean_string(Map.get(params, :default_app_id))

    existing_id =
      case existing do
        %{default_app_id: id} -> clean_string(id)
        _ -> nil
      end

    cond do
      is_binary(requested_id) ->
        Enum.find(apps, &(Map.get(&1, "id") == requested_id)) ||
          (is_binary(existing_id) && Enum.find(apps, &(Map.get(&1, "id") == existing_id))) ||
          hd(apps)

      is_binary(existing_id) ->
        Enum.find(apps, &(Map.get(&1, "id") == existing_id)) || hd(apps)

      true ->
        hd(apps)
    end
  end

  defp ensure_scope_not_retired(tenant_id, group_id) do
    case query(
           """
           SELECT 1
           FROM asc_retired_scopes
           WHERE scope_key IN ($1, $2)
           LIMIT 1
           """,
           ["tenant:" <> tenant_id, "group:" <> group_id]
         ) do
      {:ok, %{rows: [[1]]}} -> {:error, :scope_retired}
      {:ok, %{rows: []}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_active_row_for_update(tenant_id, group_id) do
    case query(
           """
           SELECT #{@account_columns}
           FROM asc_plugin_accounts
           WHERE tenant_id = $1 AND group_id = $2 AND state != 'retired'
           FOR UPDATE
           """,
           [tenant_id, group_id]
         ) do
      {:ok, %{rows: [row]}} -> {:ok, decode_account(row)}
      {:ok, %{rows: []}} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp upsert_account_in_tx(
         nil,
         binding_id,
         tenant_id,
         group_id,
         valid_creds,
         ciphertext,
         default_app,
         apps,
         now
       ) do
    query(
      """
      INSERT INTO asc_plugin_accounts (
        binding_id, tenant_id, group_id, key_type, issuer_id, key_id,
        credentials_ciphertext, default_app_id, default_app_name, default_bundle_id,
        discovered_apps, status, state, created_at, updated_at
      ) VALUES (
        $1, $2, $3, $4, $5, $6,
        $7, $8, $9, $10,
        $11, 'ok', 'active', $12, $12
      )
      """,
      [
        binding_id,
        tenant_id,
        group_id,
        valid_creds.key_type,
        valid_creds.issuer_id,
        valid_creds.key_id,
        ciphertext,
        default_app && default_app["id"],
        default_app && default_app["name"],
        default_app && default_app["bundle_id"],
        apps,
        now
      ]
    )
  end

  defp upsert_account_in_tx(
         _existing,
         binding_id,
         tenant_id,
         group_id,
         valid_creds,
         ciphertext,
         default_app,
         apps,
         now
       ) do
    query(
      """
      UPDATE asc_plugin_accounts
      SET key_type = $4,
          issuer_id = $5,
          key_id = $6,
          credentials_ciphertext = $7,
          default_app_id = $8,
          default_app_name = $9,
          default_bundle_id = $10,
          discovered_apps = $11,
          status = 'ok',
          state = 'active',
          updated_at = $12
      WHERE binding_id = $1 AND tenant_id = $2 AND group_id = $3
      """,
      [
        binding_id,
        tenant_id,
        group_id,
        valid_creds.key_type,
        valid_creds.issuer_id,
        valid_creds.key_id,
        ciphertext,
        default_app && default_app["id"],
        default_app && default_app["name"],
        default_app && default_app["bundle_id"],
        apps,
        now
      ]
    )
  end

  defp build_public_map(account) do
    apps = normalize_discovered_apps(account.discovered_apps)

    %{
      "binding_id" => account.binding_id,
      "key_type" => account.key_type,
      "key_id" => account.key_id,
      "issuer_id" => account.issuer_id,
      "status" => account.status,
      "default_app_id" => account.default_app_id,
      "default_app_name" => account.default_app_name,
      "default_bundle_id" => account.default_bundle_id,
      "app_count" => length(apps),
      "discovered_apps" => apps
    }
  end

  defp decode_account([
         binding_id,
         tenant_id,
         group_id,
         key_type,
         issuer_id,
         key_id,
         credentials_ciphertext,
         default_app_id,
         default_app_name,
         default_bundle_id,
         discovered_apps,
         status,
         state,
         created_at,
         updated_at
       ]) do
    %{
      binding_id: binding_id,
      tenant_id: tenant_id,
      group_id: group_id,
      key_type: key_type || "team",
      issuer_id: issuer_id,
      key_id: key_id,
      credentials_ciphertext: credentials_ciphertext,
      default_app_id: default_app_id,
      default_app_name: default_app_name,
      default_bundle_id: default_bundle_id,
      discovered_apps: normalize_discovered_apps(discovered_apps),
      status: status,
      state: state,
      created_at: created_at,
      updated_at: updated_at
    }
  end

  defp normalize_discovered_apps(apps) when is_list(apps), do: apps

  defp normalize_discovered_apps(apps) when is_binary(apps) do
    case Jason.decode(apps) do
      {:ok, list} when is_list(list) -> list
      _ -> []
    end
  end

  defp normalize_discovered_apps(_), do: []

  defp lock_tenant_shared(tenant_id) do
    case query("SELECT pg_advisory_xact_lock_shared(hashtextextended('asc_tenant:' || $1, 0))", [
           tenant_id
         ]) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp lock_tenant_exclusive(tenant_id) do
    case query("SELECT pg_advisory_xact_lock(hashtextextended('asc_tenant:' || $1, 0))", [
           tenant_id
         ]) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp lock_group_exclusive(tenant_id, group_id) do
    case query(
           "SELECT pg_advisory_xact_lock(hashtextextended('asc_group:' || $1 || ':' || $2, 0))",
           [tenant_id, group_id]
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp storage_key do
    case SystemsRuntime.get_env(:salix_agent, :subscription_storage_key) do
      secret when is_binary(secret) and byte_size(secret) == 32 -> {:ok, secret}
      _ -> {:error, :not_configured}
    end
  end

  defp random_id, do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(24), padding: false)
  defp query(sql, params), do: Repo.query(sql, params)

  defp clean_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp clean_string(_), do: nil
end
