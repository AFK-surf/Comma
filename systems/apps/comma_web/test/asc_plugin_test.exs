defmodule CommaWeb.AscPluginTest do
  use Comma.DataCase, async: false

  alias Comma.{Accounts, Plugins}

  defmodule FakeAscAccount do
    def seed_connected(tenant_id, group_id, account) do
      state = SystemsRuntime.get_env(:comma_web, :asc_test_accounts, %{})

      SystemsRuntime.put_env(
        :comma_web,
        :asc_test_accounts,
        Map.put(state, {tenant_id, group_id}, account)
      )
    end

    def has_active_account?(tenant_id, group_id) do
      case get_state(tenant_id, group_id) do
        %{"status" => "ok"} -> true
        _ -> false
      end
    end

    def disconnect(tenant_id, group_id, _opts) do
      state = SystemsRuntime.get_env(:comma_web, :asc_test_accounts, %{})

      SystemsRuntime.put_env(
        :comma_web,
        :asc_test_accounts,
        Map.delete(state, {tenant_id, group_id})
      )

      :ok
    end

    defp get_state(tenant_id, group_id) do
      SystemsRuntime.get_env(:comma_web, :asc_test_accounts, %{})
      |> Map.get({tenant_id, group_id})
    end
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo) do
      start_supervised!(BillingCore.Repo)
    end

    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    prev_asc = SystemsRuntime.get_env(:salix_agent, :asc_account_mod)

    SystemsRuntime.put_env(:salix_agent, :asc_account_mod, FakeAscAccount)
    SystemsRuntime.put_env(:comma_web, :asc_test_accounts, %{})

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "asc-plugin-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    {:ok, session} = Accounts.create_session(user["id"])
    workspace = create_ready_workspace!(user)

    on_exit(fn ->
      if is_nil(prev_asc),
        do: SystemsRuntime.delete_env(:salix_agent, :asc_account_mod),
        else: SystemsRuntime.put_env(:salix_agent, :asc_account_mod, prev_asc)

      SystemsRuntime.delete_env(:comma_web, :asc_test_accounts)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    %{user: user, session: session, token: session["token"], workspace: workspace}
  end

  test "catalog lists app-store-connect for all clients with no manual credentialSetup form",
       ctx do
    resp = call(:get, "/v1/comma/workspaces/#{ctx.workspace["id"]}/plugins", nil, ctx.token)
    assert resp.status == 200

    asc = Enum.find(json(resp)["data"], &(&1["id"] == "app-store-connect"))
    assert asc["name"] == "App Store Connect"
    assert asc["brand"] == "app-store-connect"
    assert asc["category"] == "Developer"
    assert asc["installed"] == false
    assert asc["credentialSetup"] == nil
  end

  test "one-click install succeeds immediately without manual keys, and uninstall cleans up in-task accounts",
       ctx do
    wid = ctx.workspace["id"]
    tenant_id = ctx.workspace["salix_tenant_id"]
    group_id = ctx.workspace["default_group_id"]

    # Unified one-click install succeeds immediately with zero configuration modal
    install_resp =
      call(
        :post,
        "/v1/comma/workspaces/#{wid}/plugins/app-store-connect/install",
        %{"contract" => "unified_v1"},
        ctx.token
      )

    assert install_resp.status == 200
    body = json(install_resp)
    assert body["plugin"]["id"] == "app-store-connect"
    assert body["plugin"]["installed"] == true
    assert body["authorization"] == nil
    refute Map.has_key?(body, "configuration")

    # Legacy direct install also works idempotently with no key precondition
    assert {:ok, %{"id" => "app-store-connect", "installed" => true}} =
             Plugins.install(ctx.user, ctx.session, wid, "app-store-connect")

    # Simulate an account provisioned later inside an iOS Task via Comma Browser
    FakeAscAccount.seed_connected(tenant_id, group_id, %{
      "binding_id" => "asc_acc_task_1",
      "key_type" => "individual",
      "key_id" => "2X9R4HXF34",
      "status" => "ok"
    })

    assert FakeAscAccount.has_active_account?(tenant_id, group_id)

    # Uninstalling the plugin cleans up the in-task provisioned account
    uninstall_resp =
      call(
        :delete,
        "/v1/comma/workspaces/#{wid}/plugins/app-store-connect",
        nil,
        ctx.token
      )

    assert uninstall_resp.status == 200
    assert json(uninstall_resp)["installed"] == false
    refute FakeAscAccount.has_active_account?(tenant_id, group_id)
  end

  defp call(method, path, attrs, token) do
    Plug.Test.conn(method, path, if(attrs, do: Jason.encode!(attrs), else: nil))
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("x-comma-session-transport", "bearer")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
    |> CommaWeb.Router.call(CommaWeb.Router.init([]))
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)
end
