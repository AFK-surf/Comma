defmodule SalixAgent.Tools.MCPManagementTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixAgent.Tools.MCP

  defmodule Provider do
    @moduledoc false

    def set_owner(owner), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :owner}, owner)
    def clear_owner, do: SystemsRuntime.PersistentTerm.erase({__MODULE__, :owner})

    def create_definition(agent_id, attrs) do
      record(:create_definition, [agent_id, attrs])
      {:ok, %{"mcp_id" => "mcp1_direct", "name" => attrs["name"]}}
    end

    def create_binding(agent_id, attrs) do
      record(:create_binding, [agent_id, attrs])
      {:ok, %{"binding_id" => "mpb1_direct", "alias" => attrs["alias"]}}
    end

    def update_binding(agent_id, binding_id, attrs) do
      record(:update_binding, [agent_id, binding_id, attrs])
      {:ok, Map.merge(%{"binding_id" => binding_id}, attrs)}
    end

    def set_binding_enabled(agent_id, binding_id, enabled) do
      record(:set_binding_enabled, [agent_id, binding_id, enabled])
      {:ok, %{"binding_id" => binding_id, "enabled" => enabled}}
    end

    def authorize_binding(agent_id, binding_id, params) do
      record(:authorize_binding, [agent_id, binding_id, params])

      {:ok,
       %{
         "status" => "authorization_required",
         "authorization_url" => "https://provider.example.test/oauth"
       }}
    end

    defp record(operation, args) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
        {:mcp_provider_call, operation, args}
      )
    end
  end

  defmodule RejectingCapabilityRequestStore do
    @moduledoc false

    def create_capability_request(attrs) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({Provider, :owner}),
        {:unexpected_capability_request, attrs}
      )

      {:error, :mcp_management_approval_must_not_be_created}
    end
  end

  setup do
    previous_provider = SystemsRuntime.get_env(:salix_agent, :mcp_provider_mod)
    previous_request_store = SystemsRuntime.get_env(:salix_agent, :capability_request_store_mod)
    previous_writes = SystemsRuntime.get_env(:salix_agent, :tenant_config_writes_adapter_mod)
    # The stub Agent belongs to no Comma Workspace: Salix alone decides here.
    SystemsRuntime.delete_env(:salix_agent, :tenant_config_writes_adapter_mod)

    Provider.set_owner(SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, Provider)

    SystemsRuntime.put_env(
      :salix_agent,
      :capability_request_store_mod,
      RejectingCapabilityRequestStore
    )

    on_exit(fn ->
      Provider.clear_owner()
      restore_env(:mcp_provider_mod, previous_provider)
      restore_env(:capability_request_store_mod, previous_request_store)
      restore_env(:tenant_config_writes_adapter_mod, previous_writes)
    end)

    :ok
  end

  test "management writes execute immediately and OAuth returns the user continuation" do
    ctx = %{
      agent_id: "agt1_direct",
      session_id: "ses1_0000000000000000001",
      tool_call_id: "call-direct"
    }

    assert %{"definition" => %{"mcp_id" => "mcp1_direct"}} =
             decode(MCP.definition_create(%{name: "Direct MCP"}, ctx))

    settle_receive(
      {:mcp_provider_call, :create_definition, ["agt1_direct", %{"name" => "Direct MCP"}]}
    )

    connect_args = %{
      mcp_id: "mcp1_direct",
      alias: "direct",
      target_ref: "remote:primary",
      placement: "server"
    }

    assert %{"binding" => %{"binding_id" => "mpb1_direct"}} =
             decode(MCP.connect(connect_args, ctx))

    settle_receive(
      {:mcp_provider_call, :create_binding,
       [
         "agt1_direct",
         %{
           "alias" => "direct",
           "mcp_id" => "mcp1_direct",
           "placement" => "server",
           "target_ref" => "remote:primary"
         }
       ]}
    )

    assert %{"binding" => %{"alias" => "renamed"}} =
             decode(MCP.update(%{binding_id: "mpb1_direct", alias: "renamed"}, ctx))

    settle_receive(
      {:mcp_provider_call, :update_binding,
       ["agt1_direct", "mpb1_direct", %{"alias" => "renamed"}]}
    )

    assert %{"binding" => %{"enabled" => true}} =
             decode(MCP.set_enabled(%{binding_id: "mpb1_direct", enabled: true}, ctx))

    settle_receive(
      {:mcp_provider_call, :set_binding_enabled, ["agt1_direct", "mpb1_direct", true]}
    )

    assert %{"binding" => %{"enabled" => false}} =
             decode(MCP.set_enabled(%{binding_id: "mpb1_direct", enabled: false}, ctx))

    settle_receive(
      {:mcp_provider_call, :set_binding_enabled, ["agt1_direct", "mpb1_direct", false]}
    )

    assert %{
             "authorization" => %{
               "status" => "authorization_required",
               "authorization_url" => "https://provider.example.test/oauth"
             }
           } = decode(MCP.authorize(%{binding_id: "mpb1_direct", scope: "read"}, ctx))

    settle_receive(
      {:mcp_provider_call, :authorize_binding,
       ["agt1_direct", "mpb1_direct", %{"scope" => "read"}]}
    )

    refute_received {:unexpected_capability_request, _attrs}
  end

  defp decode(result), do: Jason.decode!(result)

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:salix_agent, key, value)
end
