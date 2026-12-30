defmodule Comma.Plugins do
  @moduledoc """
  Product-facing plugin catalog and workspace enablement commands.

  Comma owns workspace authorization and the public response shape. Salix remains
  the source of truth for plugin definitions and group enablement.
  """

  require Logger

  alias Comma.{ClientCapabilities, PluginInstallations, Workspaces}
  alias SalixAgent.{CapabilityRequests, PluginStore}

  @description_max 1_000

  @doc """
  The workspace's plugins. With `client:` (a `Comma.ClientCapabilities`), only
  those offered to that client.
  """
  def list(user, session, workspace_id, opts \\ []) do
    client = Keyword.get(opts, :client)
    locale = opts[:locale] || Comma.Locale.resolve(user, nil)

    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, definitions} <- list_definitions(workspace),
         {:ok, enablements} <- list_enablements(workspace),
         {:ok, installed_plugin_ids} <-
           PluginInstallations.installed_plugin_ids(workspace["id"]) do
      enablement_by_id = Map.new(enablements, &{&1["plugin_id"], &1})

      plugins =
        definitions
        |> Enum.filter(&(product_plugin?(&1) and offered_to_client?(workspace, client, &1)))
        |> Enum.map(fn definition ->
          public_plugin(definition, enablement_by_id, installed_plugin_ids)
          |> Comma.Plugins.Localization.project(definition, locale)
        end)

      {:ok, plugins}
    end
  end

  @doc """
  The Workspace's product plugins as its Router sees them, for a server-side
  caller that already resolved `workspace` from the Router's own Group (no
  member authorization): `{:ok, plugins}` with the fields of `list/4` plus
  `"device_local"` (it installs on the member's own computer) and
  `"mcp_ids"`. Reads the cached Salix catalog and one indexed query of
  `Comma.PluginInstallations`.
  """
  def router_catalog(workspace) when is_map(workspace) do
    with {:ok, definitions} <- list_definitions(workspace),
         {:ok, enablements} <- list_enablements(workspace),
         {:ok, installed_plugin_ids} <-
           PluginInstallations.installed_plugin_ids(workspace["id"]) do
      enablement_by_id = Map.new(enablements, &{&1["plugin_id"], &1})

      plugins =
        definitions
        |> Enum.filter(&product_plugin?/1)
        |> Enum.map(fn definition ->
          plugin = public_plugin(definition, enablement_by_id, installed_plugin_ids)

          plugin
          |> Map.put("device_local", device_local?(definition))
          |> Map.put("mcp_ids", mcp_ids(definition, plugin))
          |> Map.put("install_when", definition["install_when"])
        end)

      {:ok, plugins}
    end
  end

  defp mcp_ids(definition, plugin) do
    setup_ids =
      definition
      |> get_in(["setup", "mcps"])
      |> List.wrap()
      |> Enum.map(&(is_map(&1) && &1["mcp_id"]))
      |> Enum.filter(&is_binary/1)

    Enum.uniq(Enum.map(plugin["mcps"], & &1["id"]) ++ setup_ids)
  end

  defp device_local?(definition) do
    definition
    |> get_in(["setup", "connections"])
    |> List.wrap()
    |> Enum.any?(&match?(%{"kind" => "device_client"}, &1))
  end

  @doc "`:ok` when the plugin is offered to `client`; not found otherwise."
  def offered(user, session, workspace_id, plugin_id, client) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- validate_plugin_id(plugin_id),
         {:ok, definition} <- get_product_definition(workspace, plugin_id) do
      if offered_to_client?(workspace, client, definition), do: :ok, else: {:error, :not_found}
    end
  end

  defp offered_to_client?(_workspace, client, definition) do
    ClientCapabilities.allows?(client, definition)
  end

  @doc """
  Installs a plugin in the workspace. Every Router call waiting for it
  (`plugin.request_install`, a card in the Router chat) then returns installed,
  however the person installed it.
  """
  def install(user, session, workspace_id, plugin_id, opts \\ []) do
    with :ok <- ensure_legacy_install_preconditions(user, session, workspace_id, plugin_id),
         {:ok, plugin} <- install_record_only(user, session, workspace_id, plugin_id, opts) do
      settle_install_requests(workspace_id, plugin_id, user)
      {:ok, plugin}
    end
  end

  @deferred_settlements {__MODULE__, :deferred_install_settlements}

  @doc """
  Runs `transaction`, a function that runs one `Comma.Repo` transaction and
  returns its result. An `install/4` inside it ends the waiting
  `plugin.request_install` calls only after that transaction committed
  (`{:ok, _}`), so a woken Router reads the committed installation; a rolled
  back transaction ends none. Called inside another `Comma.Repo` transaction,
  it cannot see the commit, so installs end the calls at once as before.
  """
  def settling_installs_after_commit(transaction) when is_function(transaction, 0) do
    if Process.get(@deferred_settlements) != nil or Comma.Repo.in_transaction?() do
      transaction.()
    else
      Process.put(@deferred_settlements, [])

      try do
        result = transaction.()
        deferred = Process.get(@deferred_settlements, [])
        Process.delete(@deferred_settlements)

        if match?({:ok, _}, result) do
          deferred
          |> Enum.reverse()
          |> Enum.uniq_by(fn {ws_id, pid, _} -> {ws_id, pid} end)
          |> Enum.each(fn {workspace_id, plugin_id, locale} ->
            end_install_requests(workspace_id, plugin_id, locale)
          end)
        end

        result
      after
        Process.delete(@deferred_settlements)
      end
    end
  end

  @doc """
  Ends every Router call waiting for the plugin as installed. An install ends
  them itself; an installed Feishu or Lark ends them when its owner signs in.
  """
  def settle_install_requests(workspace_id, plugin_id, user \\ nil) do
    locale = Comma.Locale.resolve(user, nil)

    case Process.get(@deferred_settlements) do
      deferred when is_list(deferred) ->
        Process.put(@deferred_settlements, [{workspace_id, plugin_id, locale} | deferred])

      nil ->
        end_install_requests(workspace_id, plugin_id, locale)
    end
  end

  @doc """
  Enables the plugin in Salix and marks it installed in `Comma.Repo` without
  settling `plugin.request_install` cards. Used by two-phase commit-ordered
  reconcilers (`CommaWeb.PluginConnections`) that settle cards strictly after
  the `Comma.Repo` transaction commits.
  """
  def install_record_only(user, session, workspace_id, plugin_id, opts \\ []) do
    with {:ok, plugin} <- mutate(user, session, workspace_id, plugin_id, :enable_group, opts),
         :ok <- PluginInstallations.mark_installed(workspace_id, plugin_id) do
      {:ok, Map.put(plugin, "installed", true)}
    end
  end

  defp ensure_legacy_install_preconditions(user, session, workspace_id, "google-colab") do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      if SalixAgent.Colab.Account.has_active_account?(
           workspace["salix_tenant_id"],
           workspace["default_group_id"]
         ) do
        :ok
      else
        {:error, {:precondition_failed, "Connect a Google Colab account first."}}
      end
    end
  end

  defp ensure_legacy_install_preconditions(_user, _session, _workspace_id, _plugin_id), do: :ok

  # Never changes the install's result. Runs strictly after any Comma.Repo
  # transaction commits via `settling_installs_after_commit/1`.
  defp end_install_requests(workspace_id, plugin_id, locale) do
    with {:ok, workspace} <- Workspaces.get(workspace_id) do
      _ = Comma.HomeOnboarding.seed_for_plugin(workspace, plugin_id, nil, locale: locale)

      CapabilityRequests.complete_plugin_install(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        plugin_id
      )
    end
  rescue
    error ->
      Logger.warning("plugin install requests not ended: #{Exception.message(error)}")
      :ok
  end

  def uninstall(user, session, workspace_id, plugin_id, opts \\ []) do
    with {:ok, plugin} <- uninstall_record_only(user, session, workspace_id, plugin_id, opts) do
      _ = maybe_cleanup_home_widget_for_plugin(user, workspace_id, plugin_id)
      {:ok, plugin}
    end
  end

  defp maybe_cleanup_home_widget_for_plugin(user, workspace_id, plugin_id) do
    case Workspaces.get(workspace_id) do
      {:ok, workspace} ->
        Comma.HomeOnboarding.cleanup_for_uninstalled_plugin(workspace, plugin_id, user: user)

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  @doc """
  Disables the plugin in Salix and marks it uninstalled in `Comma.Repo`.
  """
  def uninstall_record_only(user, session, workspace_id, plugin_id, opts \\ []) do
    with {:ok, plugin} <- mutate(user, session, workspace_id, plugin_id, :disable_group, opts),
         :ok <- PluginInstallations.mark_uninstalled(workspace_id, plugin_id) do
      {:ok, Map.put(plugin, "installed", false)}
    end
  end

  defp mutate(user, session, workspace_id, plugin_id, operation, opts) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- validate_plugin_id(plugin_id),
         {:ok, _definition} <- get_product_definition(workspace, plugin_id),
         {:ok, _enablement} <-
           apply(PluginStore, operation, [
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             plugin_id
           ]),
         {:ok, plugins} <- list(user, session, workspace_id, Keyword.take(opts, [:locale])),
         plugin when not is_nil(plugin) <- Enum.find(plugins, &(&1["id"] == plugin_id)) do
      {:ok, plugin}
    else
      nil -> {:error, :not_found}
      {:error, :not_found} -> {:error, :not_found}
      {:error, {:bad_request, _message} = reason} -> {:error, reason}
      {:error, _reason} -> {:error, :plugins_unavailable}
    end
  end

  defp get_product_definition(workspace, plugin_id) do
    case PluginStore.get_definition(
           workspace["salix_tenant_id"],
           workspace["default_group_id"],
           plugin_id
         ) do
      {:ok, definition} when is_map(definition) ->
        if product_plugin?(definition), do: {:ok, definition}, else: {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, _reason} ->
        {:error, :plugins_unavailable}

      _other ->
        {:error, :plugins_unavailable}
    end
  end

  defp list_definitions(workspace) do
    case PluginStore.list_raw_definitions(
           workspace["salix_tenant_id"],
           workspace["default_group_id"]
         ) do
      {:ok, definitions} when is_list(definitions) -> {:ok, Enum.filter(definitions, &is_map/1)}
      {:error, _reason} -> {:error, :plugins_unavailable}
      _other -> {:error, :plugins_unavailable}
    end
  end

  defp list_enablements(workspace) do
    case PluginStore.list_group_enablements(
           workspace["salix_tenant_id"],
           workspace["default_group_id"]
         ) do
      {:ok, enablements} when is_list(enablements) ->
        {:ok, Enum.filter(enablements, &is_map/1)}

      {:error, _reason} ->
        {:error, :plugins_unavailable}

      _other ->
        {:error, :plugins_unavailable}
    end
  end

  # System runtime packages are implementation details unless they declare an
  # integration setup surface. Tenant/group definitions remain product-owned.
  # Lark and Feishu install by a scan that makes the member's own bot app
  # (`CommaWeb.PluginConnections`). App Store Connect installs in one click with
  # no manual credential form and connects in-task via Comma Browser when needed.
  @doc false
  def product_plugin?(%{"plugin_id" => id})
      when id in ["lark", "feishu", "app-store-connect"],
      do: true

  def product_plugin?(%{"owner_scope" => "system"} = definition) do
    get_in(definition, ["setup", "type"]) == "integration" or
      get_in(definition, ["setup_status", "type"]) == "integration"
  end

  def product_plugin?(_definition), do: true

  defp public_plugin(definition, enablement_by_id, installed_plugin_ids) do
    description =
      if definition["owner_scope"] == "system" and definition["plugin_id"] == "x-twitter",
        do: "Read public X posts, users, news, and trends with an App-only Bearer Token.",
        else: clean_description(definition["description"])

    refs = definition["refs"] || %{}
    mcp_names = setup_mcp_names(definition)

    %{
      "id" => definition["plugin_id"],
      "name" => nonblank(definition["name"], definition["plugin_id"]),
      # A short line of its own where it has one, else its description.
      "summary" => nonblank(clean_description(definition["summary"]), description),
      "description" => description,
      "brand" => get_in(definition, ["ui", "brand"]),
      "category" => category(definition),
      # Product "installed" means the workspace has explicitly opted into the
      # plugin. System default_enabled controls runtime availability, but does
      # not mean the user connected or installed an integration.
      "installed" => installed?(definition, enablement_by_id, installed_plugin_ids),
      "locked" => definition["locked"] == true,
      "credentialSetup" => credential_setup(definition),
      "toolGroups" => tool_groups?(definition),
      # It connects still.fail stations, each listed and disconnected on its
      # own (`CommaWeb.PluginConnections.stillfail_stations/4`).
      "stations" => stillfail?(definition),
      "mcps" => resources(refs["mcp_refs"], "mcp_id", mcp_names),
      "skills" => resources(refs["skill_refs"], "skill_id", %{})
    }
  end

  defp stillfail?(definition),
    do:
      Enum.any?(
        get_in(definition, ["setup", "connections"]) || [],
        &(&1["kind"] == "stillfail_connect")
      )

  # Its MCP has families of tools to switch on and off (PluginSetup.tool_groups/3).
  defp tool_groups?(definition) do
    definition
    |> get_in(["setup", "mcps"])
    |> List.wrap()
    |> Enum.any?(&match?(%{"tool_groups" => %{"groups" => [_ | _]}}, &1))
  end

  defp credential_setup(definition) do
    setup = definition["setup"] || %{}

    connection_id =
      if definition["plugin_id"] == "x-twitter",
        do: "x-api-key",
        else: setup["default_connection"]

    case Enum.find(setup["connections"] || [], &(&1["id"] == connection_id)) do
      %{"kind" => "mcp_api_key"} = connection ->
        %{
          "key" => connection["config_key"],
          "label" => connection["credential_label"],
          "helpUrl" => connection["help_url"]
        }

      # The line a still.fail station connects with, shown at install
      # (`Salix.Control.PluginSetup`).
      %{"kind" => "stillfail_connect"} = connection ->
        %{
          "key" => "STILLFAIL_CONNECT_LINE",
          "label" => connection["credential_label"],
          "helpUrl" => connection["help_url"],
          "format" => "show"
        }

      _ ->
        nil
    end
  end

  defp installed?(%{"locked" => true}, _enablement_by_id, _installed_plugin_ids), do: true

  defp installed?(definition, enablement_by_id, installed_plugin_ids) do
    case Map.get(enablement_by_id, definition["plugin_id"]) do
      %{"enabled" => true} -> MapSet.member?(installed_plugin_ids, definition["plugin_id"])
      _missing_or_disabled -> false
    end
  end

  defp category(definition) do
    nonblank(get_in(definition, ["ui", "category"]), "Integrations")
  end

  defp setup_mcp_names(definition) do
    definition
    |> get_in(["setup", "mcps"])
    |> List.wrap()
    |> Enum.reduce(%{}, fn
      mcp, names when is_map(mcp) ->
        id = nonblank(mcp["mcp_id"], mcp["id"])
        name = nonblank(mcp["name"], mcp["alias"])

        if id == "" or name == "", do: names, else: Map.put_new(names, id, name)

      _mcp, names ->
        names
    end)
  end

  defp resources(values, id_key, names_by_id) when is_list(values) do
    values
    |> Enum.map(&resource(&1, id_key, names_by_id))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1["id"])
  end

  defp resources(_values, _id_key, _names_by_id), do: []

  defp resource(value, _id_key, names_by_id) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      id -> %{"id" => id, "name" => nonblank(names_by_id[id], id)}
    end
  end

  defp resource(value, id_key, names_by_id) when is_map(value) do
    id = nonblank(value[id_key], value["id"])

    if id == "" do
      nil
    else
      setup_name = nonblank(names_by_id[id], id)
      name = nonblank(value["name"], nonblank(value["alias"], setup_name))
      %{"id" => id, "name" => name}
    end
  end

  defp resource(_value, _id_key, _names_by_id), do: nil

  defp clean_description(value) when is_binary(value),
    do: value |> String.trim() |> String.slice(0, @description_max)

  defp clean_description(_value), do: ""

  defp validate_plugin_id(plugin_id) when is_binary(plugin_id) do
    if String.trim(plugin_id) == "", do: {:error, {:bad_request, "plugin is required"}}, else: :ok
  end

  defp validate_plugin_id(_plugin_id), do: {:error, {:bad_request, "plugin is required"}}

  defp nonblank(value, fallback) when is_binary(value) do
    case String.trim(value) do
      "" when is_binary(fallback) -> String.trim(fallback)
      "" -> ""
      clean -> clean
    end
  end

  defp nonblank(_value, fallback) when is_binary(fallback), do: String.trim(fallback)
  defp nonblank(_value, _fallback), do: ""
end
