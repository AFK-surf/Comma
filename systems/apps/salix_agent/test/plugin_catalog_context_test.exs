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

    [requestable_section, device_section] =
      String.split(message.content, "\nDevice-local", parts: 2)

    assert requestable_section =~ "github"
    assert requestable_section =~ "plugin.request_install("
    assert requestable_section =~ "notion"
    refute requestable_section =~ "mac-apps"
    assert device_section =~ "mac-apps"
    refute device_section =~ "plugin.request_install("

    session = adopt(%{}, delta)
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())
  end

  test "a plugin tells the Router which requests its card answers, installed or not" do
    lark = entry("lark", "Lark", "Messaging.")
    catalog([], [lark])
    session = adopt(%{}, first_delta())

    # A Session that saw the entry without them gets the catalog again.
    catalog([], [Map.put(lark, "install_when", "someone wants lark-cli")])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [message] = catalog_messages(delta)
    assert message.content =~ "someone wants lark-cli"

    # Installed, its card still signs the owner in.
    session = adopt(session, delta)
    installed = Map.put(lark, "install_when", "someone wants lark-cli")
    catalog([installed], [])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [message] = catalog_messages(delta)
    assert message.content =~ "someone wants lark-cli"

    # A Session that knew it installed gets the changed requests too.
    session = adopt(session, delta)
    catalog([Map.put(lark, "install_when", "someone wants a Lark bot")], [])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [message] = catalog_messages(delta)
    assert message.content =~ "someone wants a Lark bot"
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
    assert message.content =~ "notion"
    refute message.content =~ "mac-apps"

    session = adopt(session, delta)
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())

    catalog(["notion"], [entry("github", "GitHub", "Repositories."), mac()])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [message] = catalog_messages(delta)
    assert message.content =~ "plugin.request_install"
    assert message.content =~ "github"

    # Uninstalling a device-local plugin reports it without advertising plugin.request_install.
    session = adopt(session, delta)
    catalog(["notion", "mac-apps"], [entry("github", "GitHub", "Repositories.")])
    {:delta, installed_mac} = ContextProviders.prepare_activation_delta(session, router_config())
    session = adopt(session, installed_mac)

    catalog(["notion"], [entry("github", "GitHub", "Repositories."), mac()])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [message] = catalog_messages(delta)
    assert message.content =~ "device-local"
    assert message.content =~ "mac-apps"
    refute message.content =~ "plugin.request_install("
    refute message.content =~ "github"
  end

  test "a compacted session and an older session without the state get the whole catalog" do
    session = adopt(%{}, first_delta())

    compacted = Map.put(session, "compacted_through", 42)
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(compacted, router_config())
    assert [message] = catalog_messages(delta)
    assert message.content =~ "notion"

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
    end

    assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, router_config())
    assert [_] = catalog_messages(delta)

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
         "installed" => Enum.map(installed, &if(is_map(&1), do: &1, else: entry(&1, &1, ""))),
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
