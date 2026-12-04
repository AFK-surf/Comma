defmodule CommaWeb.PluginInstallToolsTest do
  @moduledoc """
  The Router's side of installing Comma plugins from chat, against the real
  Workspace, Salix catalog and capability requests: the catalog the Router
  sees (`SalixAgent.PluginCatalog`), one install card per plugin and chat
  (`plugin.request_install`), the result that names the unlocked tools, the
  wake only after the install committed, and no duplicate MCP definition for
  a built-in plugin's own server.
  """
  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  alias Comma.{PluginInstallAttempts, Plugins}
  alias SalixAgent.{CapabilityRequests, PluginCatalog}
  alias SalixAgent.Tools.{MCP, PluginInstall}
  alias SalixStore.Ids

  # The Group's MCP bindings as the Router's MCP provider lists them.
  defmodule Bindings do
    @moduledoc false
    def list_bindings(_agent_id) do
      {:ok,
       [
         %{
           "binding_id" => "mpb1_linear",
           "mcp_id" => "mcp1_0000000000000000004",
           "alias" => "linear",
           "name" => "Linear",
           "enabled" => true,
           "connection" => %{
             "status" => "running",
             "discovered" => %{"tools" => [%{"operation_id" => "mcp.linear.create_issue"}]}
           }
         },
         %{"binding_id" => "mpb1_other", "mcp_id" => "mcp1_other", "alias" => "other"}
       ]}
    end
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "plugin-install-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    {:ok, _} = SalixMCP.Builtins.seed_builtin_definitions()

    %{
      user: user,
      workspace: workspace,
      session_id: Ids.new_session_id(),
      conversation_id: Ids.new_conversation_id()
    }
  end

  test "the catalog counts only Comma installs as installed and lists product plugins only", %{
    user: user,
    workspace: w
  } do
    assert {:ok, catalog} = PluginCatalog.fetch(w["salix_tenant_id"], w["default_group_id"])
    uninstalled = Map.new(catalog["uninstalled"], &{&1["id"], &1})
    installed = Enum.map(catalog["installed"], & &1["id"])

    # Salix enables these by default; the Workspace never installed them.
    for id <- ~w(notion feishu lark github slack), do: assert(Map.has_key?(uninstalled, id), id)
    refute "notion" in installed

    listed = installed ++ Map.keys(uninstalled)

    for internal <- ~w(core-runtime core-workspace plugin-management web-research memory),
        do: refute(internal in listed, internal)

    assert uninstalled["mac-apps"]["device_local"]
    assert uninstalled["blender"]["device_local"]
    refute uninstalled["notion"]["device_local"]
    assert uninstalled["google"]["summary"] =~ "Gmail"
    assert uninstalled["linear"]["mcp_ids"] != []

    assert {:ok, _} = Plugins.install(user, %{}, w["id"], "notion")
    assert {:ok, catalog} = PluginCatalog.fetch(w["salix_tenant_id"], w["default_group_id"])
    assert "notion" in Enum.map(catalog["installed"], & &1["id"])
    refute "notion" in Enum.map(catalog["uninstalled"], & &1["id"])
  end

  test "a second request in the chat shows no second card until the first one ends", c do
    ctx = tool_ctx(c, "call-first")
    args = %{"plugin_id" => "linear", "reason" => "Track the bug in Linear."}

    assert {first, _events} = PluginInstall.request_install(args, ctx)
    first = Jason.decode!(first)
    assert first["status"] == "running"

    second =
      PluginInstall.request_install(args, %{ctx | tool_call_id: "call-second"})
      |> Jason.decode!()

    assert second["status"] == "already_requested"
    assert second["request_id"] == first["request_id"]
    assert second["waiting_tool_call_id"] == "call-first"
    assert [_one] = pending_cards(c)

    # Another chat gets its own card.
    other_chat =
      update_in(ctx, [:acting], fn {kind, origin, source} ->
        {kind, put_in(origin, ["conversation_id"], Ids.new_conversation_id()), source}
      end)

    assert {_running, _events} = PluginInstall.request_install(args, other_chat)

    # A declined card ends; asking again shows a new one.
    assert {:ok, _} =
             CapabilityRequests.decline_plugin_install(group(c), first["request_id"], tenant(c))

    assert {third, _events} =
             PluginInstall.request_install(args, %{ctx | tool_call_id: "call-third"})

    third = Jason.decode!(third)
    assert third["request_id"] != first["request_id"]

    # An expired card no longer blocks a fresh request.
    SystemsClock.advance(601_000)

    assert {fourth, _events} =
             PluginInstall.request_install(args, %{ctx | tool_call_id: "call-fourth"})

    fourth = Jason.decode!(fourth)
    assert fourth["status"] == "running"
    assert fourth["request_id"] != third["request_id"]
  end

  test "the wake waits for the install's commit and names what the plugin unlocked", c do
    request_id = pending_request!(c, "linear")
    previous = SystemsRuntime.get_env(:salix_agent, :mcp_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, Bindings)
    on_exit(fn -> SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, previous) end)

    assert {:ok, "pending"} =
             PluginInstallAttempts.with_lock(c.workspace["id"], "linear", fn _attempt ->
               {:ok, _} = Plugins.install(c.user, %{}, c.workspace["id"], "linear")
               {:ok, status(c, request_id)}
             end)

    {:ok, request} = CapabilityRequests.get(group(c), request_id, tenant(c))
    assert request["status"] == "completed"
    result = Jason.decode!(request["result"]["content"])
    assert result["status"] == "installed"
    assert result["newly_available_tools"] == ["mcp.linear.*", "mcp.linear.create_issue"]

    assert result["mcp_bindings"] == [
             %{
               "binding_id" => "mpb1_linear",
               "alias" => "linear",
               "name" => "Linear",
               "status" => "running"
             }
           ]
  end

  test "an install whose transaction rolls back wakes nobody", c do
    request_id = pending_request!(c, "linear")

    assert {:error, :later_step_failed} =
             PluginInstallAttempts.with_lock_rollback(c.workspace["id"], "linear", fn _attempt ->
               {:ok, _} = Plugins.install(c.user, %{}, c.workspace["id"], "linear")
               {:error, :later_step_failed}
             end)

    assert status(c, request_id) == "pending"
  end

  test "a built-in plugin's own MCP server is installed as the plugin, not as a new definition",
       c do
    create = fn url ->
      MCP.definition_create(%{"url" => url, "name" => "mine"}, tool_ctx(c, "x"))
    end

    for url <- ["HTTPS://MCP.Linear.App/mcp/?session=1", "https://mcp.linear.app/mcp#top"] do
      assert {:tool_failure, payload, "builtin_plugin_mcp", _, _, []} = create.(url)
      payload = Jason.decode!(payload)
      assert payload["plugin"]["id"] == "linear"
      assert payload["message"] =~ ~s(plugin.request_install(plugin_id: "linear")
    end

    # The path tells apart the WeCom abilities that share a host.
    assert {:tool_failure, payload, "builtin_plugin_mcp", _, _, []} =
             create.("https://qyapi.weixin.qq.com/mcp/v2/bot/disk?apikey=k")

    assert Jason.decode!(payload)["plugin"]["id"] == "wecom-disk"

    # A Worker has no plugin.request_install tool, so the refusal names the plugin without asking it to call that tool.
    worker_ctx = Map.put(tool_ctx(c, "w"), :role, "worker")

    assert {:tool_failure, worker_payload, "builtin_plugin_mcp", _, _, []} =
             MCP.definition_create(
               %{"mcpServers" => %{"lin" => %{"httpUrl" => "https://mcp.linear.app/mcp"}}},
               worker_ctx
             )

    worker_payload = Jason.decode!(worker_payload)
    assert worker_payload["plugin"]["id"] == "linear"
    refute worker_payload["message"] =~ "plugin.request_install"

    assert is_binary(create.("https://mcp.example.test/mcp"))

    assert {:ok, _} = Plugins.install(c.user, %{}, c.workspace["id"], "linear")
    assert is_binary(create.("https://mcp.linear.app/mcp"))
  end

  defp pending_request!(c, plugin_id) do
    {first, _events} =
      PluginInstall.request_install(
        %{"plugin_id" => plugin_id, "reason" => "Needed here."},
        tool_ctx(c, "call-#{SystemsRuntime.Proc.unique_integer([:positive])}")
      )

    Jason.decode!(first)["request_id"]
  end

  defp status(c, request_id) do
    {:ok, request} = CapabilityRequests.get(group(c), request_id, tenant(c))
    request["status"]
  end

  defp pending_cards(c) do
    {:ok, requests} = CapabilityRequests.list_group(group(c), tenant(c), status: "pending")
    Enum.filter(requests, &(&1["request_type"] == "plugin_install"))
  end

  defp tool_ctx(c, tool_call_id) do
    %{
      agent_id: c.workspace["router_agent_id"],
      session_id: c.session_id,
      tool_call_id: tool_call_id,
      group_id: group(c),
      tenant_id: tenant(c),
      acting:
        {:person,
         %{
           "provider" => "internal",
           "conversation_id" => c.conversation_id,
           "principal_ref" => %{"namespace" => "comma_user", "subject_id" => c.user["id"]}
         }, nil}
    }
  end

  defp group(c), do: c.workspace["default_group_id"]
  defp tenant(c), do: c.workspace["salix_tenant_id"]
end
