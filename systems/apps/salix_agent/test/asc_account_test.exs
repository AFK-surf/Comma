defmodule SalixAgent.AppStoreConnect.AccountTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.AppStoreConnect.Account
  alias SalixStore.{Ids, Repo}

  @valid_issuer "69a6de7e-1234-47e3-e053-5b8c7c11a4d1"
  @valid_key_id "2X9R4HXF34"

  setup do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    other_tenant = Ids.new_tenant_id()
    other_group = Ids.new_group_id(other_tenant)
    prev_client = SystemsRuntime.get_env(:salix_agent, :asc_http_client)
    prev_store = SystemsRuntime.get_env(:salix_agent, :plugin_store_mod)
    SystemsRuntime.delete_env(:salix_agent, :plugin_store_mod)

    on_exit(fn ->
      restore_env(:asc_http_client, prev_client)
      restore_env(:plugin_store_mod, prev_store)

      for t <- [tenant, other_tenant] do
        _ = Repo.query("DELETE FROM asc_plugin_accounts WHERE tenant_id = $1", [t])
        _ = Repo.query("DELETE FROM asc_aso_nudges WHERE tenant_id = $1", [t])
        _ = Repo.query("DELETE FROM asc_retired_scopes WHERE scope_key = $1", ["tenant:" <> t])
      end

      for g <- [group, other_group] do
        _ = Repo.query("DELETE FROM asc_retired_scopes WHERE scope_key = $1", ["group:" <> g])
      end
    end)

    %{
      tenant: tenant,
      group: group,
      other_tenant: other_tenant,
      other_group: other_group,
      pem: generate_p256_p8_pem()
    }
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, val), do: SystemsRuntime.put_env(:salix_agent, key, val)

  defp generate_p256_p8_pem do
    key = :public_key.generate_key({:namedCurve, :secp256r1})
    :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])
  end

  defp fake_apps_client(apps \\ nil) do
    apps =
      apps ||
        [
          %{
            "id" => "6441234567",
            "type" => "apps",
            "attributes" => %{
              "name" => "Comma",
              "bundleId" => "surf.comma.ios",
              "sku" => "COMMA01",
              "primaryLocale" => "en-US"
            }
          },
          %{
            "id" => "6449999999",
            "type" => "apps",
            "attributes" => %{
              "name" => "Comma Beta",
              "bundleId" => "surf.comma.beta",
              "sku" => "COMMABETA",
              "primaryLocale" => "en-US"
            }
          }
        ]

    fn %{method: :get, url: url} ->
      if String.contains?(url, "/apps") do
        {:ok, %{status: 200, body: Jason.encode!(%{"data" => apps})}}
      else
        {:ok, %{status: 404, body: "{}"}}
      end
    end
  end

  test "connects, encrypts credentials at rest, and never leaks private key in public summaries",
       %{tenant: tenant, group: group, pem: pem} do
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fake_apps_client())

    assert {:ok, summary} =
             Account.connect(tenant, group, %{
               "ASC_ISSUER_ID" => @valid_issuer,
               "ASC_KEY_ID" => @valid_key_id,
               "ASC_PRIVATE_KEY" => pem
             })

    assert String.starts_with?(summary["binding_id"], "asc_acc_")
    assert summary["key_id"] == @valid_key_id
    assert summary["issuer_id"] == @valid_issuer
    assert summary["status"] == "ok"
    assert summary["app_count"] == 2
    assert summary["default_app_id"] == "6441234567"
    assert summary["default_app_name"] == "Comma"
    assert summary["default_bundle_id"] == "surf.comma.ios"

    refute Map.has_key?(summary, "private_key")
    refute Map.has_key?(summary, "credentials_ciphertext")
    refute Jason.encode!(summary) =~ "PRIVATE KEY"

    assert Account.has_active_account?(tenant, group)
    assert {:ok, fetched} = Account.get_active_account(tenant, group)
    assert fetched["binding_id"] == summary["binding_id"]
    refute Jason.encode!(fetched) =~ "PRIVATE KEY"

    assert {:ok, [listed]} = Account.list_group_accounts(tenant, group)
    assert listed["binding_id"] == summary["binding_id"]

    # Raw DB column must hold ciphertext, not plaintext PEM
    {:ok, %{rows: [[ct]]}} =
      Repo.query(
        "SELECT credentials_ciphertext FROM asc_plugin_accounts WHERE binding_id = $1",
        [summary["binding_id"]]
      )

    assert is_binary(ct)
    assert byte_size(ct) > 28
    refute ct =~ "PRIVATE KEY"

    # load_credentials decrypts for internal Client use
    assert {:ok, loaded} = Account.load_credentials(tenant, group)
    assert loaded.issuer_id == @valid_issuer
    assert loaded.key_id == @valid_key_id
    assert loaded.private_key == String.trim(pem)
    assert loaded.account["binding_id"] == summary["binding_id"]
  end

  test "enforces tenant/group isolation and AAD binding on ciphertext",
       %{
         tenant: tenant,
         group: group,
         other_tenant: other_tenant,
         other_group: other_group,
         pem: pem
       } do
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fake_apps_client())

    assert {:ok, summary} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    refute Account.has_active_account?(other_tenant, other_group)
    refute Account.has_active_account?(other_tenant, group)
    assert {:error, :not_found} = Account.get_active_account(other_tenant, other_group)
    assert {:error, :not_found} = Account.load_credentials(other_tenant, other_group)

    {:ok, %{rows: [[ct]]}} =
      Repo.query(
        "SELECT credentials_ciphertext FROM asc_plugin_accounts WHERE binding_id = $1",
        [summary["binding_id"]]
      )

    assert {:error, :unavailable} =
             Account.open_payload(other_tenant, group, summary["binding_id"], ct)
  end

  test "set_default_app updates active app and rejects unknown app_id",
       %{tenant: tenant, group: group, pem: pem} do
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fake_apps_client())

    assert {:ok, _} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    assert {:ok, updated} = Account.set_default_app(tenant, group, "6449999999")
    assert updated["default_app_id"] == "6449999999"
    assert updated["default_app_name"] == "Comma Beta"
    assert updated["default_bundle_id"] == "surf.comma.beta"

    assert {:error, :app_not_found} = Account.set_default_app(tenant, group, "9999999999")
  end

  test "maps live verification failures (401/403) without persisting rows",
       %{tenant: tenant, group: group, pem: pem} do
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fn _ ->
      {:ok, %{status: 401, body: "{}"}}
    end)

    assert {:error, :invalid_credentials} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    refute Account.has_active_account?(tenant, group)

    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fn _ ->
      {:ok, %{status: 403, body: "{}"}}
    end)

    assert {:error, :permission_denied} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    refute Account.has_active_account?(tenant, group)
  end

  test "disconnect wipes ciphertext and allows reconnect, while key rotation preserves default_app_id",
       %{tenant: tenant, group: group, pem: pem} do
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fake_apps_client())

    assert {:ok, first} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    # Choose the second app as default, then rotate key -> default_app_id must be preserved
    assert {:ok, _} = Account.set_default_app(tenant, group, "6449999999")
    rotated_pem = generate_p256_p8_pem()

    assert {:ok, rotated} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => "9Z8Y7X6W5V",
               "private_key" => rotated_pem
             })

    assert rotated["binding_id"] == first["binding_id"]
    assert rotated["key_id"] == "9Z8Y7X6W5V"
    assert rotated["default_app_id"] == "6449999999"
    assert rotated["default_app_name"] == "Comma Beta"
    assert rotated["default_bundle_id"] == "surf.comma.beta"

    assert :ok = Account.disconnect(tenant, group)
    refute Account.has_active_account?(tenant, group)
    assert {:error, :not_found} = Account.load_credentials(tenant, group)

    {:ok, %{rows: [[state, ct]]}} =
      Repo.query(
        "SELECT state, credentials_ciphertext FROM asc_plugin_accounts WHERE binding_id = $1",
        [first["binding_id"]]
      )

    assert state == "retired"
    assert ct == <<>>

    # Can reconnect cleanly after disconnect
    assert {:ok, second} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    assert second["binding_id"] != first["binding_id"]
    assert Account.has_active_account?(tenant, group)
  end

  test "mark_auth_failed sets status to reauthorization_required, fences by key_id, and surfaces via connection_state & load_credentials",
       %{tenant: tenant, group: group, pem: pem} do
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fake_apps_client())

    assert {:ok, _} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    assert Account.has_active_account?(tenant, group)
    assert Account.connection_state(tenant, group) == "connected"
    assert {:ok, first_creds} = Account.load_credentials(tenant, group)

    # Rotating to a new key resets status and changes key_id
    assert {:ok, _} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => "NEWKEY1234",
               "private_key" => pem
             })

    # Stale in-flight 401 from the old key MUST NOT invalidate the newly rotated key
    assert :ok =
             Account.mark_auth_failed(tenant, group,
               key_id: first_creds.key_id,
               updated_at: first_creds.updated_at
             )

    assert Account.has_active_account?(tenant, group)
    assert Account.connection_state(tenant, group) == "connected"

    # Matching current key_id marks the account reauthorization_required
    assert {:ok, current_creds} = Account.load_credentials(tenant, group)

    assert :ok =
             Account.mark_auth_failed(tenant, group,
               key_id: current_creds.key_id,
               updated_at: current_creds.updated_at
             )

    refute Account.has_active_account?(tenant, group)
    assert Account.connection_state(tenant, group) == "reauthorization_required"
    assert {:error, :reauthorization_required} = Account.load_credentials(tenant, group)
    assert {:ok, account} = Account.get_active_account(tenant, group)
    assert account["status"] == "reauthorization_required"
  end

  test "retire_group_in_tx and retire_tenant fence late connect with :scope_retired",
       %{
         tenant: tenant,
         group: group,
         other_tenant: other_tenant,
         other_group: other_group,
         pem: pem
       } do
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fake_apps_client())

    assert {:ok, _} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    # Compatible with running inside an outer transaction
    assert {:ok, :ok} =
             Repo.transaction(fn ->
               Account.retire_group_in_tx(tenant, group)
             end)

    refute Account.has_active_account?(tenant, group)

    assert {:error, :scope_retired} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    # Tenant retirement fences all groups in that tenant
    assert {:ok, _} =
             Account.connect(other_tenant, other_group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    assert :ok = Account.retire_tenant(other_tenant)
    refute Account.has_active_account?(other_tenant, other_group)

    assert {:error, :scope_retired} =
             Account.connect(other_tenant, other_group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })
  end

  test "connects and loads Individual API Keys with nil issuer_id", %{
    tenant: tenant,
    group: group,
    pem: pem
  } do
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fake_apps_client())

    assert {:ok, account} =
             Account.connect(tenant, group, %{
               "key_type" => "individual",
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    assert account["key_type"] == "individual"
    assert account["issuer_id"] == nil
    assert account["key_id"] == @valid_key_id
    assert account["app_count"] == 2
    refute Map.has_key?(account, "private_key")

    assert {:ok, creds} = Account.load_credentials(tenant, group)
    assert creds.key_type == "individual"
    assert creds.issuer_id == nil
    assert creds.key_id == @valid_key_id
    assert creds.private_key =~ "BEGIN PRIVATE KEY"
  end

  test "invokes configured :asc_cache_invalidator on connect, default_app, auth_failed, disconnect, and retire",
       %{tenant: tenant, group: group, pem: pem} do
    parent = self()
    prev_inv = SystemsRuntime.get_env(:salix_agent, :asc_cache_invalidator)
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fake_apps_client())

    SystemsRuntime.put_env(:salix_agent, :asc_cache_invalidator, fn t, g ->
      send(parent, {:invalidated, t, g})
    end)

    on_exit(fn -> restore_env(:asc_cache_invalidator, prev_inv) end)

    assert {:ok, _} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    assert_received {:invalidated, ^tenant, ^group}

    assert {:ok, _} = Account.set_default_app(tenant, group, "6449999999")
    assert_received {:invalidated, ^tenant, ^group}

    assert :ok = Account.mark_auth_failed(tenant, group, reason: "invalid_credentials")
    assert_received {:invalidated, ^tenant, ^group}

    assert :ok = Account.disconnect(tenant, group)
    assert_received {:invalidated, ^tenant, ^group}

    assert :ok = Account.retire_group(tenant, group)
    assert_received {:invalidated, ^tenant, ^group}

    assert :ok = Account.retire_tenant(tenant)
    assert_received {:invalidated, ^tenant, nil}
  end

  test "connect rejects with :plugin_disabled when plugin was uninstalled before tx lock", %{
    tenant: tenant,
    group: group,
    pem: pem
  } do
    defmodule DisabledPluginStore do
      def plugin_enabled?(_t, _g, _p), do: false
    end

    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fake_apps_client())
    SystemsRuntime.put_env(:salix_agent, :plugin_store_mod, DisabledPluginStore)

    assert {:error, :plugin_disabled} =
             Account.connect(tenant, group, %{
               "issuer_id" => @valid_issuer,
               "key_id" => @valid_key_id,
               "private_key" => pem
             })

    refute Account.has_active_account?(tenant, group)
  end
end
