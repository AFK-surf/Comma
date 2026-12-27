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

  Feishu and Lark also get a card when they are installed but the owner's own
  account is not signed in: the same card then goes on with the scan that is
  missing, and the sign-in ends the call.
  """

  alias Comma.{Accounts, Workspaces}
  alias CommaWeb.{ChannelLinkTools, PluginConnections}
  alias SalixAgent.{GroupContext, PluginStore}
  alias SalixIM.Conversations

  @doc """
  `{:ok, %{"status" => "installed" | "pending", "plugin" => ...}}` for a
  plugin of the requester's Workspace, or an error.
  """
  def start(plugin_id, ctx) do
    with {:ok, user, workspace, target_conversation_id} <- resolve_requester(plugin_id, ctx),
         {:ok, plugins} <- Comma.Plugins.list(user, %{}, workspace["id"]) do
      case Enum.find(plugins, &(&1["id"] == plugin_id)) do
        nil ->
          {:error, {:unknown_plugin, Enum.map(plugins, &listed/1)}}

        %{"installed" => true} = plugin ->
          if PluginConnections.sign_in_needed?(workspace, user["id"], plugin_id),
            do: {:ok, pending(plugin, workspace, target_conversation_id)},
            else: {:ok, installed(plugin)}

        plugin ->
          if device_plugin?(workspace, plugin_id),
            do: {:error, {:device_plugin, plugin["name"]}},
            else: {:ok, pending(plugin, workspace, target_conversation_id)}
      end
    end
  end

  # Whether they can be sent for depends on their grant and the organization's
  # policy at that time: `personal_im` checks both on each call.
  defp installed(%{"id" => id} = plugin) when id in ["feishu", "lark"] do
    %{
      "status" => "installed",
      "plugin" => brief(plugin),
      "message" =>
        "The owner's own #{plugin["name"]} account is signed in to Comma; no CLI, App ID or App Secret is needed. Read with im_api.#{id}.*. This does not say that sending as them is allowed: only the personal_im tools, when you have them, decide that."
    }
  end

  defp installed(plugin), do: %{"status" => "installed", "plugin" => brief(plugin)}

  defp pending(plugin, workspace, target_conversation_id) do
    pending = %{
      "status" => "pending",
      "plugin" => brief(plugin),
      "workspace_id" => workspace["id"]
    }

    if is_binary(target_conversation_id) and target_conversation_id != "",
      do: Map.put(pending, "conversation_id", target_conversation_id),
      else: pending
  end

  defp resolve_requester(plugin_id, ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}
    requested_conv_id = clean_id(ctx[:plugin_install_conversation_id])

    case ChannelLinkTools.owner(ctx) do
      {:ok, user, workspace} ->
        with {:ok, conv_id} <- validate_optional_conversation(workspace, requested_conv_id) do
          {:ok, user, workspace, conv_id}
        end

      {:error, :requester_unknown} ->
        if plugin_id == "app-store-connect" do
          resolve_internal_task_worker_turn(ctx, origin, requested_conv_id)
        else
          {:error, :requester_unknown}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_internal_task_worker_turn(ctx, origin, requested_conv_id) do
    origin_conv_id = clean_id(origin["conversation_id"])
    target_conv_id = requested_conv_id || origin_conv_id

    with true <- origin["provider"] == "internal",
         true <- origin["source_actor_type"] == "agent",
         false <- is_map(origin["triage_investigation"]) or is_map(origin["meeting_preparation"]),
         true <- is_binary(target_conv_id),
         {:ok, workspace} <- Workspaces.get_by_group(ctx[:group_id]),
         group_id = workspace["default_group_id"],
         tenant_id = workspace["salix_tenant_id"],
         false <- SalixStore.TenantProfiles.router_only?(tenant_id),
         {:ok, group} <- GroupContext.get(group_id, tenant_id),
         false <- group["purpose"] == "collaboration",
         :ok <- require_ordinary_task(group_id, target_conv_id),
         :ok <-
           if(is_binary(origin_conv_id) and origin_conv_id != target_conv_id,
             do: require_ordinary_task(group_id, origin_conv_id),
             else: :ok
           ),
         owner_user_id when is_binary(owner_user_id) and owner_user_id != "" <-
           workspace["owner_user_id"],
         {:ok, user} <- Accounts.get_user(owner_user_id) do
      {:ok, user, workspace, target_conv_id}
    else
      {:error, :invalid_conversation} when is_binary(requested_conv_id) ->
        {:error, :invalid_conversation}

      _ ->
        {:error, :requester_unknown}
    end
  end

  defp validate_optional_conversation(_workspace, nil), do: {:ok, nil}

  defp validate_optional_conversation(workspace, conversation_id) do
    case Conversations.get_group_conversation_record(
           workspace["default_group_id"],
           conversation_id
         ) do
      {:ok, %{"kind" => kind}} when kind in ["agent_task", "user_chat"] -> {:ok, conversation_id}
      _ -> {:error, :invalid_conversation}
    end
  end

  defp require_ordinary_task(group_id, conversation_id) do
    case Conversations.get_group_conversation_record(group_id, conversation_id) do
      {:ok, %{"kind" => "agent_task"} = task} ->
        if is_nil(task["triage_investigation"]) and is_nil(task["meeting_preparation"]),
          do: :ok,
          else: {:error, :requester_unknown}

      _ ->
        {:error, :invalid_conversation}
    end
  end

  defp clean_id(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp clean_id(_value), do: nil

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
      "install_when" => plugin["install_when"],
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
