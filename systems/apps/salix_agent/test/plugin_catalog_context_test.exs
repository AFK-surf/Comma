defmodule SalixAgent.PluginCatalogContextTest do
  @moduledoc """
  The Router's plugin catalog context provider (`SalixAgent.PluginCatalogContext`)
  through `ContextProviders.prepare_activation_delta/2`: what a Router is told
  about installed and installable plugins, and when.
  """
  use ExUnit.Case, async: false

  alias SalixAgent.{ContextProviders, MigrationNotice}

  defmodule Adapter do
    @moduledoc false
    def router_catalog(%{tenant_id: "ten1", group_id: "grp1"}),
      do: SystemsRuntime.fetch_env!(:salix_agent, :plugin_catalog_test_answer)
  end

  setup do
    previous = SystemsRuntime.get_env(:salix_agent, :plugin_install_adapter_mod)
    SystemsRuntime.put_env(:salix_agent, :plugin_install_adapter_mod, Adapter)
    catalog(["github"], [entry("notion", "Notion", "Pages and databases."), mac()])

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_agent, :plugin_catalog_test_answer)

      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :plugin_install_adapter_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :plugin_install_adapter_mod)
    end)
  end

  test "a fresh Router session gets the catalog once; later rounds get nothing" do
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, router_config())
    assert [message] = catalog_messages(delta)
    assert message.content =~ "Currently installed Comma plugins in this Workspace: github."

    [requestable_part, device_part] =
      String.split(message.content, "Device-local Comma plugins", parts: 2)

    assert requestable_part =~
             "Uninstalled Comma plugins available via plugin.request_install(plugin_id, reason):"

    assert requestable_part =~ "- notion (Notion): Pages and databases."
    refute requestable_part =~ "mac-apps"
    assert device_part =~ "do not call plugin.request_install"
    assert device_part =~ "- mac-apps (Mac apps): Apps on your Mac."

    session = adopt(%{}, delta)
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())
  end

  test "reordering identical catalog entries keeps the digest stable and sends nothing" do
    catalog(["github", "slack"], [
      entry("notion", "Notion", "Pages."),
      entry("linear", "Linear", "Issues."),
      mac()
    ])

    session = adopt(%{}, first_delta())

    catalog(["slack", "github"], [
      mac(),
      entry("linear", "Linear", "Issues."),
      entry("notion", "Notion", "Pages.")
    ])

    assert :none = ContextProviders.prepare_activation_delta(session, router_config())
  end

  test "an install or an uninstall sends only the change" do
    session = adopt(%{}, first_delta())

    catalog(["github", "notion"], [mac()])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [message] = catalog_messages(delta)
    assert message.content =~ "Now installed: notion."
    refute message.content =~ "mac-apps"

    session = adopt(session, delta)
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())

    catalog(["notion"], [entry("github", "GitHub", "Repositories."), mac()])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [message] = catalog_messages(delta)
    assert message.content =~ "Now not installed, available via plugin.request_install"
    assert message.content =~ "- github (GitHub): Repositories."
    refute message.content =~ "Now installed"

    # Uninstalling a device-local plugin reports it under the device-local section, not request_install.
    session = adopt(session, delta)
    catalog(["notion", "mac-apps"], [entry("github", "GitHub", "Repositories.")])
    {:delta, installed_mac} = ContextProviders.prepare_activation_delta(session, router_config())
    session = adopt(session, installed_mac)

    catalog(["notion"], [entry("github", "GitHub", "Repositories."), mac()])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [message] = catalog_messages(delta)

    assert message.content =~
             "Now not installed, device-local (do not call plugin.request_install"

    assert message.content =~ "- mac-apps (Mac apps): Apps on your Mac."
    refute message.content =~ "available via plugin.request_install"
  end

  test "a compacted session and an older session without the state get the whole catalog" do
    session = adopt(%{}, first_delta())

    compacted = Map.put(session, "compacted_through", 42)
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(compacted, router_config())
    assert [message] = catalog_messages(delta)
    assert message.content =~ "Uninstalled Comma plugins available via plugin.request_install"

    older =
      update_in(session, ["context_provider_states"], &Map.delete(&1, "plugin_catalog"))

    assert {:delta, delta} = ContextProviders.prepare_activation_delta(older, router_config())
    assert [_whole] = catalog_messages(delta)
  end

  test "Workers, guest Routers and rounds without a catalog get nothing" do
    worker = %{router_config() | role: "worker"}

    guest =
      update_in(router_config(), [:tool_disclosure], &Map.put(&1, "guest_policy", "restricted"))

    without_tool = %{router_config() | tool_disclosure: %{"tools" => []}}

    for config <- [worker, guest, without_tool] do
      assert_no_catalog(config)

      refute SalixAgent.ToolPolicy.session_prompt(
               config.role,
               %{},
               nil,
               :internal,
               config.tool_disclosure
             ) =~ "## Uninstalled Comma plugins"
    end

    assert SalixAgent.ToolPolicy.session_prompt("router", %{}, nil, :internal, disclosure()) =~
             "## Uninstalled Comma plugins"

    SystemsRuntime.delete_env(:salix_agent, :plugin_install_adapter_mod)
    assert_no_catalog(router_config())
  end

  test "a failed read keeps what the session saw and sends nothing" do
    session = adopt(%{}, first_delta())
    SystemsRuntime.put_env(:salix_agent, :plugin_catalog_test_answer, {:error, :unavailable})
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())
  end

  defp assert_no_catalog(config) do
    case ContextProviders.prepare_activation_delta(%{}, config) do
      :none ->
        :ok

      {:delta, delta} ->
        assert catalog_messages(delta) == []
        refute Map.has_key?(delta.provider_state, "plugin_catalog")
    end
  end

  defp first_delta do
    {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, router_config())
    delta
  end

  defp adopt(session, delta) do
    Map.merge(session, %{
      "context_provider_states" => ContextProviders.adopted_provider_state(delta),
      "messages" => [%{"role" => "assistant", "content" => "earlier reply"}]
    })
  end

  defp catalog_messages(delta) do
    delta
    |> ContextProviders.model_messages()
    |> Enum.filter(&(&1.content =~ "Comma plugin catalog"))
  end

  defp router_config do
    %{
      role: "router",
      tenant_id: "ten1",
      group_id: "grp1",
      tool_disclosure: disclosure(),
      migration_notice_version: MigrationNotice.version()
    }
  end

  defp disclosure,
    do: %{"tools" => [%{"name" => "plugin.request_install", "callable" => true}]}

  defp catalog(installed, uninstalled) do
    SystemsRuntime.put_env(
      :salix_agent,
      :plugin_catalog_test_answer,
      {:ok,
       %{
         "installed" => Enum.map(installed, &entry(&1, &1, "")),
         "uninstalled" => uninstalled
       }}
    )
  end

  defp mac do
    "mac-apps"
    |> entry("Mac apps", "Apps on your Mac.")
    |> Map.put("device_local", true)
  end

  defp entry(id, name, summary),
    do: %{"id" => id, "name" => name, "summary" => summary, "mcp_ids" => []}
end
