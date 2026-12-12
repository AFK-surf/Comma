defmodule CommaWeb.SalixClientLegacyCfVmTest do
  use SystemsClock.Case, async: false

  alias CommaWeb.SalixClient

  test "provision_workspace_scope and update_workspace_vm succeed for legacy cloudflare workspace without CF config" do
    previous_vm = SystemsRuntime.get_env(:comma_core, :salix_vm)
    SystemsRuntime.put_env(:comma_core, :salix_vm, %{})

    on_exit(fn ->
      if is_nil(previous_vm),
        do: SystemsRuntime.delete_env(:comma_core, :salix_vm),
        else: SystemsRuntime.put_env(:comma_core, :salix_vm, previous_vm)
    end)

    tenant_id = SalixStore.Ids.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    router_agent_id = SalixStore.Ids.new_agent_id(group_id)

    workspace = %{
      "id" => "ws-legacy-cf-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      "kind" => "personal",
      "name" => "Legacy CF Workspace",
      "billing_account_id" => "ba-legacy-cf",
      "salix_tenant_id" => tenant_id,
      "default_group_id" => group_id,
      "router_agent_id" => router_agent_id,
      "vm" => %{"provider" => "cloudflare"}
    }

    assert :ok = SalixClient.provision_workspace_scope(workspace)
    assert {:ok, _tenant} = Salix.Control.Tenants.get(tenant_id)
    assert {:ok, _group} = Salix.Control.Groups.get(group_id, tenant_id)
    assert {:ok, _agent} = SalixAgent.Control.get(router_agent_id, tenant_id)

    assert :ok = SalixClient.update_workspace_vm(workspace, %{"provider" => "cloudflare"})
  end
end
