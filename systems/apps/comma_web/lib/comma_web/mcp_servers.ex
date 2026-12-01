defmodule CommaWeb.McpServers do
  @moduledoc """
  The MCP servers a workspace's owner connected by address, listed beside the
  plugin catalog: every workspace binding of a tenant's own MCP definition,
  whether it was added here or by an Agent through `mcp_manager`. Bindings of
  system definitions belong to their plugins and are not offered here.
  """

  alias Comma.Workspaces
  alias CommaWeb.TenantConfigWrites
  alias Salix.Control.RemoteMCPOAuth
  alias SalixMCP.{Gateway, Store, URLPolicy}

  # A server that refuses Streamable HTTP may still speak the older SSE.
  @transports ~w(streamable-http sse)
  @connected ~w(running degraded)
  @needs_authorization ~w(not_authorized reauthorization_required authorization_pending)
  @operation "mcp_definition_create"

  def list(user, session, workspace_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      snapshot(workspace)
    end
  end

  def bind(user, session, workspace_id, mcp_id) do
    with {:ok, workspace} <- authorize_team_workspace(user, session, workspace_id),
         {:ok, binding} <-
           Store.bind_tenant_definition(tenant(workspace), group(workspace), mcp_id),
         {:ok, binding} <- connect_bound_server(workspace, binding) do
      answer(workspace, binding, fn -> :ok end, &snapshot/1)
    end
  end

  defp connect_bound_server(workspace, binding) do
    if status(binding) == "failed" or binding["enabled"] == false do
      connect_binding(workspace, binding)
    else
      {:ok, binding}
    end
  end

  def update_definition(user, session, workspace_id, mcp_id, attrs) do
    with {:ok, workspace} <- authorize_team_workspace(user, session, workspace_id),
         :ok <-
           TenantConfigWrites.authorize_client(user, session, workspace, "update_mcp_definition"),
         {:ok, _definition} <- Store.update_remote_definition(tenant(workspace), mcp_id, attrs) do
      snapshot(workspace)
    end
  end

  def delete_definition(user, session, workspace_id, mcp_id) do
    with {:ok, workspace} <- authorize_team_workspace(user, session, workspace_id),
         :ok <-
           TenantConfigWrites.authorize_client(user, session, workspace, "delete_mcp_definition"),
         {:ok, count} <-
           Store.delete_definition(tenant(workspace), mcp_id, &RemoteMCPOAuth.disconnect/3),
         {:ok, snapshot} <- snapshot(workspace) do
      {:ok, Map.put(snapshot, "removed_bindings_count", count)}
    end
  end

  defp authorize_team_workspace(user, session, workspace_id) do
    case Workspaces.authorize(user, session, workspace_id) do
      {:ok, %{"kind" => "team"} = workspace} -> {:ok, workspace}
      {:ok, _workspace} -> {:error, :not_found}
      {:error, :workspace_unavailable} -> {:error, :team_workspace_inactive}
      {:error, _} = error -> error
    end
  end

  @doc "Connects a server by its address; `authorizationUrl` when it asks for an OAuth sign-in."
  def add(user, session, workspace_id, attrs) when is_map(attrs) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, url} <- address(attrs["url"]) do
      name = display_name(attrs["name"], url)
      alias_name = binding_alias(name, url)

      creator = fn ->
        with :ok <- TenantConfigWrites.authorize_client(user, session, workspace, @operation) do
          if workspace["kind"] == "team", do: URLPolicy.validate_public_http_url(url), else: :ok
        end
      end

      with :ok <- alias_free(workspace, alias_name),
           {:ok, binding} <-
             connect_first(workspace, name, url, alias_name, @transports, creator) do
        answer(workspace, binding, fn ->
          Gateway.delete_binding(tenant(workspace), group(workspace), binding["binding_id"])
        end)
      end
    end
  end

  def add(_user, _session, _workspace_id, _attrs), do: {:error, {:bad_request, "invalid_mcp_url"}}

  @doc "Connects a listed server again; `authorizationUrl` when it needs a new sign-in."
  def connect(user, session, workspace_id, binding_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, binding} <- listed_binding(workspace, binding_id),
         {:ok, refreshed} <- connect_binding(workspace, binding) do
      answer(workspace, refreshed, fn -> :ok end)
    end
  end

  defp connect_binding(workspace, %{"binding_id" => binding_id} = binding) do
    with :ok <- enable(workspace, binding),
         {:ok, _connection} <-
           Gateway.refresh_binding(tenant(workspace), group(workspace), binding_id),
         {:ok, refreshed} <- Store.get_binding(tenant(workspace), group(workspace), binding_id) do
      {:ok, Store.public_binding_with_connection(refreshed)}
    end
  end

  def remove(user, session, workspace_id, binding_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, _binding} <- listed_binding(workspace, binding_id),
         :ok <- RemoteMCPOAuth.disconnect(tenant(workspace), group(workspace), binding_id),
         :ok <- Gateway.delete_binding(tenant(workspace), group(workspace), binding_id) do
      {:ok, %{"servers" => servers(workspace)}}
    end
  end

  defp connect_first(_workspace, _name, _url, _alias_name, [], _creator),
    do: {:error, {:bad_request, "mcp_server_unreachable"}}

  defp connect_first(workspace, name, url, alias_name, [transport | rest], creator) do
    with {:ok, definition} <- definition_for(workspace, name, url, transport, creator),
         {:ok, binding} <-
           Gateway.create_binding(tenant(workspace), group(workspace), %{
             "mcp_id" => definition["mcp_id"],
             "alias" => alias_name,
             "target_ref" => definition |> remote() |> Map.fetch!("target_ref"),
             "placement" => "server"
           }) do
      if status(binding) == "failed" do
        _ = Gateway.delete_binding(tenant(workspace), group(workspace), binding["binding_id"])
        connect_first(workspace, name, url, alias_name, rest, creator)
      else
        {:ok, binding}
      end
    end
  end

  # Adding a server again after removing it uses its definition again. The
  # definition is the Tenant's, so a new one is a Tenant-level write
  # (`CommaWeb.TenantConfigWrites`): in a Team Workspace only an org owner or
  # admin makes one. Anyone binds a definition the Tenant already has at that
  # address, whatever its name.
  defp definition_for(workspace, name, url, transport, creator) do
    definitions = tenant_definitions(tenant(workspace))

    same_address? = fn definition ->
      remote = remote(definition)
      remote["url"] == url and remote["transport"] == transport
    end

    existing =
      Enum.find(definitions, &(&1["name"] == name and same_address?.(&1))) ||
        if(workspace["kind"] == "team", do: Enum.find(definitions, same_address?))

    case existing do
      nil ->
        with :ok <- creator.() do
          Store.create_definition(%{
            "tenant_id" => tenant(workspace),
            "name" => name,
            "url" => url,
            "transport" => transport
          })
        end

      definition ->
        {:ok, definition}
    end
  end

  defp answer(workspace, binding, undo, read_snapshot \\ &group_snapshot/1) do
    if status(binding) == "needs_authorization" do
      case RemoteMCPOAuth.start_authorization(
             tenant(workspace),
             group(workspace),
             binding["binding_id"],
             %{}
           ) do
        {:ok, %{"authorization_url" => url}} ->
          with {:ok, result} <- read_snapshot.(workspace) do
            {:ok, Map.put(result, "authorizationUrl", url)}
          end

        {:error, _reason} ->
          _ = undo.()
          {:error, {:bad_request, "mcp_server_authorization_unavailable"}}
      end
    else
      read_snapshot.(workspace)
    end
  end

  defp group_snapshot(workspace), do: {:ok, %{"servers" => servers(workspace)}}

  defp snapshot(%{"kind" => "team"} = workspace) do
    definitions = tenant_definitions(tenant(workspace))

    bindings =
      Store.list_group_bindings(tenant(workspace), group(workspace), include_disabled: true)

    bound_ids = MapSet.new(bindings, & &1["mcp_id"])

    with {:ok, counts} <- Store.tenant_definition_binding_counts(tenant(workspace), definitions) do
      organization_servers =
        Enum.map(definitions, fn %{"mcp_id" => id} = definition ->
          remote = remote(definition)

          %{
            "id" => id,
            "name" => definition["name"],
            "url" => organization_url(remote["url"]),
            "transport" => remote["transport"],
            "auth_type" => remote["auth_type"],
            "bound" => MapSet.member?(bound_ids, id),
            "bound_groups_count" => Map.get(counts, id, 0)
          }
        end)

      {:ok,
       %{
         "servers" => servers(definitions, bindings),
         "organization_servers" => organization_servers
       }}
    end
  end

  defp snapshot(workspace), do: group_snapshot(workspace)

  defp organization_url(url) when is_binary(url) do
    %{URI.parse(url) | userinfo: nil, fragment: nil} |> URI.to_string()
  end

  defp organization_url(_url), do: nil

  defp servers(workspace) do
    definitions = tenant_definitions(tenant(workspace))

    bindings =
      Store.list_group_bindings(tenant(workspace), group(workspace), include_disabled: true)

    servers(definitions, bindings)
  end

  defp servers(definitions, bindings) do
    definitions = Map.new(definitions, &{&1["mcp_id"], &1})

    Enum.flat_map(bindings, fn binding ->
      case definitions[binding["mcp_id"]] do
        nil -> []
        definition -> [server(definition, binding)]
      end
    end)
  end

  defp server(definition, binding) do
    %{
      "id" => binding["binding_id"],
      "name" => definition["name"],
      "url" => remote(definition)["url"],
      "status" => status(binding),
      "tools" => length(get_in(binding, ["connection", "discovered", "tools"]) || [])
    }
  end

  defp status(binding) do
    case get_in(binding, ["connection", "status"]) do
      status when status in @connected -> "connected"
      status when status in @needs_authorization -> "needs_authorization"
      _status -> "failed"
    end
  end

  defp tenant_definitions(tenant_id) do
    tenant_id
    |> Store.list_definitions()
    |> Enum.filter(&(&1["scope"] == "tenant"))
  end

  defp remote(definition) do
    get_in(definition, ["server_metadata", "remotes"]) |> List.wrap() |> List.first() || %{}
  end

  defp listed_binding(workspace, binding_id) do
    with {:ok, binding} <- Store.get_binding(tenant(workspace), group(workspace), binding_id),
         {:ok, %{"tenant_id" => owner}} when owner != "" <-
           Store.get_definition(binding["mcp_id"], tenant(workspace)) do
      {:ok, binding}
    else
      _ -> {:error, :not_found}
    end
  end

  defp enable(_workspace, %{"enabled" => enabled}) when enabled != false, do: :ok

  defp enable(workspace, binding) do
    with {:ok, _binding} <-
           Gateway.set_binding_enabled(
             tenant(workspace),
             group(workspace),
             binding["binding_id"],
             true
           ),
         do: :ok
  end

  defp alias_free(workspace, alias_name) do
    case Store.find_binding_by_alias(tenant(workspace), group(workspace), alias_name) do
      {:error, :not_found} -> :ok
      {:ok, _binding} -> {:error, {:bad_request, "mcp_server_exists"}}
    end
  end

  defp address(value) when is_binary(value) do
    url = String.trim(value)

    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        {:ok, url}

      _uri ->
        {:error, {:bad_request, "invalid_mcp_url"}}
    end
  end

  defp address(_value), do: {:error, {:bad_request, "invalid_mcp_url"}}

  defp display_name(name, url) when is_binary(name) do
    case String.trim(name) do
      "" -> URI.parse(url).host
      trimmed -> trimmed
    end
  end

  defp display_name(_name, url), do: URI.parse(url).host

  # A name with no latin letters has an empty alias; the host names the tools then.
  defp binding_alias(name, url) do
    case Store.normalize_alias(name) do
      "mcp" -> Store.normalize_alias(URI.parse(url).host)
      alias_name -> alias_name
    end
  end

  defp tenant(workspace), do: workspace["salix_tenant_id"]
  defp group(workspace), do: workspace["default_group_id"]
end
