defmodule CommaWeb.PluginInstallTools do
  @moduledoc """
  The Comma side of the `plugin.request_install` Router tool
  (`SalixAgent.Tools.PluginInstall`): a Workspace owner installs a plugin
  from the Router chat, on a card there, the way the Plugins page installs
  it.

  The requester is the Workspace owner the turn's message came from
  (`CommaWeb.ChannelLinkTools.owner/1`); nobody else installs. The catalog
  is the Workspace's own (`Comma.Plugins.list/4`). A plugin that runs on the
  member's own computer (a `device_client` connection: the Mac apps,
  Blender) is installed from Comma on that computer, so it gets no card.
  The card's install is the Plugins page's; `Comma.Plugins.install/4` ends
  every call waiting for the plugin.
  """

  alias Comma.Workspaces
  alias CommaWeb.ChannelLinkTools
  alias SalixAgent.PluginStore

  @doc """
  `{:ok, %{"status" => "installed" | "pending", "plugin" => ...}}` for a
  plugin of the requester's Workspace, or an error.
  """
  def start(plugin_id, ctx) do
    with {:ok, user, workspace} <- ChannelLinkTools.owner(ctx),
         {:ok, plugins} <- Comma.Plugins.list(user, %{}, workspace["id"]) do
      case Enum.find(plugins, &(&1["id"] == plugin_id)) do
        nil ->
          {:error, {:unknown_plugin, Enum.map(plugins, &listed/1)}}

        %{"installed" => true} = plugin ->
          {:ok, %{"status" => "installed", "plugin" => brief(plugin)}}

        plugin ->
          if device_plugin?(workspace, plugin_id),
            do: {:error, {:device_plugin, plugin["name"]}},
            else:
              {:ok,
               %{
                 "status" => "pending",
                 "plugin" => brief(plugin),
                 "workspace_id" => workspace["id"]
               }}
      end
    end
  end

  @doc """
  The Router's product plugin catalog (`SalixAgent.PluginCatalog`) for the
  Workspace whose Group is `group_id`: `{:ok, %{"installed" => entries,
  "uninstalled" => entries}}`, or an error. The Group comes from the
  Router's own session configuration, not from a model argument.
  """
  def router_catalog(%{tenant_id: tenant_id, group_id: group_id}) do
    if catalog_repo_available?() do
      with {:ok, workspace} <- Workspaces.get_by_group(group_id),
           true <- workspace["salix_tenant_id"] == tenant_id || {:error, :not_found},
           {:ok, plugins} <- Comma.Plugins.router_catalog(workspace) do
        {installed, uninstalled} = Enum.split_with(plugins, &(&1["installed"] == true))

        {:ok,
         %{
           "installed" => Enum.map(installed, &catalog_entry/1),
           "uninstalled" => Enum.map(uninstalled, &catalog_entry/1)
         }}
      end
    else
      {:error, :not_found}
    end
  end

  # Simulated Salix worlds (`SystemsSim`) and standalone Salix runs do not own
  # `Comma.Repo`; touching the host Repo pool from a simulated process blocks
  # the simulation scheduler.
  defp catalog_repo_available? do
    is_nil(:persistent_term.get(SystemsSim.Scheduler, nil)) and
      is_pid(SystemsRuntime.Proc.whereis(Comma.Repo))
  end

  defp catalog_entry(plugin) do
    %{
      "id" => plugin["id"],
      "name" => plugin["name"],
      "summary" => first_sentence(plugin["description"]),
      "device_local" => plugin["device_local"] == true,
      "mcp_ids" => plugin["mcp_ids"] || []
    }
  end

  # One line per plugin keeps the catalog short.
  defp first_sentence(text) when is_binary(text) do
    case Regex.run(~r/\A.*?[.。](?=\s|\z)/su, String.trim(text)) do
      [sentence] -> sentence
      nil -> String.trim(text)
    end
  end

  defp first_sentence(_text), do: ""

  defp device_plugin?(workspace, plugin_id) do
    case PluginStore.get_definition(
           workspace["salix_tenant_id"],
           workspace["default_group_id"],
           plugin_id
         ) do
      {:ok, %{} = definition} ->
        definition
        |> get_in(["setup", "connections"])
        |> List.wrap()
        |> Enum.any?(&match?(%{"kind" => "device_client"}, &1))

      _unreadable ->
        false
    end
  end

  defp brief(plugin),
    do: %{"id" => plugin["id"], "name" => plugin["name"], "brand" => plugin["brand"]}

  defp listed(plugin),
    do: %{"id" => plugin["id"], "name" => plugin["name"], "installed" => plugin["installed"]}
end
