defmodule SalixAgent.PluginInstallSummary do
  @moduledoc """
  What an installed plugin unlocks, for the `plugin.request_install` result
  (`SalixAgent.CapabilityRequests.complete_plugin_install/3`): the tool refs
  of its definition and the tools its MCP bindings discovered
  (`"newly_available_tools"`), and those bindings (`"mcp_bindings"`). With
  it, the Router calls the new tools without a `help` or `mcp.list` round.

  It reads the Group's cached plugin definition and its MCP bindings once per
  settlement. A failed read leaves the part out; it never changes the
  settlement.
  """

  require Logger

  alias SalixAgent.PluginStore

  @max_tools 40
  @max_bindings 10

  @doc """
  `%{"newly_available_tools" => [...], "mcp_bindings" => [...]}`, either part
  absent when unknown. `agent_id` is the waiting Router's, which scopes the MCP
  binding read to its Group.
  """
  @spec summary(String.t(), String.t(), String.t(), String.t() | nil) :: map()
  def summary(tenant_id, group_id, plugin_id, agent_id) do
    case PluginStore.get_definition(tenant_id, group_id, plugin_id) do
      {:ok, %{} = definition} ->
        bindings = bindings(definition, agent_id)

        tools =
          (List.wrap(get_in(definition, ["refs", "tool_refs"])) ++
             Enum.flat_map(bindings, & &1.tools))
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()
          |> Enum.take(@max_tools)

        %{}
        |> put_nonempty("newly_available_tools", tools)
        |> put_nonempty("mcp_bindings", Enum.map(bindings, & &1.binding))

      _unreadable ->
        %{}
    end
  rescue
    error ->
      Logger.warning("plugin install summary failed: #{Exception.message(error)}")
      %{}
  catch
    :exit, reason ->
      Logger.warning("plugin install summary failed: #{inspect(reason)}")
      %{}
  end

  defp bindings(definition, agent_id) do
    mcp_ids = mcp_ids(definition)
    provider = SystemsRuntime.get_env(:salix_agent, :mcp_provider_mod)

    with [_ | _] <- mcp_ids,
         true <- is_binary(agent_id) and agent_id != "" and not is_nil(provider),
         true <- Code.ensure_loaded?(provider) and function_exported?(provider, :list_bindings, 1),
         {:ok, bindings} when is_list(bindings) <- provider.list_bindings(agent_id) do
      bindings
      |> Enum.filter(&(is_map(&1) and &1["mcp_id"] in mcp_ids and &1["enabled"] != false))
      |> Enum.take(@max_bindings)
      |> Enum.map(fn binding ->
        %{
          binding:
            %{
              "binding_id" => binding["binding_id"],
              "alias" => binding["alias"],
              "name" => binding["name"],
              "status" => get_in(binding, ["connection", "status"]) || "configured"
            }
            |> Map.reject(fn {_key, value} -> is_nil(value) end),
          tools:
            binding
            |> get_in(["connection", "discovered", "tools"])
            |> List.wrap()
            |> Enum.map(&(is_map(&1) && &1["operation_id"]))
        }
      end)
    else
      _none -> []
    end
  end

  defp mcp_ids(definition) do
    refs =
      definition
      |> get_in(["refs", "mcp_refs"])
      |> List.wrap()
      |> Enum.map(fn
        %{"mcp_id" => id} -> id
        id -> id
      end)

    setup =
      definition
      |> get_in(["setup", "mcps"])
      |> List.wrap()
      |> Enum.map(&(is_map(&1) && &1["mcp_id"]))

    (refs ++ setup) |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()
  end

  defp put_nonempty(map, _key, []), do: map
  defp put_nonempty(map, key, value), do: Map.put(map, key, value)
end
