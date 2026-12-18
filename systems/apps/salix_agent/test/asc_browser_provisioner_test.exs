defmodule SalixAgent.AppStoreConnect.BrowserProvisionerTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.AppStoreConnect.{Account, BrowserProvisioner}
  alias SalixAgent.Browser
  alias SalixStore.{Ids, Repo}

  @issuer_id "69a6de7e-1234-47e3-e053-5b8c7c11a4d1"
  @key_id "2X9R4HXF34"

  defmodule FakeBrowserExecutor do
    def execute(owner, operation, args, principal) do
      case Process.get(:fake_browser_reply) do
        fun when is_function(fun, 4) -> fun.(owner, operation, args, principal)
        reply -> reply
      end
    end
  end

  setup do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    prev_exec = SystemsRuntime.get_env(:salix_agent, :asc_browser_executor)
    prev_http = SystemsRuntime.get_env(:salix_agent, :asc_http_client)
    prev_store = SystemsRuntime.get_env(:salix_agent, :plugin_store_mod)

    SystemsRuntime.put_env(:salix_agent, :asc_browser_executor, FakeBrowserExecutor)
    SystemsRuntime.delete_env(:salix_agent, :plugin_store_mod)

    on_exit(fn ->
      restore_env(:asc_browser_executor, prev_exec)
      restore_env(:asc_http_client, prev_http)
      restore_env(:plugin_store_mod, prev_store)
      _ = Repo.query("DELETE FROM asc_plugin_accounts WHERE tenant_id = $1", [tenant])
    end)

    key = :public_key.generate_key({:namedCurve, :secp256r1})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])

    ctx = %{
      agent_id: "ag_bp_test",
      session_id: "sess_bp_test",
      tenant_id: tenant,
      group_id: group
    }

    %{tenant: tenant, group: group, ctx: ctx, pem: pem}
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, val), do: SystemsRuntime.put_env(:salix_agent, key, val)

  test "provisions key from browser, seals into Postgres, and never leaks PEM in output", %{
    tenant: tenant,
    group: group,
    ctx: ctx,
    pem: pem
  } do
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fn _ ->
      {:ok,
       %{
         status: 200,
         headers: [],
         body:
           Jason.encode!(%{
             "data" => [
               %{
                 "id" => "app1",
                 "attributes" => %{
                   "name" => "Focus Timer",
                   "bundleId" => "com.example.focus",
                   "sku" => "FOCUS01",
                   "primaryLocale" => "en-US"
                 }
               }
             ]
           })
       }}
    end)

    Process.put(:fake_browser_reply, fn _owner, "asc_provision", _args, :asc_provision ->
      {:ok,
       %{
         "status" => "provisioned",
         "key_type" => "team",
         "issuer_id" => @issuer_id,
         "key_id" => @key_id,
         "private_key" => pem,
         "vendor_number" => "88001234"
       }}
    end)

    assert {:ok, result} = BrowserProvisioner.provision(ctx, %{})
    assert result["connected"] == true

    encoded = Jason.encode!(result)
    refute encoded =~ "private_key"
    refute encoded =~ "BEGIN PRIVATE KEY"
    refute encoded =~ pem

    assert Account.has_active_account?(tenant, group)
    assert {:ok, creds} = Account.load_credentials(tenant, group)
    assert creds.key_id == @key_id
    assert creds.private_key =~ "BEGIN PRIVATE KEY"
  end

  test "SalixAgent.Browser principal gate rejects LLM browser.* principals from calling asc_provision",
       %{tenant: tenant, group: group} do
    owner = %{
      agent_id: "ag_gate_test",
      session_id: "sess_gate_test",
      tenant_id: tenant,
      group_id: group
    }

    for forbidden_principal <- [:agent, :checkpoint, "user_123", nil] do
      assert {:error, :unsupported_browser_operation} =
               Browser.execute(
                 owner,
                 "asc_provision",
                 %{"key_name" => "Sneaky"},
                 forbidden_principal
               )

      assert {:error, :unsupported_browser_operation} =
               Browser.execute(
                 owner,
                 "asc_revoke_key",
                 %{"key_id" => "KEY123"},
                 forbidden_principal
               )
    end
  end

  test "revokes freshly provisioned orphan key via asc_revoke_key when Account.connect fails", %{
    ctx: ctx,
    pem: pem
  } do
    defmodule DisabledPluginStore do
      def plugin_enabled?(_t, _g, _p), do: false
    end

    SystemsRuntime.put_env(:salix_agent, :plugin_store_mod, DisabledPluginStore)

    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fn _ ->
      {:ok, %{status: 200, headers: [], body: Jason.encode!(%{"data" => []})}}
    end)

    {:ok, revocations} = Agent.start_link(fn -> [] end)

    Process.put(:fake_browser_reply, fn
      _owner, "asc_provision", _args, :asc_provision ->
        {:ok,
         %{
           "status" => "provisioned",
           "key_type" => "team",
           "issuer_id" => @issuer_id,
           "key_id" => @key_id,
           "private_key" => pem
         }}

      _owner, "asc_revoke_key", %{"key_id" => revoked_id}, :asc_provision ->
        Agent.update(revocations, &[revoked_id | &1])
        {:ok, %{"status" => "revoked"}}
    end)

    assert {:error, :plugin_disabled} = BrowserProvisioner.provision(ctx, %{})
    assert Agent.get(revocations, & &1) == [@key_id]
  end

  test "handles not_signed_in, not_on_app_store_connect, browser_human_control, and browser_session_fallback",
       %{ctx: ctx} do
    Process.put(:fake_browser_reply, {:ok, %{"status" => "not_signed_in"}})

    assert {:ok, %{"connected" => false, "status" => "not_signed_in"}} =
             BrowserProvisioner.provision(ctx, %{})

    Process.put(:fake_browser_reply, {:ok, %{"status" => "not_on_app_store_connect"}})

    assert {:ok, %{"connected" => false, "status" => "browser_not_ready"}} =
             BrowserProvisioner.provision(ctx, %{})

    Process.put(:fake_browser_reply, {:error, :browser_human_control})

    assert {:ok, %{"connected" => false, "status" => "waiting_for_sign_in"}} =
             BrowserProvisioner.provision(ctx, %{})

    Process.put(
      :fake_browser_reply,
      {:ok, %{"status" => "browser_session_fallback", "reason" => "budget_exceeded"}}
    )

    assert {:ok,
            %{
              "connected" => false,
              "status" => "browser_session_fallback",
              "reason" => "budget_exceeded"
            }} = BrowserProvisioner.provision(ctx, %{})
  end
end
