defmodule CommaWeb.SalixClient do
  require Ecto.Query
  require SystemsRuntime.Proc

  @moduledoc false

  @behaviour Comma.Salix.Client

  alias SalixAgent.{AgentModel, ModelChoice, TaskModel, TaskPlace}

  # Whole reads held in memory: workspace files and Agent resources. A message
  # attachment is streamed instead (`stream_agent_blob/4`) and has no such bound.
  @max_workspace_file_read_bytes 10_000_001

  @impl true
  def provision_workspace_scope(workspace) when is_map(workspace) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]
    router_agent_id = workspace["router_agent_id"]

    billing_owner = %{
      "surface" => "comma",
      "vm_profile_key" => "cf-standard-1",
      "product_owner_type" => "workspace",
      "product_owner_id" => workspace["id"],
      "billing_account_id" => workspace["billing_account_id"],
      "salix_tenant_id" => tenant_id,
      "salix_group_id" => group_id,
      "router_agent_id" => router_agent_id,
      "charge_policy" => "platform_paid"
    }

    with :ok <- ensure_default_platform_models(),
         :ok <- ensure_workspace_tenant(workspace),
         :ok <-
           ensure_salix_group(group_id, tenant_id, %{
             "group_id" => group_id,
             "name" => workspace["name"],
             "billing_owner" => billing_owner
           }),
         :ok <- maybe_retire_team_cloud_vm(workspace, group_id, tenant_id),
         :ok <-
           ensure_salix_agent(
             router_agent_id,
             tenant_id,
             %{
               "agent_id" => router_agent_id,
               "group_id" => group_id,
               "name" => workspace["name"] <> " Router",
               "role" => "router",
               "purpose" => router_purpose(workspace)
             }
           ),
         :ok <- ensure_salix_group_router_if_absent(group_id, tenant_id, router_agent_id) do
      :ok
    end
  end

  # A Workspace gets only its Router agent here. Its Tasks run on its Group's
  # Task agent (`SalixAgent.TaskAgent`), which Salix makes when the first Task
  # needs it; a stored default Worker id is no longer provisioned or checked.

  defp router_purpose(%{"kind" => "guest"}), do: SalixStore.TenantProfiles.guest_router_purpose()
  defp router_purpose(_workspace), do: SalixAgent.ToolPolicy.comma_router_purpose()

  @impl true
  def ensure_guest_tenant(tenant_id, dependency_max_children)
      when is_binary(tenant_id) and is_integer(dependency_max_children) do
    # The profile must exist before any guest Router is created in the Tenant.
    with :ok <-
           ensure_salix_tenant(tenant_id, %{"tenant_id" => tenant_id, "name" => "Comma guests"}),
         {:ok, _profile} <-
           SalixStore.TenantProfiles.put_router_only(tenant_id, dependency_max_children) do
      :ok
    end
  end

  @impl true
  def list_router_session_transcript(workspace, opts \\ []) when is_map(workspace) do
    limit = Keyword.get(opts, :limit, 200)

    case router_session_transcript(workspace, limit) do
      {:ok, [_ | _] = messages} ->
        {:ok, messages}

      {:ok, []} ->
        router_conversation_im_transcript(workspace, limit)

      other ->
        other
    end
  end

  defp router_session_transcript(workspace, limit) do
    with {:ok, router} <-
           SalixAgent.Control.get_including_archived(
             workspace["router_agent_id"],
             workspace["salix_tenant_id"]
           ),
         {:ok, session_id} <- SalixStore.RuntimeIds.persisted_router_session_id(router),
         {:ok, result} <-
           SalixAgent.Runtime.get_session_messages(router, session_id, history: {:tail, limit}) do
      {:ok, extract_im_transcript(result["messages"] || [])}
    else
      {:error, :not_found} -> {:ok, []}
      {:error, :not_router_agent} -> {:ok, []}
      other -> other
    end
  end

  defp router_conversation_im_transcript(workspace, limit) do
    group_id = workspace["default_group_id"]
    tenant_id = workspace["salix_tenant_id"]
    bounded_limit = min(max(limit, 1), 1_000)

    with true <- is_binary(group_id) and is_binary(tenant_id),
         {:ok, group} <- Salix.Control.Groups.get(group_id, tenant_id),
         {:ok, conversation_id} <- SalixIM.ConversationIds.group_router(group),
         {:ok, messages} <-
           SalixIM.Conversations.list_group_conversation_messages(group_id, conversation_id,
             tail: bounded_limit
           ) do
      {:ok, extract_router_conversation_im_messages(messages)}
    else
      false -> {:ok, []}
      {:error, :not_found} -> {:ok, []}
      other -> other
    end
  end

  defp extract_router_conversation_im_messages(messages) when is_list(messages) do
    Enum.flat_map(messages, fn
      %{"platform_message" => %{"provider" => provider, "role" => role, "content" => content}} =
          msg
      when provider in ["imessage", "telegram"] and role in ["user", "assistant"] and
             is_list(content) and content != [] ->
        [
          %{
            "role" => role,
            "created_at" => msg["created_at"],
            "content" => content
          }
        ]

      %{"actor_type" => "system", "metadata" => %{"provider" => provider}} = msg
      when provider in ["imessage", "telegram"] ->
        text = clean_im_user_text(conversation_message_text(msg["content"]))

        if text == "" do
          []
        else
          [
            %{
              "role" => "user",
              "created_at" => msg["created_at"],
              "content" => [%{"type" => "text", "text" => text}]
            }
          ]
        end

      _other ->
        []
    end)
  end

  defp conversation_message_text(text) when is_binary(text), do: text

  defp conversation_message_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp conversation_message_text(_other), do: ""

  defp extract_im_transcript(messages) when is_list(messages) do
    Enum.flat_map(messages, fn
      %{"role" => "user"} = msg ->
        text = clean_im_user_text(msg["content"])

        if text == "" do
          []
        else
          [
            %{
              "role" => "user",
              "created_at" => msg["created_at"],
              "content" => [%{"type" => "text", "text" => text}]
            }
          ]
        end

      %{"role" => "assistant"} = msg ->
        replies = extract_im_assistant_replies(msg)

        Enum.map(replies, fn text ->
          %{
            "role" => "assistant",
            "created_at" => msg["created_at"],
            "content" => [%{"type" => "text", "text" => text}]
          }
        end)

      _other ->
        []
    end)
  end

  defp clean_im_user_text(text) when is_binary(text) do
    text
    |> String.replace(~r/<system-reminder>.*?<\/system-reminder>\s*/us, "")
    |> String.replace(~r/\A\[iMessage reply target:[^\]]*\]\s*/u, "")
    |> String.trim()
  end

  defp clean_im_user_text(_other), do: ""

  defp extract_im_assistant_replies(msg) do
    tool_replies =
      (msg["tool_calls"] || [])
      |> Enum.flat_map(fn
        %{"name" => name, "input" => input}
        when name in ["im_api.imessage.send_message", "im_api.telegram.send_message"] and
               is_map(input) ->
          text = get_in(input, ["params", "text"]) || input["text"]
          if is_binary(text) and String.trim(text) != "", do: [String.trim(text)], else: []

        _ ->
          []
      end)

    if tool_replies != [] do
      tool_replies
    else
      case msg["content"] do
        text when is_binary(text) ->
          trimmed = String.trim(text)
          if trimmed == "", do: [], else: [trimmed]

        _ ->
          []
      end
    end
  end

  @impl true
  def verify_workspace_scope(workspace) when is_map(workspace) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]
    router_agent_id = workspace["router_agent_id"]

    with {:ok, %{"tenant_id" => ^tenant_id}} <- Salix.Control.Tenants.get(tenant_id),
         {:ok, group} <- Salix.Control.Groups.get(group_id, tenant_id),
         :ok <- verify_workspace_group(group, workspace),
         {:ok, router} <- SalixAgent.Control.get(router_agent_id, tenant_id),
         :ok <- verify_workspace_agent(router, router_agent_id, tenant_id, group_id, "router") do
      :ok
    else
      {:ok, _mismatched_record} -> {:error, :workspace_scope_conflict}
      {:error, _reason} = error -> error
      _mismatch -> {:error, :workspace_scope_conflict}
    end
  end

  @impl true
  def resolve_workspace_scope(workspace) when is_map(workspace) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    with true <- SalixStore.Ids.valid_group_id_for_tenant?(group_id, tenant_id),
         {:ok, %{"tenant_id" => ^tenant_id} = group} <- Salix.Control.Groups.get(group_id) do
      if group["purpose"] == "collaboration" and group["router_agent_id"] in [nil, ""] do
        {:ok,
         workspace
         |> Map.put("router_agent_id", nil)
         |> Map.put("router_conversation_id", nil)}
      else
        resolve_visible_router_scope(workspace, group, tenant_id, group_id)
      end
    else
      false -> {:error, :not_found}
      {:ok, _other_tenant} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp resolve_visible_router_scope(workspace, group, tenant_id, group_id) do
    with true <- group["hidden"] != true,
         {:ok, router_conversation_id} <- SalixIM.ConversationIds.group_router(group),
         router_agent_id when is_binary(router_agent_id) and router_agent_id != "" <-
           group["router_agent_id"],
         true <- SalixStore.Ids.valid_agent_id_for_group?(router_agent_id, group_id),
         {:ok, router} <- get_visible_group_router(router_agent_id, tenant_id),
         true <- router["group_id"] == group_id and router["role"] == "router" do
      {:ok,
       workspace
       |> Map.put("router_agent_id", router_agent_id)
       |> Map.put("router_conversation_id", router_conversation_id)}
    else
      nil -> {:error, :router_not_configured}
      "" -> {:error, :router_not_configured}
      false -> {:error, :invalid_group_router}
      {:error, _} = error -> error
      _invalid -> {:error, :invalid_group_router}
    end
  end

  # A chat runs its Router's model. A Task runs its Session's own model
  # choice when it has one (the Router's, or the Workspace's default Task
  # model), else its Agent's.
  @impl true
  def conversation_uses_private_model?(workspace, binding) do
    tenant_id = workspace["salix_tenant_id"]

    choice =
      case binding["kind"] do
        "user_chat" ->
          agent_model_choice(workspace, workspace["router_agent_id"])

        "agent_task" ->
          with {:ok, conversation} <-
                 get_group_conversation(
                   workspace,
                   get_in(binding, ["internal", "salix_conversation_id"])
                 ) do
            task_model_choice(workspace, conversation)
          end

        _ ->
          {:error, :not_found}
      end

    with {:ok, choice} <- choice,
         {:ok, llm} when is_map(llm) <- ModelChoice.resolve_llm(choice, tenant_id) do
      llm["credential_scope"] == "tenant"
    else
      _ -> false
    end
  end

  defp task_model_choice(workspace, conversation) do
    case SalixIM.TaskCardProjection.task_session_model(conversation) do
      %{} = choice -> {:ok, choice}
      nil -> worker_task_model_choice(workspace, conversation["task_worker_agent_id"])
    end
  end

  defp agent_model_choice(workspace, agent_id) when is_binary(agent_id) do
    with {:ok, agent} <- SalixAgent.Control.get(agent_id, workspace["salix_tenant_id"]),
         true <- agent["group_id"] == workspace["default_group_id"],
         {:ok, choice, _source} <- AgentModel.choice(agent) do
      {:ok, choice}
    else
      false -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp agent_model_choice(_workspace, _agent_id), do: {:error, :not_found}

  defp worker_task_model_choice(workspace, agent_id) when is_binary(agent_id) do
    with {:ok, agent} <- SalixAgent.Control.get(agent_id, workspace["salix_tenant_id"]),
         true <- agent["group_id"] == workspace["default_group_id"],
         {:ok, choice, _source} <- AgentModel.worker_session_choice(agent, :selection) do
      {:ok, choice}
    else
      false -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp worker_task_model_choice(_workspace, _agent_id), do: {:error, :not_found}

  @impl true
  def get_workspace_agent_models(workspace) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, resolved_workspace} <- resolve_workspace_scope(workspace),
           {:ok, router} <- workspace_agent_model(resolved_workspace, "router"),
           {:ok, worker} <- task_agent_model(resolved_workspace),
           {:ok, task_model} <- TaskModel.get(resolved_workspace["default_group_id"]),
           {:ok, task_place} <- TaskPlace.get(resolved_workspace["default_group_id"]),
           {:ok, cloud_task_model_ids} <- cloud_task_model_ids(workspace) do
        policy = team_model_policy(workspace)

        {:ok,
         %{
           "workspace_id" => resolved_workspace["id"],
           "agents" => %{"router" => router, "worker" => worker},
           # The model a Task runs when it names none (`SalixAgent.TaskModel`).
           "task_model" => %{
             "selection" => task_selection(task_model || get_in(policy, ["default_task_model"]))
           },
           # Where a Task runs when it names no place (`SalixAgent.TaskPlace`):
           # inside Salix unless a member chose a sandbox, the Cloud VM or a
           # station. `sandboxes` says whether this deployment has Task
           # sandboxes (`SalixAgent.Sandboxes`): there a sandbox is a place to
           # offer; `cloud_vm_retired` whether the Workspace's Cloud VM is one
           # no more; `cloud_vm_station` the device id that names it as a
           # station where it is on an Agent VMM Host; `sandbox_runtimes` the
           # runtimes a new sandbox can run, for the New task window to offer.
           "task_place" =>
             %{
               "place" => task_place || TaskPlace.salix(),
               "sandboxes" => SalixAgent.Sandboxes.enabled?(),
               # A Team Workspace retires its legacy Cloud VM (it uses sandboxes,
               # an Agent VMM Host, or connected Stations).
               "cloud_vm_retired" =>
                 resolved_workspace["kind"] == "team" or
                   SalixAgent.Sandboxes.cloud_vm_retired?(resolved_workspace["default_group_id"]),
               "cloud_vm_station" => cloud_vm_station(resolved_workspace["default_group_id"])
             }
             |> maybe_put("sandbox_runtimes", sandbox_runtimes(resolved_workspace)),
           # Kept only for old clients: desktop apps already shipped require
           # this page and no longer get any Worker in it.
           "workers" => empty_worker_page(),
           # What each role uses when nothing is chosen for it: the platform
           # model, described so the UI can name it.
           "platform_defaults" => platform_defaults(workspace)
         }
         # A Team Workspace's org model policy (`Comma.TeamModelPolicy`):
         # the models it may choose and the org defaults it runs.
         |> maybe_put("org_model_policy", policy)
         |> maybe_put("cloud_task_model_ids", cloud_task_model_ids)}
      end
    end)
  end

  defp team_model_policy(workspace) do
    if Comma.TeamModelPolicy.team?(workspace),
      do: Comma.TeamModelPolicy.public(workspace["org_model_policy"])
  end

  # A Team Workspace's catalog choices run on platform keys: the org policy's
  # models a platform key serves, within the hosted model allowance of the
  # Workspace's billing account. A personal Workspace sends none, so its own
  # Profiles (BYOK, BYOA, BYOS) stay its candidates.
  defp cloud_task_model_ids(%{"kind" => "team"} = workspace) do
    with {:ok, models} <-
           Comma.TeamModelPolicy.platform_catalog_models(workspace["org_model_policy"]),
         {:ok, policy} <-
           SalixAgent.HostedModelPolicy.for_account(workspace["billing_account_id"]) do
      {:ok,
       for(
         %{"id" => id} <- models,
         SalixAgent.HostedModelPolicy.allows?(policy, id),
         do: id
       )}
    end
  end

  defp cloud_task_model_ids(_workspace), do: {:ok, nil}

  # The runtimes a new sandbox of the Workspace can run on the accounts it
  # lends one (`SalixAgent.Sandboxes.runtimes/2`): a read of at most 50 of its
  # accounts, and of the platform's `worker` model for Codex. Not listed where
  # there are no sandboxes or the accounts cannot be read: the window then
  # limits none, and placement still refuses the rest. A platform model that
  # cannot be read lists no Codex, as placement then refuses it too.
  defp sandbox_runtimes(workspace) do
    with true <- SalixAgent.Sandboxes.enabled?(),
         tenant_id when is_binary(tenant_id) <- workspace["salix_tenant_id"],
         {:ok, runtimes} <-
           SalixAgent.Sandboxes.runtimes(tenant_id, nil,
             billing_account_id: workspace["billing_account_id"]
           ) do
      runtimes
    else
      _ -> nil
    end
  end

  # The Group's own VM on its Agent VMM Host is named as that Host's station
  # (`SalixStore.ComputeGroupStation.vmm_group_vm?/2`); on Cloudflare only as
  # `{kind: cloud_vm}`, so nil. A Workload that cannot be read is no station,
  # as the Devices page then lists no Cloud VM.
  defp cloud_vm_station(group_id) do
    case SalixStore.ComputeGroupStation.group_vm_on_vmm_host(group_id) do
      {:ok, true} -> SalixStore.RuntimeIds.cloud_vm_device_id(group_id)
      _not_on_vmm -> nil
    end
  end

  @doc "Choose Comma's built-in model or a catalog model."
  def update_user_workspace_agent_selection(workspace, target, %{"kind" => "builtin"} = selection)
      when map_size(selection) == 1 do
    Comma.Salix.Client.update_workspace_agent_model(workspace, target, nil)
  end

  # The Agent stores the catalog choice itself (`SalixAgent.ModelChoice`).
  def update_user_workspace_agent_selection(
        workspace,
        target,
        %{"kind" => "catalog", "allow_paid" => allow_paid} = selection
      )
      when is_boolean(allow_paid) do
    observe_salix(:salix_boundary, fn ->
      with :ok <- Comma.TeamModelPolicy.check(workspace, selection),
           {:ok, scope} <- resolve_workspace_scope(workspace),
           tenant_id = scope["salix_tenant_id"],
           {:ok, agent} <- model_target(scope, target),
           :ok <- agent_model_writable(agent),
           {:ok, choice} <-
             ModelChoice.choose(selection, tenant_id, served: own_profiles?(workspace)),
           {:ok, updated} <- assign_agent_choice(agent, choice, tenant_id) do
        workspace_worker_model(updated)
      end
    end)
  end

  def update_user_workspace_agent_selection(_workspace, _target, _selection),
    do: {:error, :invalid_model_configuration}

  @doc """
  Set the Workspace's default Task model (`SalixAgent.TaskModel`): Comma's
  built-in model or a catalog model. Answers the stored selection.
  """
  def update_workspace_task_model(workspace, %{"kind" => "builtin"} = selection)
      when map_size(selection) == 1,
      do: put_task_model(workspace, TaskModel.platform())

  def update_workspace_task_model(
        workspace,
        %{"kind" => "catalog", "allow_paid" => allow_paid} = selection
      )
      when is_boolean(allow_paid) do
    choice =
      selection
      |> Map.take(~w(kind model reasoning_effort allow_paid profile_id))
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    put_task_model(workspace, choice)
  end

  def update_workspace_task_model(_workspace, _selection),
    do: {:error, :invalid_model_configuration}

  # A Team Workspace stores only a model its org allows
  # (`Comma.TeamModelPolicy`).
  defp put_task_model(workspace, choice) do
    observe_salix(:salix_boundary, fn ->
      with :ok <- Comma.TeamModelPolicy.check(workspace, choice),
           {:ok, scope} <- resolve_workspace_scope(workspace),
           {:ok, stored} <-
             TaskModel.put(scope["salix_tenant_id"], scope["default_group_id"], choice,
               served: own_profiles?(workspace)
             ),
           do: {:ok, %{"selection" => task_selection(stored)}}
    end)
  end

  @doc """
  Set the Workspace's default place to run Tasks (`SalixAgent.TaskPlace`):
  inside Salix (`{kind: salix}`), its Cloud VM while the Workspace's Cloud VM
  is on, or a station of the Workspace (`{kind: station, device_id}`, which
  the caller checks). Answers the stored place.
  """
  def update_workspace_task_place(workspace, place) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, scope} <- resolve_workspace_scope(workspace),
           {:ok, stored} <-
             TaskPlace.put(scope["salix_tenant_id"], scope["default_group_id"], place || %{}),
           do: {:ok, %{"place" => stored || TaskPlace.salix()}}
    end)
  end

  @doc """
  Set how the Workspace's Router writes to people (`reply_style`): `chat`
  (default) or `default` (Standard). Legacy `concise` writes are persisted as
  `chat` and echo `concise` in the PUT response so older clients accept the
  save without showing an error.
  """
  def update_workspace_reply_style(workspace, style)
      when style in ["default", "chat", "concise"] do
    canonical = if style == "concise", do: "chat", else: style

    observe_salix(:salix_boundary, fn ->
      with {:ok, scope} <- resolve_workspace_scope(workspace),
           {:ok, router} <- workspace_agent(scope, "router"),
           {:ok, updated} <-
             SalixAgent.Control.configure(
               router["agent_id"],
               %{"reply_style" => canonical},
               scope["salix_tenant_id"]
             ) do
        echoed = if style == "concise", do: "concise", else: reply_style(updated)
        {:ok, %{"reply_style" => echoed}}
      end
    end)
  end

  def update_workspace_reply_style(_workspace, _style), do: {:error, :invalid_reply_style}

  defp reply_style(%{"reply_style" => "default"}), do: "default"
  defp reply_style(_agent), do: "chat"

  @doc """
  The Worker list old clients read (`GET …/agent-models/workers`): always an
  empty page. Kept only for old clients, which require it; a Task's model is
  the Workspace's default Task model now.
  """
  def empty_worker_page, do: %{"items" => [], "next_cursor" => nil}

  # Comma's built-in model is the platform model, whether set or never chosen.
  defp task_selection(%{"kind" => "catalog"} = choice),
    do: %{
      "kind" => "catalog",
      "model" => choice["model"],
      "reasoning_effort" => choice["reasoning_effort"],
      "allow_paid" => choice["allow_paid"] == true,
      "profile_id" => choice["profile_id"]
    }

  defp task_selection(_platform_or_none), do: %{"kind" => "builtin"}

  defp assign_agent_choice(agent, choice, tenant_id) do
    if agent["model"] == choice,
      do: {:ok, agent},
      else: SalixAgent.Control.configure(agent["agent_id"], %{"model" => choice}, tenant_id)
  end

  @doc "Rename the workspace's Router or one of its Workers."
  def rename_workspace_agent(workspace, target, name) when is_binary(name) do
    name = String.trim(name)

    with true <- name != "" and String.length(name) <= 80,
         {:ok, scope} <- resolve_workspace_scope(workspace),
         {:ok, agent} <- model_target(scope, target),
         {:ok, updated} <-
           SalixAgent.Control.configure(
             agent["agent_id"],
             %{"name" => name},
             scope["salix_tenant_id"]
           ) do
      {:ok, %{"agent_id" => updated["agent_id"], "name" => updated["name"]}}
    else
      false -> {:error, :invalid_agent_name}
      error -> error
    end
  end

  def rename_workspace_agent(_, _, _), do: {:error, :invalid_agent_name}

  @doc """
  Set the model of one existing Agent: a model choice (`SalixAgent.ModelChoice`),
  or nil to follow the platform model of its role. Role aliases address the
  workspace's initial Agents.
  """
  @impl true
  def update_workspace_agent_model(workspace, target, model)
      when is_map(workspace) and is_binary(target) and (is_map(model) or is_nil(model)) do
    observe_salix(:salix_boundary, fn ->
      with :ok <- Comma.TeamModelPolicy.check(workspace, model),
           {:ok, scope} <- resolve_workspace_scope(workspace),
           tenant_id = scope["salix_tenant_id"],
           {:ok, agent} <- model_target(scope, target),
           :ok <- agent_model_writable(agent),
           {:ok, model} <- checked_choice(model, tenant_id, workspace),
           {:ok, updated} <- assign_agent_choice(agent, model, tenant_id) do
        workspace_worker_model(updated)
      end
    end)
  end

  def update_workspace_agent_model(_, _, _), do: {:error, :invalid_workspace_agent_model}

  defp checked_choice(nil, _tenant_id, _workspace), do: {:ok, nil}

  defp checked_choice(model, tenant_id, workspace),
    do: ModelChoice.choose(model, tenant_id, served: own_profiles?(workspace))

  # A standard Workspace's catalog choices run on its own Profiles, so a
  # setting no enabled Profile serves is refused when it is saved. A Team
  # Workspace's run on platform keys (`CommaWeb.AgentManagement`).
  defp own_profiles?(workspace), do: not Comma.TeamModelPolicy.team?(workspace)

  defp model_target(workspace, role) when role in ["router", "worker"],
    do: workspace_agent(workspace, role)

  defp model_target(workspace, id) do
    with {:ok, agent} <- SalixAgent.Control.get(id, workspace["salix_tenant_id"]),
         true <- agent["group_id"] == workspace["default_group_id"],
         true <- agent["role"] == "worker" or id == workspace["router_agent_id"] do
      {:ok, agent}
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  defp workspace_worker_model(agent) do
    settings = runtime_model_settings(agent)

    if settings,
      do: runtime_settings_model(agent, settings),
      else: chosen_worker_model(agent)
  end

  defp chosen_worker_model(agent) do
    with {:ok, model, source} <- AgentModel.resolve_public(agent),
         do: {:ok, public_workspace_agent_model(agent, model, source)}
  end

  defp runtime_settings_model(agent, settings) do
    runtime = SalixAgent.AgentManagement.Projection.worker_runtime(agent)

    {:ok,
     %{
       "agent_id" => agent["agent_id"],
       "name" => agent["name"] || agent["agent_id"],
       "role" => agent["role"],
       "source" =>
         if(present_model?(settings["model"]), do: "agent_config", else: "runtime_default"),
       "model" => settings["model"],
       "provider" => settings["model_provider"],
       "reasoning_effort" => settings["reasoning_effort"],
       "runtime" => Map.take(runtime, ~w(kind provider))
     }}
  end

  # A Worker bound to a station runs the runtime model of its binding
  # (`SalixAgent.StationBinding`); rebinding changes it.
  defp runtime_model_settings(%{"station_binding" => %{"runs_on" => %{}, "model" => model}})
       when is_map(model),
       do: %{"model" => model["model"], "reasoning_effort" => model["reasoning_effort"]}

  defp runtime_model_settings(_), do: nil

  defp present_model?(model), do: is_binary(model) and String.trim(model) != ""

  defp agent_model_writable(agent) do
    if is_nil(runtime_model_settings(agent)),
      do: :ok,
      else: {:error, {:bad_request, "This Worker's model is set by its station binding."}}
  end

  defp platform_default_model(role) do
    case AgentModel.platform_public(role) do
      {:ok, model} -> public_model(model)
      _ -> nil
    end
  end

  # What each role runs when nothing is chosen for it. Under a restricted
  # hosted model allowance whose models leave out a role's platform model,
  # the role runs the allowance's default model
  # (`SalixAgent.HostedModelPolicy.govern/3`), so that model is named.
  defp platform_defaults(workspace) do
    policy =
      case SalixAgent.HostedModelPolicy.for_account(workspace["billing_account_id"]) do
        {:ok, policy} -> policy
        {:error, _reason} -> SalixAgent.HostedModelPolicy.unrestricted()
      end

    Map.new(~w(router worker), fn role ->
      case SalixAgent.HostedModelPolicy.govern(policy, nil, role: role) do
        {:ok, %{"model" => id}} ->
          {role, hosted_default_model(id) || platform_default_model(role)}

        _ ->
          {role, platform_default_model(role)}
      end
    end)
  end

  defp hosted_default_model(id) do
    case SalixAgent.Models.get(id) do
      {:ok, model} ->
        %{
          "scope" => "platform",
          "name" => model["name"] || id,
          "model" => id,
          "provider" => model["vendor"],
          "model_display_name" => model["name"] || id,
          "model_vendor" => model["vendor"]
        }

      _ ->
        nil
    end
  end

  defp get_visible_group_router(router_agent_id, tenant_id) do
    case SalixAgent.Control.get(router_agent_id, tenant_id) do
      {:ok, router} -> {:ok, router}
      {:error, :not_found} -> {:error, :invalid_group_router}
      {:error, _reason} = error -> error
    end
  end

  # The Group's Task agent, which shipped apps show as the "worker"; nil
  # before the Group has one.
  defp task_agent_model(workspace) do
    case workspace_agent_model(workspace, "worker") do
      {:error, :workspace_agent_model_unavailable} -> {:ok, nil}
      result -> result
    end
  end

  defp workspace_agent_model(workspace, role) do
    with {:ok, agent} <- workspace_agent(workspace, role),
         {:ok, model, source} <- AgentModel.resolve_public(agent),
         true <- valid_public_model?(model) do
      {:ok, public_workspace_agent_model(agent, model, source)}
    else
      false -> {:error, :workspace_agent_model_unavailable}
      {:error, :not_found} -> {:error, :workspace_agent_model_unavailable}
      {:error, :agent_model_unresolved} -> {:error, :workspace_agent_model_unavailable}
      {:error, :platform_model_unconfigured} -> {:error, :workspace_agent_model_unavailable}
      {:error, _reason} = error -> error
      _invalid -> {:error, :workspace_agent_model_unavailable}
    end
  end

  defp workspace_agent(workspace, role) when role in ["router", "worker"] do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    with {:ok, agent_id} <- workspace_agent_id(workspace, role),
         true <- is_binary(agent_id) and agent_id != "",
         {:ok, agent} <- SalixAgent.Control.get(agent_id, tenant_id),
         :ok <- verify_workspace_agent(agent, agent_id, tenant_id, group_id, role) do
      {:ok, agent}
    else
      # The "worker" alias names the Group's Task agent, which a Group gets
      # with its first Task.
      false -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp workspace_agent_id(workspace, "router"), do: {:ok, workspace["router_agent_id"]}

  defp workspace_agent_id(workspace, "worker"),
    do: SalixAgent.TaskAgent.get(workspace["default_group_id"])

  defp public_source(:platform_default), do: "platform_default"
  defp public_source(:org_policy), do: "org_policy"
  defp public_source(_chosen), do: "pinned"

  defp public_workspace_agent_model(agent, model, source) do
    %{
      "agent_id" => agent["agent_id"],
      "name" => agent["name"] || agent["agent_id"],
      "role" => agent["role"],
      "source" => public_source(source),
      "model" => model["model"],
      "provider" => model["provider"]
    }
    |> Map.merge(
      Map.take(
        model,
        ~w(model_display_name model_vendor model_icon account_pool scope reasoning_effort)
      )
    )
    |> Map.put("selection", selection(model, source))
    |> put_reply_style(agent)
  end

  defp put_reply_style(public, %{"role" => "router"} = agent),
    do: Map.put(public, "reply_style", reply_style(agent))

  defp put_reply_style(public, _agent), do: public

  # What the Agent chose: Comma's built-in model, or a catalog model, effort and
  # whether pay-per-use Profiles may serve it, or a compute runtime's model.
  defp selection(_model, :platform_default), do: %{"kind" => "builtin"}
  # The platform model is Comma's built-in model, whether followed or chosen.
  defp selection(%{"platform_tier" => _}, _source), do: %{"kind" => "builtin"}

  defp selection(%{"runtime_model" => model} = public, _source),
    do: %{
      "kind" => "runtime",
      "model" => model,
      "reasoning_effort" => public["reasoning_effort"]
    }

  defp selection(%{"catalog_model" => model} = public, _source),
    do: %{
      "kind" => "catalog",
      "model" => model,
      "reasoning_effort" => public["reasoning_effort"],
      "allow_paid" => public["allow_paid"] == true,
      "profile_id" => public["profile_id"]
    }

  defp public_model(model) do
    Map.take(
      model,
      ~w(name model provider scope model_display_name model_vendor model_icon account_pool reasoning_effort)
    )
  end

  # A Custom endpoint's model id may name no known provider (a relay's
  # `relay-ai/model`): its provider is then empty, and the model still shows.
  defp valid_public_model?(%{"name" => name, "model" => model}),
    do: Enum.all?([name, model], &(is_binary(&1) and &1 != ""))

  defp valid_public_model?(_model), do: false

  @impl true
  def update_workspace_vm(workspace, vm) when is_map(workspace) and is_map(vm) do
    workspace = Map.put(workspace, "vm", strip_vm_command_flags(vm))

    with false <- shared_org_tenant?(workspace),
         {:ok, workspace} <- resolve_workspace_scope(workspace),
         {:ok, tenant_config} <- workspace_tenant_config(workspace) do
      ensure_salix_tenant_config(workspace["salix_tenant_id"], tenant_config)
    else
      true -> {:error, :forbidden}
      {:error, _} = error -> error
    end
  end

  # Stops every live surface of a deleted personal Workspace: Group & Tenant API
  # keys, live Voice calls, all Agents (pausing Loops and Schedules), live
  # Meetings across the cluster, IM connections, Cloud VM, coding sandboxes (and
  # their disks), and Colab accounts/leases. Every step is idempotent, so all
  # steps run even if one fails and the first error is returned for retry.
  @impl true
  def retire_workspace_scope(workspace) when is_map(workspace) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    [
      revoke_group_api_keys(group_id, tenant_id),
      revoke_tenant_api_keys(tenant_id),
      Salix.Control.Groups.revoke_voice(group_id),
      archive_group_agents(tenant_id, group_id, nil),
      stop_group_meetings(tenant_id, group_id),
      connects_retired(SalixIM.ProviderConnects.delete_group_im_connects(tenant_id, group_id)),
      cloud_vm_retired(Salix.Control.Groups.retire_cloud_vm(group_id, tenant_id)),
      SalixWeb.CodingSandboxes.retire_group(tenant_id, group_id,
        binding_version: workspace["binding_version"]
      ),
      SalixAgent.Colab.Account.retire_tenant(tenant_id),
      SalixAgent.AppStoreConnect.Account.retire_tenant(tenant_id)
    ]
    |> Enum.find(:ok, &(&1 != :ok))
  end

  def suspend_workspace_scope(workspace) when is_map(workspace) do
    if workspace_reactivated?(workspace) do
      {:skip, :reactivated}
    else
      tenant_id = workspace["salix_tenant_id"]
      group_id = workspace["default_group_id"]

      # Run every independent offboarding step (API keys, connector credentials,
      # IM disconnects, Cloud VM stop, and coding sandboxes of this Group and
      # hosted Collaborative Task Groups) even when one step fails, returning the
      # first error so Oban retries without starving other revocations.
      connector_revocation =
        if workspace["skip_connector_revocation"] == true do
          :ok
        else
          connector_opts =
            if is_integer(workspace["binding_version"]),
              do: [max_binding_version: workspace["binding_version"]],
              else: []

          revoke_group_device_credentials(group_id, connector_opts)
        end

      results =
        [
          revoke_group_api_keys(group_id, tenant_id),
          connector_revocation,
          connects_retired(
            SalixIM.ProviderConnects.delete_group_im_connects(tenant_id, group_id)
          ),
          SalixStore.Compute.request_group_stop(group_id)
          | Enum.map(
              [group_id | hosted_collaboration_groups(workspace)],
              &SalixWeb.CodingSandboxes.suspend_group(tenant_id, &1,
                binding_version: workspace["binding_version"]
              )
            )
        ]

      Enum.find(results, :ok, &(&1 != :ok))
    end
  end

  # A suspended Team Workspace made active again: the L4ES workspaces of its
  # Group and the Collaborative Task Groups it hosts take writes again, at
  # the Workspace's current binding version. The caller holds the lifecycle
  # lock and has checked the reactivation.
  def resume_workspace_scope(workspace) when is_map(workspace) do
    tenant_id = workspace["salix_tenant_id"]

    [workspace["default_group_id"] | hosted_collaboration_groups(workspace)]
    |> Enum.map(
      &SalixWeb.CodingSandboxes.resume_group(tenant_id, &1,
        binding_version: workspace["binding_version"]
      )
    )
    |> Enum.find(:ok, &(&1 != :ok))
  end

  defp hosted_collaboration_groups(%{"id" => ws_id, "default_group_id" => group_id})
       when is_binary(ws_id) and is_binary(group_id) do
    Comma.Repo.all(
      Ecto.Query.from(c in Comma.Data.TaskCollaborator,
        where: c.workspace_id == ^ws_id and c.group_id != ^group_id,
        distinct: true,
        select: c.group_id
      )
    )
  end

  defp hosted_collaboration_groups(_workspace), do: []

  # Revoke active connector credentials for every user-owned computer connected
  # to a suspended Team Workspace's Group (station credentials are revoked
  # monotonically by `TeamWorkspaceSuspension`). Paginates until the registry
  # confirms the final page (guarding against repeated cursors) and continues
  # across per-device failures so one unreachable node never starves revoking
  # the remaining devices; the first error is returned so Oban retries cleanly.
  @suspend_device_page_limit 100

  def revoke_group_device_credentials(group_id, opts \\ [])

  def revoke_group_device_credentials(group_id, opts)
      when is_binary(group_id) and group_id != "" and is_list(opts) do
    page_limit = Keyword.get(opts, :page_limit, @suspend_device_page_limit)
    revoke_opts = Keyword.take(opts, [:max_binding_version])
    revoke_group_device_page(group_id, nil, page_limit, revoke_opts, MapSet.new(), :ok)
  end

  def revoke_group_device_credentials(_group_id, _opts), do: :ok

  def revoke_group_agent_vmm_registrations(tenant_id, group_id, opts \\ [])

  def revoke_group_agent_vmm_registrations(tenant_id, group_id, opts)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_list(opts) do
    SalixStore.AgentVMM.revoke_group_registrations(tenant_id, group_id, opts)
  end

  def revoke_group_agent_vmm_registrations(_tenant_id, _group_id, _opts), do: :ok

  defp revoke_group_device_page(
         group_id,
         cursor,
         page_limit,
         revoke_opts,
         seen_cursors,
         first_error
       ) do
    opts =
      [coding_sandboxes: :exclude, limit: page_limit, on_read_error: :collect] ++
        if(is_binary(cursor) and cursor != "", do: [cursor: cursor], else: [])

    case SalixEnv.Registry.page_by_group(group_id, opts) do
      {:ok, %{records: records, next_cursor: next_cursor} = page} ->
        read_error =
          case Map.get(page, :errors, []) do
            [err | _] -> {:error, err}
            [] -> :ok
          end

        acc_error = if(first_error == :ok, do: read_error, else: first_error)

        page_error =
          Enum.reduce(records, acc_error, fn device, acc ->
            case SalixEnv.ConnectorTokens.revoke_device_credentials(device, revoke_opts) do
              :ok -> acc
              {:error, _} = err -> if(acc == :ok, do: err, else: acc)
            end
          end)

        cond do
          not is_binary(next_cursor) or next_cursor == "" ->
            page_error

          MapSet.member?(seen_cursors, next_cursor) ->
            if(page_error == :ok, do: {:error, :device_page_cursor_loop}, else: page_error)

          true ->
            revoke_group_device_page(
              group_id,
              next_cursor,
              page_limit,
              revoke_opts,
              MapSet.put(seen_cursors, next_cursor),
              page_error
            )
        end

      {:error, :not_found} ->
        first_error

      {:error, _} = error ->
        if(first_error == :ok, do: error, else: first_error)
    end
  end

  defp maybe_retire_team_cloud_vm(%{"kind" => "team"}, group_id, tenant_id) do
    cloud_vm_retired(Salix.Control.Groups.retire_cloud_vm(group_id, tenant_id))
  end

  defp maybe_retire_team_cloud_vm(_workspace, _group_id, _tenant_id), do: :ok

  defp workspace_reactivated?(%{"id" => ws_id, "binding_version" => job_version})
       when is_binary(ws_id) and is_integer(job_version) do
    case Comma.Repo.get(Comma.Data.Workspace, ws_id) do
      %Comma.Data.Workspace{kind: "team", status: "suspended", binding_version: current_v}
      when current_v <= job_version ->
        false

      %Comma.Data.Workspace{} ->
        true

      nil ->
        false
    end
  end

  defp workspace_reactivated?(_workspace), do: false

  defp revoke_group_api_keys(group_id, tenant_id)
       when is_binary(group_id) and is_binary(tenant_id),
       do: Salix.Control.GroupApiKeys.revoke_group(group_id, tenant_id)

  defp revoke_group_api_keys(_group_id, _tenant_id), do: :ok

  defp revoke_tenant_api_keys(tenant_id) when is_binary(tenant_id) and tenant_id != "",
    do: Salix.Control.Tenants.revoke_api_keys(tenant_id)

  defp revoke_tenant_api_keys(_tenant_id), do: :ok

  defp stop_group_meetings(tenant_id, group_id)
       when is_binary(tenant_id) and is_binary(group_id),
       do: SalixMeet.Runtime.stop_all_for_group(tenant_id, group_id)

  defp stop_group_meetings(_tenant_id, _group_id), do: :ok

  @impl true
  def retire_collaboration_group(%{"salix_tenant_id" => tenant_id, "group_id" => group_id})
      when is_binary(tenant_id) and is_binary(group_id) do
    # Stop every live surface without deleting the Group record yet:
    # `Salix.Control.TenantErasure` needs `ctl/groups/{group_id}.json` present
    # so `ConversationServer.delete_group_conversation/2` can drain its
    # conversations cleanly before calling `Groups.delete/1`.
    [
      revoke_group_api_keys(group_id, tenant_id),
      Salix.Control.Groups.revoke_voice(group_id),
      archive_group_agents(tenant_id, group_id, nil),
      stop_group_meetings(tenant_id, group_id),
      connects_retired(SalixIM.ProviderConnects.delete_group_im_connects(tenant_id, group_id)),
      SalixWeb.CodingSandboxes.retire_group(tenant_id, group_id)
    ]
    |> Enum.find(:ok, &(&1 != :ok))
  end

  def retire_collaboration_group(_group), do: :ok

  @impl true
  def retire_linear_connections(connection_ids) when is_list(connection_ids) do
    Enum.each(connection_ids, &CommaWeb.LinearIntegration.retire_connection/1)
    :ok
  end

  def retire_linear_connections(_connection_ids), do: :ok

  @impl true
  def erase_tenant_step(%{"salix_tenant_id" => tenant_id} = payload)
      when is_binary(tenant_id) and tenant_id != "" do
    opts = [
      group_ids: List.wrap(payload["group_ids"]),
      second_pass: payload["second_pass"] == true
    ]

    Salix.Control.TenantErasure.erase_step(tenant_id, opts)
  end

  def erase_tenant_step(_payload), do: {:error, :invalid_tenant_id}

  @impl true
  def record_tenant_erasure_failure(tenant_id, reason)
      when is_binary(tenant_id) and tenant_id != "" do
    SalixStore.TenantPurgeQueue.mark_failed(tenant_id, reason)
  end

  def record_tenant_erasure_failure(_tenant_id, _reason), do: :ok

  @impl true
  def run_clickhouse_tenant_purge_batch do
    SalixAnalytics.TenantPurge.run_batch()
  end

  defp archive_group_agents(tenant_id, group_id, cursor)
       when is_binary(tenant_id) and is_binary(group_id) do
    case SalixStore.AgentPGStore.page_configs(
           %{tenant_id: tenant_id, group_id: group_id},
           limit: 200,
           cursor: cursor
         ) do
      {:ok, %{items: agents, next: next}} ->
        result =
          Enum.reduce_while(agents, :ok, fn agent, :ok ->
            if Map.has_key?(agent, "archived_at") do
              {:cont, :ok}
            else
              case SalixAgent.Control.archive_any(agent["agent_id"], tenant_id) do
                :ok -> {:cont, :ok}
                {:ok, _} -> {:cont, :ok}
                {:error, :not_found} -> {:cont, :ok}
                {:error, reason} -> {:halt, {:error, reason}}
              end
            end
          end)

        case {result, next} do
          {:ok, nil} ->
            :ok

          {:ok, next_cursor} ->
            archive_group_agents(tenant_id, group_id, next_cursor)

          {{:error, _} = error, _} ->
            error
        end

      {:error, :not_found} ->
        :ok

      {:error, _reason} = error ->
        error
    end
  end

  defp archive_group_agents(_tenant_id, _group_id, _cursor), do: :ok

  defp connects_retired({:error, :not_found}), do: :ok
  defp connects_retired(result), do: result

  defp cloud_vm_retired({:error, :not_found}), do: :ok
  defp cloud_vm_retired(result), do: result

  # A deployment that names its one model (`llm.default_template`: a local or
  # self-hosted installation) runs it as the platform model of every role not
  # configured yet. Its Routers and Workers follow that platform model.
  defp ensure_default_platform_models do
    case SystemsRuntime.get_env(:comma_core, :default_agent_template) do
      template when is_map(template) ->
        case SalixAgent.Migrations.PlatformModels.seed(stringify_keys(template)) do
          {:ok, _tiers} -> :ok
          {:error, _reason} = error -> error
        end

      _ ->
        :ok
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp stringify_keys(map) do
    Map.new(map, fn {key, value} ->
      value =
        if is_map(value) do
          stringify_keys(value)
        else
          value
        end

      {to_string(key), value}
    end)
  end

  @impl true
  def create_group_conversation(workspace, attrs) when is_map(workspace) and is_map(attrs) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, workspace} <- resolve_workspace_scope(workspace) do
        attrs =
          attrs
          |> Map.put("kind", "user_chat")
          |> Map.put("participants", [
            %{
              "actor_type" => "user",
              "user_id" => attrs["user_id"],
              "state" => "active",
              "notification_filter" => %{"messages" => "all", "statuses" => "none"}
            },
            %{
              "actor_type" => "agent",
              "agent_id" => workspace["router_agent_id"],
              "role_label" => "agent",
              "state" => "active",
              "notification_filter" => %{"messages" => "all", "statuses" => "none"}
            }
          ])

        SalixIM.ConversationInput.create_group_conversation(
          workspace["default_group_id"],
          attrs
        )
      end
    end)
  end

  @impl true
  def enter_meeting_task(workspace, user_id, attrs),
    do: CommaWeb.MeetingTaskInput.enter(workspace, user_id, attrs)

  @impl true
  def update_meeting_task(workspace, user_id, occurrence_id, attrs),
    do: CommaWeb.MeetingTaskInput.update(workspace, user_id, occurrence_id, attrs)

  @impl true
  def join_personal_meeting(workspace, user, params) when is_map(workspace) and is_map(params) do
    observe_salix(:salix_boundary, fn ->
      source = %{
        "tenant_id" => workspace["salix_tenant_id"],
        "group_id" => workspace["default_group_id"],
        "user_id" => user["id"],
        "agent_id" => workspace["router_agent_id"],
        "conversation_id" => params["conversation_id"] || "",
        "language" => params["language"] || "en"
      }

      SalixMeet.CommaProvider.join_personal(source, params)
    end)
  end

  @impl true
  def leave_personal_meeting(workspace, meeting_id)
      when is_map(workspace) and is_binary(meeting_id) do
    observe_salix(:salix_boundary, fn ->
      SalixMeet.Runtime.leave(workspace["default_group_id"], meeting_id)
    end)
  end

  @impl true
  def list_personal_meetings(workspace, opts) when is_map(workspace) and is_list(opts) do
    observe_salix(:salix_boundary, fn ->
      group_id = workspace["default_group_id"]
      limit = Keyword.get(opts, :limit, 25)
      status_filter = Keyword.get(opts, :status, "all")
      terminal = SalixMeet.RuntimeEvents.terminal_statuses()

      case SalixMeet.list_recent_group_meetings(group_id,
             limit: min(limit, 25),
             deadline_ms: 1_500
           ) do
        {:ok, %{"meetings" => meetings}} ->
          filtered =
            meetings
            |> Enum.filter(&(&1["provider"] == "comma"))
            |> Enum.filter(fn m ->
              case status_filter do
                "active" -> SalixMeet.RuntimeEvents.in_call?(m)
                "past" -> m["status"] in terminal
                _ -> true
              end
            end)
            |> Enum.take(limit)

          {:ok, %{"meetings" => filtered}}

        {:error, :meeting_source_unsealed} ->
          {:ok, %{"meetings" => []}}

        {:error, _} = error ->
          error
      end
    end)
  end

  # A Task Request the owner accepted (`Comma.TaskRequests`) becomes a Task in
  # the owner's Group: the Router delegates it, the Group's Task agent runs it,
  # and when another person sent the request, the first Message is authored by
  # that requester (while command authority stays with the accepting owner).
  # An auto-accepted request (`stations: false`) is placed first, and refused
  # when its place is a station: the owner's own machine runs only what the
  # owner accepted.
  @impl true
  def create_requested_task(workspace, attrs, opts) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, workspace} <- resolve_workspace_scope(workspace),
           group_id = workspace["default_group_id"],
           {:ok, %{"router_agent_id" => router} = group} when is_binary(router) <-
             SalixIM.GroupDirectory.get_group(group_id),
           request = attrs["task_request"],
           external_requester? =
             request["content_edited"] != true and
               is_binary(request["sender_user_id"]) and request["sender_user_id"] != "" and
               request["sender_user_id"] != attrs["owner_user_id"],
           task =
             %{
               "title" => attrs["title"],
               "content" => attrs["content"],
               "client_request_id" => attrs["client_request_id"],
               "owner_user_id" => attrs["owner_user_id"],
               "initial_author" => if(external_requester?, do: "task_requester", else: "owner"),
               "source_refs" => %{
                 "origin_agent_id" => router,
                 "task_request" => Map.take(request, ~w(id sender_user_id))
               },
               "conversation_metadata" => %{
                 "origin" => %{"provider" => "task_request"},
                 "task_request" =>
                   Map.take(
                     request,
                     ~w(id sender_user_id sender_name sender_avatar_id workspace_id content_edited own_request cft_personal)
                   )
               }
             }
             |> then(fn map ->
               if external_requester? do
                 sender_name = request["sender_name"]

                 map
                 |> Map.put("initial_author_user_id", request["sender_user_id"])
                 |> then(fn m ->
                   if is_binary(sender_name) and String.trim(sender_name) != "",
                     do: Map.put(m, "initial_author_user_name", String.trim(sender_name)),
                     else: m
                 end)
               else
                 map
               end
             end)
             |> Map.merge(Map.take(attrs, ~w(runs_on model repo account_id))),
           :ok <- requested_task_place(group, group_id, task, Keyword.get(opts, :stations, true)),
           {:ok, created} <-
             SalixIM.TaskPlacement.create_task_conversation(group_id, router, task) do
        {:ok, %{"group_id" => group_id, "conversation_id" => created["conversation_id"]}}
      else
        {:ok, _group} -> {:error, :temporarily_unavailable}
        {:error, _reason} = error -> error
      end
    end)
  end

  # A Collaborative Task (`Comma.Collaborations`): each Collaborative Task runs
  # inside its own dedicated, hidden, router-less Salix Group
  # (`purpose: "collaboration"`, `hidden: true`, `router_agent_id: nil`) with a
  # dedicated Worker (`SalixAgent.CollaborationPolicy`). Both group and worker
  # IDs are derived from `client_request_id` so retries are idempotent.
  # The most files people put in one Task together.
  @task_uploads_max 200

  @impl true
  def create_collaborative_task(workspace, attrs) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, workspace} <- resolve_workspace_scope(workspace),
           {:ok, upload_source_agent_id} <-
             prepare_collaboration_upload_source(workspace, attrs),
           terms = collaboration_terms(workspace),
           tenant_id = workspace["salix_tenant_id"],
           collab_group_id = collaboration_group_id(tenant_id, attrs["client_request_id"]),
           billing_owner =
             Map.merge(terms.payer, %{
               "salix_tenant_id" => tenant_id,
               "salix_group_id" => collab_group_id,
               "home_group_id" => workspace["default_group_id"],
               "router_agent_id" => nil,
               "charge_policy" => "platform_paid"
             }),
           :ok <- admit_collaboration(collab_group_id, billing_owner, attrs["client_request_id"]),
           {:ok, _group} <-
             Salix.Control.Groups.create_preallocated(
               %{
                 "name" => attrs["title"] || "Task together",
                 "purpose" => "collaboration",
                 "hidden" => true,
                 "router_agent_id" => nil,
                 "billing_owner" => billing_owner
               },
               tenant_id,
               collab_group_id
             ),
           {:ok, %{"agent_id" => worker}} <-
             SalixAgent.Control.create_owned_preallocated(
               %{
                 "group_id" => collab_group_id,
                 "role" => "worker",
                 "name" => "Task together",
                 "purpose" => terms.purpose,
                 "management_purpose" => "Run one Collaborative Task",
                 "management_creation_audit" => %{"kind" => terms.purpose},
                 "runtime_config" => %{"kind" => "internal"}
               },
               tenant_id,
               collaboration_worker_id(collab_group_id, attrs["client_request_id"])
             ),
           task =
             %{
               "title" => attrs["title"],
               "content" => attrs["content"],
               "client_request_id" => attrs["client_request_id"],
               "owner_user_id" => attrs["owner_user_id"],
               "initial_author" => "owner",
               "collaboration" => attrs["collaboration"],
               "conversation_metadata" => %{"origin" => %{"provider" => "collaboration"}}
             }
             |> then(fn map ->
               case attrs["owner_user_name"] do
                 name when is_binary(name) ->
                   case String.trim(name) do
                     "" -> map
                     trimmed -> Map.put(map, "owner_user_name", trimmed)
                   end

                 _ ->
                   map
               end
             end)
             |> then(fn map ->
               if is_binary(upload_source_agent_id),
                 do: Map.put(map, "carry_uploads_from_agent_id", upload_source_agent_id),
                 else: map
             end)
             |> then(fn map ->
               if terms.session_model,
                 do: Map.put(map, "session_model", terms.session_model),
                 else: map
             end),
           {:ok, created} <-
             SalixIM.TaskPlacement.create_collaborative_task_conversation(
               collab_group_id,
               nil,
               worker,
               task
             ) do
        {:ok, %{"group_id" => collab_group_id, "conversation_id" => created["conversation_id"]}}
      else
        {:ok, _group} -> {:error, :temporarily_unavailable}
        {:error, _reason} = error -> error
      end
    end)
  end

  @impl true
  def lookup_collaborative_task(workspace, client_request_id)
      when is_binary(client_request_id) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, workspace} <- resolve_workspace_scope(workspace),
           tenant_id = workspace["salix_tenant_id"],
           collab_group_id = collaboration_group_id(tenant_id, client_request_id),
           {:ok, %{"disposition" => "created", "conversation_id" => conversation_id}} <-
             SalixIM.ConversationServer.lookup_task_create_request(
               collab_group_id,
               client_request_id
             ) do
        {:ok, %{"group_id" => collab_group_id, "conversation_id" => conversation_id}}
      else
        _ -> :not_found
      end
    end)
  end

  defp collaboration_terms(workspace) do
    payer = %{
      "surface" => "comma",
      "product_owner_type" => "workspace",
      "product_owner_id" => workspace["id"],
      "billing_account_id" => workspace["billing_account_id"]
    }

    if Comma.TeamModelPolicy.team?(workspace) do
      %{
        payer: payer,
        purpose: SalixAgent.CollaborationPolicy.team_purpose(),
        session_model: Comma.TeamModelPolicy.default_for(workspace["org_model_policy"], "worker")
      }
    else
      %{
        payer: Map.put(payer, "vm_profile_key", "cf-standard-1"),
        purpose: SalixAgent.CollaborationPolicy.purpose(),
        session_model: nil
      }
    end
  end

  defp admit_collaboration(group_id, owner, request_id) do
    account = owner["billing_account_id"]

    if BillingCore.TeamWorkspacePools.team_workspace_account?(account) do
      case SalixIM.ConversationServer.lookup_task_create_request(group_id, request_id) do
        {:ok, %{"disposition" => "created"}} ->
          :ok

        {:ok, %{"disposition" => disposition}}
        when disposition in ["not_created", "reserved_task_unavailable"] ->
          authorize_collaboration_fee(account)

        {:error, :not_found} ->
          authorize_collaboration_fee(account)

        {:error, _} = error ->
          error
      end
    else
      :ok
    end
  end

  defp authorize_collaboration_fee(account) do
    case BillingCore.FeeControl.authorize(%{
           billing_account_id: account,
           resource_kind: :llm,
           action: :start,
           mode: :enforce,
           force_refresh: true,
           estimated_credits: 1,
           source: "collaborative_task"
         }) do
      {:ok, %{allowed?: true}} -> :ok
      {:ok, decision} -> {:error, {:billing_unavailable, decision}}
      {:error, _} = error -> error
    end
  end

  @doc """
  Resolve the host Workspace from the Collaborative Task Group's billing owner.
  Legacy organization-owned Groups record it in `host_workspace_id`.
  """
  def collaboration_host_workspace_id(%{"purpose" => "collaboration", "billing_owner" => owner}) do
    case owner do
      %{"surface" => "comma", "product_owner_type" => "workspace", "product_owner_id" => id}
      when is_binary(id) and id != "" ->
        {:ok, id}

      %{"surface" => "bridge", "product_owner_type" => "organization", "host_workspace_id" => id}
      when is_binary(id) and id != "" ->
        {:ok, id}

      _ ->
        {:error, :not_found}
    end
  end

  def collaboration_host_workspace_id(_group), do: {:error, :not_found}

  defp collaboration_group_id(tenant_id, client_request_id) when is_binary(client_request_id) do
    <<number::unsigned-64, _::binary>> =
      :crypto.hash(:sha256, "collaboration-group:" <> client_request_id)

    body =
      "9" <>
        String.pad_leading(Integer.to_string(rem(number, 1_000_000_000_000_000_000)), 18, "0")

    SalixStore.Ids.group_id_prefix_for_tenant!(tenant_id) <> body
  end

  # Validates up front (before allocating the collaboration group/worker) that
  # every uploaded workspace file named in a Home share message exists on the
  # workspace's Router, returning only the Router's agent id so `TaskSchedules`
  # resolves refs itself rather than accepting caller-supplied blob refs.
  defp prepare_collaboration_upload_source(
         workspace,
         %{"carry_uploads" => true, "content" => content}
       )
       when is_binary(content) do
    paths = SalixIM.ShareMention.upload_paths(content)

    cond do
      paths == [] ->
        {:ok, nil}

      length(paths) > @task_uploads_max ->
        {:error, {:bad_request, "A Task together holds at most #{@task_uploads_max} files."}}

      true ->
        with {:ok, %{"router_agent_id" => router}} when is_binary(router) and router != "" <-
               SalixIM.GroupDirectory.get_group(workspace["default_group_id"]),
             :ok <- verify_collaboration_uploads(router, paths) do
          {:ok, router}
        else
          {:ok, _group} -> {:error, {:upload, hd(paths), :no_router}}
          {:error, {:upload, _path, _reason}} = error -> error
          {:error, reason} -> {:error, {:upload, hd(paths), reason}}
        end
    end
  end

  defp prepare_collaboration_upload_source(_workspace, _attrs), do: {:ok, nil}

  defp verify_collaboration_uploads(router, paths) do
    Enum.reduce_while(paths, :ok, fn path, :ok ->
      case SalixIM.Ports.AgentWorkspace.file_ref(router, path) do
        {:ok, _ref} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:upload, path, reason}}}
      end
    end)
  end

  defp collaboration_worker_id(group_id, client_request_id) when is_binary(client_request_id) do
    <<number::unsigned-64, _::binary>> =
      :crypto.hash(:sha256, "collaboration:" <> client_request_id)

    body =
      "9" <>
        String.pad_leading(Integer.to_string(rem(number, 1_000_000_000_000_000_000)), 18, "0")

    SalixStore.Ids.agent_id_prefix_for_group!(group_id) <> body
  end

  defp requested_task_place(_group, _group_id, _task, true), do: :ok

  defp requested_task_place(group, group_id, task, false) do
    scope = %{
      tenant_id: group["tenant_id"],
      group_id: group_id,
      task_request_identity: task["client_request_id"]
    }

    with {:ok, worker} <- SalixIM.Ports.TaskCreate.task_worker(scope),
         {:ok, placement} <-
           SalixIM.TaskPlacement.resolve(scope, worker, Map.take(task, ~w(runs_on model)), false) do
      if match?(%{"kind" => "station"}, placement.runs_on),
        do: {:error, :station_place},
        else: :ok
    end
  end

  @impl true
  def ensure_group_router_conversation(workspace) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, workspace} <- resolve_workspace_scope(workspace),
           {:ok, conversation} <-
             SalixIM.RouterConversationInput.ensure(workspace["default_group_id"]),
           true <- conversation["conversation_id"] == workspace["router_conversation_id"] do
        {:ok, conversation}
      else
        false -> {:error, :invalid_group_router_conversation}
        {:error, _reason} = error -> error
      end
    end)
  end

  @impl true
  def ensure_group_router_conversation(workspace, opts)
      when is_map(workspace) and is_list(opts) do
    with {:ok, conversation} <- ensure_group_router_conversation(workspace),
         limit = opts |> Keyword.get(:message_limit, 1_000) |> max(1) |> min(1_000),
         {:ok, %{"conversation" => current, "messages" => messages}} <-
           get_group_conversation_with_messages(workspace, conversation["conversation_id"],
             tail: limit
           ) do
      {:ok, conversation |> Map.merge(current) |> Map.put("messages", messages)}
    end
  end

  @impl true
  def subscribe_group_conversation_list(workspace, kind, subscriber)
      when is_map(workspace) and kind in ["agent_task", "user_chat"] and
             SystemsRuntime.Proc.is_process(subscriber) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, workspace} <- resolve_workspace_scope(workspace) do
        SalixIM.ConversationServer.subscribe_group_conversation_list(
          workspace["default_group_id"],
          kind,
          subscriber
        )
      end
    end)
  end

  @impl true
  def list_station_tasks(workspace) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, resolved} <- resolve_workspace_scope(workspace) do
        read_station_tasks(resolved, workspace["viewer_user_id"])
      end
    end)
  end

  # A database outage is a bounded `:salix_unavailable` (HTTP 503), not a crash.
  defp read_station_tasks(resolved, viewer_user_id) do
    owned = owned_computer_device_ids(resolved, viewer_user_id)
    {:ok, SalixWeb.StationTaskIndex.list(resolved["default_group_id"], owned)}
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error, Ecto.QueryError] ->
      {:error, :salix_unavailable}
  catch
    :exit, _reason -> {:error, :salix_unavailable}
  end

  defp owned_computer_device_ids(workspace, viewer_user_id)
       when is_binary(viewer_user_id) and viewer_user_id != "" do
    SalixIM.Ports.StationHostedTasks.owned_device_ids(
      %{tenant_id: workspace["salix_tenant_id"], group_id: workspace["default_group_id"]},
      viewer_user_id
    )
  end

  defp owned_computer_device_ids(_workspace, _viewer_user_id), do: []

  @impl true
  def read_station_task(workspace, station_id, thread, opts)
      when is_map(workspace) and is_binary(station_id) and is_binary(thread) and is_map(opts) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, resolved} <- resolve_workspace_scope(workspace) do
        SalixIM.Ports.StationHostedTasks.read(
          %{
            tenant_id: resolved["salix_tenant_id"],
            group_id: resolved["default_group_id"],
            viewer_user_id: workspace["viewer_user_id"]
          },
          station_id,
          thread,
          opts
        )
      end
    end)
  end

  @impl true
  def subscribe_task_run(workspace, conversation_id, subscriber)
      when is_map(workspace) and is_binary(conversation_id) and
             SystemsRuntime.Proc.is_process(subscriber) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, workspace} <- resolve_workspace_scope(workspace) do
        SalixWeb.CodingSandboxes.subscribe_station(
          workspace["salix_tenant_id"],
          conversation_id,
          subscriber
        )
      end
    end)
  end

  @impl true
  def subscribe_station_tasks(workspace, subscriber)
      when is_map(workspace) and SystemsRuntime.Proc.is_process(subscriber) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, resolved} <- resolve_workspace_scope(workspace) do
        SalixWeb.StationTaskIndex.subscribe(
          resolved["default_group_id"],
          subscriber,
          workspace["viewer_user_id"]
        )
      end
    end)
  end

  @impl true
  def subscribe_group_conversation_mutations(workspace, subscriber)
      when is_map(workspace) and SystemsRuntime.Proc.is_process(subscriber) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, workspace} <- resolve_workspace_scope(workspace) do
        SalixIM.ConversationServer.subscribe_group_conversation_mutations(
          workspace["default_group_id"],
          subscriber
        )
      end
    end)
  end

  @impl true
  def append_group_router_conversation_message(workspace, attrs)
      when is_map(workspace) and is_map(attrs) do
    observe_salix(:deliver, fn ->
      with {:ok, workspace} <- resolve_workspace_scope(workspace) do
        SalixIM.RouterConversationInput.append_user_message(
          workspace["default_group_id"],
          attrs,
          comma_owner_interaction: attrs[:comma_owner_interaction] == true
        )
      end
    end)
  end

  @impl true
  def list_groups_conversations(_workspace, group_ids, opts)
      when is_list(group_ids) and is_list(opts) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.list_groups_conversations(group_ids, opts)
    end)
  end

  @impl true
  def collaboration_group_workspace_id(group_id) when is_binary(group_id) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, group} <- Salix.Control.Groups.get(group_id),
           {:ok, workspace_id} <- collaboration_host_workspace_id(group) do
        {:ok, workspace_id}
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  @impl true
  def list_group_conversations(workspace, opts) when is_map(workspace) and is_list(opts) do
    group_id = workspace["default_group_id"]

    observe_salix(:salix_boundary, fn ->
      with {:ok, %{"data" => conversations} = page} when is_list(conversations) <-
             SalixIM.Conversations.list_group_conversations(group_id, opts) do
        {:ok, Map.put(page, "data", annotate_stillfail_runs_on(group_id, conversations))}
      end
    end)
  end

  @impl true
  def list_group_activity_tasks(workspace) when is_map(workspace) do
    group_id = workspace["default_group_id"]

    observe_salix(:salix_boundary, fn ->
      with {:ok, conversations} when is_list(conversations) <-
             SalixIM.ConversationServer.list_group_activity_tasks(group_id) do
        {:ok, annotate_stillfail_runs_on(group_id, conversations)}
      end
    end)
  end

  @impl true
  def search_group_tasks(workspace, query, opts)
      when is_map(workspace) and is_binary(query) and is_list(opts) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.search_group_tasks(
        workspace["default_group_id"],
        query,
        opts
      )
    end)
  end

  @impl true
  def task_message_matches(workspace, conversation_id, query)
      when is_map(workspace) and is_binary(conversation_id) and is_binary(query) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.task_message_matches(
        workspace["default_group_id"],
        conversation_id,
        query
      )
    end)
  end

  @impl true
  def list_task_files(workspace, opts) when is_map(workspace) and is_list(opts) do
    group_id = workspace["default_group_id"]

    observe_salix(:salix_boundary, fn ->
      case {Keyword.get(opts, :query), Keyword.get(opts, :conversation_id)} do
        {nil, nil} ->
          SalixIM.TaskFiles.list_group(group_id, Keyword.take(opts, [:cursor, :limit]))

        {nil, conversation_id} ->
          SalixIM.TaskFiles.list_task(
            group_id,
            conversation_id,
            Keyword.take(opts, [:cursor, :limit])
          )

        {query, _conversation_id} ->
          with {:ok, %{"files" => files}} <-
                 SalixIM.TaskFiles.search(
                   group_id,
                   query,
                   Keyword.take(opts, [:conversation_id, :limit])
                 ),
               do: {:ok, %{"files" => files, "next_cursor" => nil}}
      end
    end)
  end

  @impl true
  def list_task_feed(workspace, opts) when is_map(workspace) and is_list(opts) do
    group_id = workspace["default_group_id"]

    observe_salix(:salix_boundary, fn ->
      SalixIM.TaskFeed.list_group(
        group_id,
        Keyword.take(opts, [:limit, :cursor, :attention, :conversation_id])
      )
    end)
  end

  @impl true
  def get_group_conversation(workspace, conversation_id) when is_map(workspace) do
    group_id = workspace["default_group_id"]

    observe_salix(:salix_boundary, fn ->
      with {:ok, conversation} when is_map(conversation) <-
             SalixIM.Conversations.get_group_conversation(group_id, conversation_id) do
        {:ok, annotate_stillfail_runs_on_one(group_id, conversation)}
      end
    end)
  end

  @impl true
  def list_group_conversation_pins(workspace) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.list_conversation_pins(
        workspace["default_group_id"],
        workspace["salix_tenant_id"]
      )
    end)
  end

  @impl true
  def pin_group_conversation(workspace, conversation_id) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationServer.pin_conversation(
        workspace["default_group_id"],
        conversation_id,
        workspace["salix_tenant_id"]
      )
    end)
  end

  @impl true
  def get_group_task_order(workspace) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.get_task_order(
        workspace["default_group_id"],
        workspace["salix_tenant_id"]
      )
    end)
  end

  @impl true
  def put_group_task_order(workspace, bucket, conversation_ids) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationServer.put_task_order(
        workspace["default_group_id"],
        bucket,
        conversation_ids,
        workspace["salix_tenant_id"]
      )
    end)
  end

  @impl true
  def get_group_condensed_workspace(workspace) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, group} <-
             Salix.Control.Groups.get(workspace["default_group_id"], workspace["salix_tenant_id"]),
           {:ok, condensed} <- SalixStore.CondensedWorkspaces.get(group["group_id"]) do
        {:ok, condensed_workspace_view(group, condensed)}
      end
    end)
  end

  @impl true
  def set_group_condensed_workspace_enabled(workspace, enabled)
      when is_map(workspace) and is_boolean(enabled) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, _group} <-
             Salix.Control.Groups.update(
               workspace["default_group_id"],
               %{"condensed_workspace_enabled" => enabled},
               workspace["salix_tenant_id"]
             ) do
        get_group_condensed_workspace(workspace)
      end
    end)
  end

  # People edit without the Agent suitability check: they are the authority
  # on what the Group's Agents should know.
  @impl true
  def update_group_condensed_workspace(workspace, operations, user_id)
      when is_map(workspace) and is_binary(user_id) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, group} <-
             Salix.Control.Groups.get(workspace["default_group_id"], workspace["salix_tenant_id"]) do
        case SalixStore.CondensedWorkspaces.apply_operations(
               group["group_id"],
               operations,
               %{"kind" => "user", "user_id" => user_id}
             ) do
          {:ok, condensed, removed} ->
            {:ok,
             group
             |> condensed_workspace_view(condensed)
             |> Map.put("removed_ids", removed)}

          {:error, {:conflict, missing, condensed}} ->
            {:error,
             {:conflict,
              %{
                "message" => "No statement has id #{Enum.join(missing, ", ")}. Nothing changed.",
                "condensed_workspace" => condensed_workspace_view(group, condensed)
              }}}

          {:error, {:invalid, message}} ->
            {:error, {:bad_request, message}}

          {:error, _reason} ->
            {:error, {:unavailable, :condensed_workspace}}
        end
      end
    end)
  end

  defp condensed_workspace_view(group, condensed) do
    %{
      "enabled" => group["condensed_workspace_enabled"] == true,
      "revision" => condensed.revision,
      "statements" => condensed.statements,
      "bytes" => SalixStore.CondensedWorkspaces.rendered_bytes(condensed.statements),
      "recommended_max_bytes" => SalixStore.CondensedWorkspaces.recommended_bytes(),
      "max_bytes" => SalixStore.CondensedWorkspaces.hard_limit_bytes(),
      "updated_by_kind" => condensed.updated_by["kind"],
      "updated_at" => condensed.updated_at && DateTime.to_unix(condensed.updated_at)
    }
  end

  @impl true
  def list_group_task_labels(workspace) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.TaskLabels.list(workspace["default_group_id"], workspace["salix_tenant_id"])
    end)
  end

  @impl true
  def update_group_task_label_policy(workspace, policy) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.TaskLabels.update_policy(
        workspace["default_group_id"],
        policy,
        workspace["salix_tenant_id"]
      )
    end)
  end

  @impl true
  def create_group_task_label(workspace, attrs) when is_map(workspace) and is_map(attrs) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.TaskLabels.create(
        workspace["default_group_id"],
        attrs,
        workspace["salix_tenant_id"]
      )
    end)
  end

  @impl true
  def update_group_task_label(workspace, label_id, attrs)
      when is_map(workspace) and is_map(attrs) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.TaskLabels.update(
        workspace["default_group_id"],
        label_id,
        attrs,
        workspace["salix_tenant_id"]
      )
    end)
  end

  @impl true
  def delete_group_task_label(workspace, label_id) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.TaskLabels.delete(
        workspace["default_group_id"],
        label_id,
        workspace["salix_tenant_id"]
      )
    end)
  end

  @impl true
  def resolve_group_task_label_proposal(workspace, proposal_id, decision)
      when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.TaskLabels.resolve_proposal(
        workspace["default_group_id"],
        proposal_id,
        decision,
        workspace["salix_tenant_id"]
      )
    end)
  end

  @impl true
  def unpin_group_conversation(workspace, conversation_id) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationServer.unpin_conversation(
        workspace["default_group_id"],
        conversation_id,
        workspace["salix_tenant_id"]
      )
    end)
  end

  @impl true
  def update_group_conversation(workspace, conversation_id, attrs)
      when is_map(workspace) and is_map(attrs) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationServer.update_group_conversation(
        workspace["default_group_id"],
        conversation_id,
        attrs
      )
    end)
  end

  @impl true
  def get_group_conversation_with_messages(workspace, conversation_id, opts)
      when is_map(workspace) and is_list(opts) do
    group_id = workspace["default_group_id"]

    observe_salix(:salix_boundary, fn ->
      with {:ok, conversation} when is_map(conversation) <-
             SalixIM.Conversations.get_group_conversation_with_messages(
               group_id,
               conversation_id,
               opts
             ) do
        {:ok, annotate_stillfail_runs_on_one(group_id, conversation)}
      end
    end)
  end

  defp annotate_stillfail_runs_on_one(group_id, conversation) when is_map(conversation) do
    case annotate_stillfail_runs_on(group_id, [conversation]) do
      [updated] -> updated
      _ -> conversation
    end
  end

  defp annotate_stillfail_runs_on(group_id, conversations)
       when is_binary(group_id) and is_list(conversations) do
    has_station_run? =
      Enum.any?(conversations, fn
        %{"runs_on" => %{"kind" => "station", "device_id" => device_id}}
        when is_binary(device_id) and device_id != "" ->
          true

        _ ->
          false
      end)

    if not has_station_run? do
      conversations
    else
      case stillfail_stations_by_device(group_id) do
        # The directory database already failed: a second directory query would
        # only wait on the same pool again. The list keeps its unlabeled runs.
        :directory_unavailable ->
          conversations

        {:ok, stations_by_id} ->
          annotate_stillfail_runs_on(group_id, conversations, stations_by_id)
      end
    end
  end

  defp annotate_stillfail_runs_on(_group_id, conversations), do: conversations

  defp annotate_stillfail_runs_on(group_id, conversations, stations_by_id) do
    offline_stillfail_ids =
      offline_stillfail_device_ids(group_id, conversations, stations_by_id)

    Enum.map(conversations, fn
      %{"runs_on" => %{"kind" => "station", "device_id" => device_id} = runs_on} = conversation
      when is_binary(device_id) and device_id != "" ->
        case Map.get(stations_by_id, device_id) do
          %{} = station ->
            annotated =
              runs_on
              |> Map.put("device_kind", "stillfail")
              |> maybe_put("workspace", stillfail_workspace_label(station))

            Map.put(conversation, "runs_on", annotated)

          nil ->
            if MapSet.member?(offline_stillfail_ids, device_id) do
              Map.put(conversation, "runs_on", Map.put(runs_on, "device_kind", "stillfail"))
            else
              conversation
            end
        end

      conversation ->
        conversation
    end)
  end

  # Station runs on devices the live registry does not list (offline still.fail
  # stations) are looked up in the Group directory with one query. A directory
  # read failure only drops the label; the list read already succeeded.
  defp offline_stillfail_device_ids(group_id, conversations, stations_by_id) do
    missing =
      conversations
      |> Enum.flat_map(fn
        %{"runs_on" => %{"kind" => "station", "device_id" => device_id}}
        when is_binary(device_id) and device_id != "" ->
          if Map.has_key?(stations_by_id, device_id), do: [], else: [device_id]

        _ ->
          []
      end)
      |> Enum.uniq()

    case missing do
      [] ->
        MapSet.new()

      ids ->
        case SalixStore.StillfailStations.stillfail_device_ids(group_id, ids) do
          {:ok, set} -> set
          {:error, _reason} -> MapSet.new()
        end
    end
  end

  defp stillfail_stations_by_device(group_id) do
    case SalixEnv.StillfailDevices.list(group_id) do
      {:ok, stations} when is_list(stations) ->
        {:ok, Map.new(stations, &{&1["id"], &1})}

      {:error, {:stillfail_directory_unavailable, _reason}} ->
        :directory_unavailable

      # A Device read failure (not the directory database) keeps the offline
      # directory lookup below.
      _ ->
        {:ok, %{}}
    end
  end

  defp stillfail_workspace_label(station) when is_map(station) do
    case get_in(station, ["workspace", "name"]) do
      name when is_binary(name) and name != "" ->
        name

      _ ->
        case station["name"] do
          name when is_binary(name) and name != "" and name != "Monoid" -> name
          _ -> nil
        end
    end
  end

  @impl true
  def list_group_conversation_message_page(workspace, conversation_id, opts)
      when is_map(workspace) and is_list(opts) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.list_group_conversation_message_page(
        workspace["default_group_id"],
        conversation_id,
        opts
      )
    end)
  end

  @impl true
  def list_group_conversation_threads(workspace, conversation_id, opts)
      when is_map(workspace) and is_list(opts) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.list_group_conversation_threads(
        workspace["default_group_id"],
        conversation_id,
        opts
      )
    end)
  end

  @impl true
  def get_group_conversation_thread_messages(workspace, conversation_id, root_message_id, opts)
      when is_map(workspace) and is_binary(root_message_id) and is_list(opts) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.get_group_conversation_thread_messages(
        workspace["default_group_id"],
        conversation_id,
        root_message_id,
        opts
      )
    end)
  end

  @impl true
  def get_group_conversation_thread_summaries(workspace, conversation_id, root_message_ids)
      when is_map(workspace) and is_list(root_message_ids) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.get_group_conversation_thread_summaries(
        workspace["default_group_id"],
        conversation_id,
        root_message_ids
      )
    end)
  end

  @impl true
  def get_group_conversation_origin_thread_previews(
        workspace,
        conversation_id,
        parent_message_ids
      )
      when is_map(workspace) and is_list(parent_message_ids) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.get_group_conversation_origin_thread_previews(
        workspace["default_group_id"],
        conversation_id,
        parent_message_ids
      )
    end)
  end

  @impl true
  def count_group_conversation_unread_threads(
        workspace,
        conversation_id,
        baseline_seq,
        muted_ids,
        marked_unread_ids,
        read_overrides
      )
      when is_map(workspace) and is_integer(baseline_seq) and is_list(muted_ids) and
             is_list(marked_unread_ids) and is_list(read_overrides) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.count_group_conversation_unread_threads(
        workspace["default_group_id"],
        conversation_id,
        baseline_seq,
        muted_ids,
        marked_unread_ids,
        read_overrides
      )
    end)
  end

  @impl true
  def get_group_conversation_message_with_previews(workspace, conversation_id, message_id)
      when is_map(workspace) and is_binary(message_id) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.get_group_conversation_message(
        workspace["default_group_id"],
        conversation_id,
        message_id,
        reply_previews: true
      )
    end)
  end

  @impl true
  def subscribe_group_conversation(workspace, conversation_id, subscriber)
      when is_map(workspace) and SystemsRuntime.Proc.is_process(subscriber) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationServer.subscribe_group_conversation(
        workspace["default_group_id"],
        conversation_id,
        subscriber
      )
    end)
  end

  @impl true
  def subscribe_group_conversation_participant(
        workspace,
        conversation_id,
        participant_id,
        subscriber
      )
      when is_map(workspace) and SystemsRuntime.Proc.is_process(subscriber) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationServer.subscribe_group_conversation_participant(
        workspace["default_group_id"],
        conversation_id,
        participant_id,
        subscriber
      )
    end)
  end

  @impl true
  def get_group_conversation_participant_status(workspace, conversation_id, participant_id)
      when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationServer.get_group_conversation_participant_status(
        workspace["default_group_id"],
        conversation_id,
        participant_id
      )
    end)
  end

  @impl true
  def get_group_conversation_participant_history(workspace, conversation_id, participant_id, opts) do
    observe_salix(:salix_boundary, fn ->
      CommaWeb.ParticipantHistory.read(workspace, conversation_id, participant_id, opts)
    end)
  end

  @impl true
  def ensure_group_conversation_user_participant(workspace, conversation_id, user_id)
      when is_map(workspace) and is_binary(user_id) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationServer.ensure_group_conversation_user_participant(
        workspace["default_group_id"],
        conversation_id,
        %{
          "user_id" => user_id,
          "state" => "active",
          "notification_filter" => %{"messages" => "none", "statuses" => "none"}
        }
      )
    end)
  end

  @impl true
  def reconcile_group_conversation_router_participant(workspace, conversation_id)
      when is_map(workspace) and is_binary(conversation_id) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationInput.reconcile_group_conversation_router_participant(
        workspace["default_group_id"],
        conversation_id
      )
    end)
  end

  @impl true
  def list_group_conversation_participants(workspace, conversation_id, opts)
      when is_map(workspace) and is_list(opts) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.list_group_conversation_participants(
        workspace["default_group_id"],
        conversation_id,
        opts
      )
    end)
  end

  @impl true
  def get_group_conversation_messages(workspace, conversation_id) when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.list_group_conversation_messages(
        workspace["default_group_id"],
        conversation_id,
        tail: 1000
      )
    end)
  end

  @impl true
  def get_group_conversation_message(workspace, conversation_id, message_id)
      when is_map(workspace) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.Conversations.get_group_conversation_message(
        workspace["default_group_id"],
        conversation_id,
        message_id
      )
    end)
  end

  @impl true
  def append_group_conversation_message(workspace, conversation_id, attrs)
      when is_map(workspace) and is_map(attrs) do
    observe_salix(:deliver, fn ->
      SalixIM.ConversationServer.append_group_conversation_message(
        workspace["default_group_id"],
        conversation_id,
        attrs
      )
    end)
  end

  @impl true
  def write_task_file(workspace, conversation_id, name, body)
      when is_map(workspace) and is_binary(name) and is_binary(body) do
    name = task_file_name(name)
    folder = "/task/" <> conversation_id <> "/uploads/"
    path = folder <> SalixStore.Ids.new_message_id() <> "-" <> name

    with {:ok, worker} <- task_worker(workspace, conversation_id),
         :ok <- task_folder_room(worker, folder),
         {:ok, _} <- SalixAgent.Workspace.write(worker, path, body) do
      {:ok, %{"path" => path, "name" => name, "size" => byte_size(body)}}
    end
  end

  # The largest file a person puts in a Task together, as its upload route.
  @task_file_max_bytes 25 * 1024 * 1024

  @impl true
  def link_task_file(
        workspace,
        conversation_id,
        %{source: {source_scope, agent_id, %{} = ref}, file_name: name},
        key
      )
      when is_map(workspace) and is_binary(key) and key != "" do
    path =
      "/task/" <> conversation_id <> "/uploads/" <> key <> "-" <> task_file_name(name)

    size = ref["size"]

    with true <- (is_integer(size) and size <= @task_file_max_bytes) || {:error, :file_too_large},
         :ok <- authorize_agent_blob(source_scope, agent_id),
         {:ok, target_scope} <- resolve_workspace_scope(workspace),
         {:ok, worker} <- task_worker(target_scope, conversation_id),
         copy? = cross_tenant_scope?(source_scope, target_scope),
         :ok <- link_new_task_file(worker, path, agent_id, ref, copy?) do
      {:ok, %{"path" => path, "name" => task_file_name(name), "size" => size}}
    end
  end

  def link_task_file(_workspace, _conversation_id, _attachment, _key), do: {:error, :not_found}

  # A file already there is never replaced: a retry finds the same blob there
  # and takes no more room, and any other blob is refused. Cross-tenant
  # forwards copy bytes into a fresh target-owned blob so erasing the source
  # Tenant never breaks the target Task's attachment.
  defp link_new_task_file(worker, path, source_agent_id, %{"hash" => hash} = ref, copy?) do
    case SalixAgent.AgentWorkspace.entry(worker, path) do
      {:ok, %{"ref" => %{"hash" => ^hash}}} ->
        :ok

      {:ok, _other} ->
        {:error, {:conflict, "file_exists"}}

      {:error, :not_found} ->
        with :ok <- task_folder_room(worker, Path.dirname(path) <> "/") do
          if copy? do
            copy_blob_to_task_file(worker, path, source_agent_id, ref)
          else
            with {:ok, _file} <- SalixAgent.Workspace.put_ref(worker, path, ref), do: :ok
          end
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp copy_blob_to_task_file(worker, path, source_agent_id, ref) do
    with {:ok, stream, _size} <- SalixStore.Blob.stream(source_agent_id, ref),
         {:ok, _file} <- SalixAgent.Workspace.write_stream(worker, path, stream) do
      :ok
    end
  end

  defp cross_tenant_scope?(%{"salix_tenant_id" => tenant}, %{"salix_tenant_id" => tenant})
       when is_binary(tenant) and tenant != "",
       do: false

  defp cross_tenant_scope?(_source_scope, _target_scope), do: true

  @impl true
  def read_task_file(workspace, conversation_id, path) when is_map(workspace) do
    with :ok <- valid_task_file_path(path),
         {:ok, worker} <- task_worker(workspace, conversation_id) do
      SalixAgent.Workspace.read(worker, path)
    end
  end

  @impl true
  def open_task_file(workspace, conversation_id, path) when is_map(workspace) do
    with :ok <- valid_task_file_path(path),
         {:ok, worker} <- task_worker(workspace, conversation_id),
         {:ok, %{"ref" => %{} = ref} = entry} <- SalixAgent.AgentWorkspace.entry(worker, path) do
      {:ok,
       %{
         agent_id: worker,
         ref: ref,
         size: entry["size"] || 0,
         path: path
       }}
    else
      {:ok, _entry} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp valid_task_file_path(path) do
    if is_binary(path) and String.starts_with?(path, "/task/") and
         not String.contains?(path, ["\\", <<0>>]) and
         not Enum.member?(String.split(path, "/"), "..") do
      :ok
    else
      {:error, :not_found}
    end
  end

  # What a Task together's people and its Worker put in its folder, newest
  # upload first: the Task's shared files, at most 400.
  @task_folder_max 400
  @impl true
  def list_task_folder(workspace, conversation_id) when is_map(workspace) do
    # The Worker's whole folder: its workspace is this Task's alone, and it
    # may write anywhere under `/task/` (`SalixAgent.CollaborationPolicy`).
    folder = "/task/"
    uploads = "/task/" <> conversation_id <> "/uploads/"

    with {:ok, worker} <- task_worker(workspace, conversation_id),
         {:ok, entries} <- SalixAgent.AgentWorkspace.entries(worker, folder) do
      {:ok,
       entries
       |> Enum.reverse()
       |> Enum.take(@task_folder_max)
       |> Enum.map(fn {path, size} ->
         %{
           "path" => path,
           "name" => task_file_display_name(path),
           "size" => size,
           "uploaded" => String.starts_with?(path, uploads)
         }
       end)}
    end
  end

  # An upload's name without the id it was stored under.
  defp task_file_display_name(path) do
    base = Path.basename(path)

    if String.contains?(Path.dirname(path), "/uploads"),
      do: base |> String.split("-", parts: 2) |> List.last(),
      else: base
  end

  defp task_folder_room(worker, folder) do
    if length(SalixAgent.AgentWorkspace.list(worker, folder)) >= @task_uploads_max,
      do: {:error, {:bad_request, "A Task together holds at most #{@task_uploads_max} files."}},
      else: :ok
  end

  @impl true
  def home_slack_items(group, user, profile) do
    with {:ok, record} <- SalixIM.GroupDirectory.get_group(group),
         {:ok, home} <- SalixIM.ConversationIds.group_router(record),
         {:ok, conversation} <- SalixIM.Conversations.get_group_conversation_record(group, home) do
      rules = SalixIM.MailInteraction.active_scope_rules(conversation, user["id"])

      case Comma.MemberSourceItems.current_for_toolkit(profile, "slack") do
        %{collected?: true, items: items} ->
          {:ok, CommaWeb.ProactiveNotebook.filter_items(items, rules, 4, MapSet.new())}

        _ ->
          {:error, :uncollected}
      end
    end
  end

  # A Task together's own Worker: its workspace is the Task's folder.
  defp task_worker(workspace, conversation_id) do
    case SalixIM.Conversations.get_group_conversation_record(
           workspace["default_group_id"],
           conversation_id
         ) do
      {:ok,
       %{
         "kind" => "agent_task",
         "metadata" => %{"collaboration" => %{}},
         "task_worker_agent_id" => worker
       }}
      when is_binary(worker) and worker != "" ->
        {:ok, worker}

      _ ->
        {:error, :not_found}
    end
  end

  defp task_file_name(name) do
    name
    |> Path.basename()
    # The characters a message's file line names a path with.
    |> String.replace(~r/[^A-Za-z0-9._-]/, "_")
    |> String.slice(0, 120)
    |> case do
      "" -> "file"
      clean -> clean
    end
  end

  @impl true
  def append_product_event(workspace, conversation_id, event_type, data, idempotency_key)
      when is_map(workspace) do
    observe_salix(:deliver, fn ->
      SalixIM.ConversationServer.append_product_event(
        workspace["default_group_id"],
        conversation_id,
        event_type,
        data,
        idempotency_key
      )
    end)
  end

  @impl true
  def set_task_archived(workspace, conversation_id, action, version) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationServer.set_task_archived(
        workspace["default_group_id"],
        conversation_id,
        action,
        version
      )
    end)
  end

  @impl true
  def set_task_status(workspace, conversation_id, status, version, user_id) do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationServer.set_task_status(
        workspace["default_group_id"],
        conversation_id,
        status,
        version,
        user_id
      )
    end)
  end

  @impl true
  def switch_task_run(workspace, conversation_id, run, user_id) do
    observe_salix(:salix_boundary, fn ->
      case SalixIM.TaskRun.switch(workspace["default_group_id"], conversation_id, run, user_id) do
        {:ok, record} ->
          {:ok, record}

        {:error, {:placement, refusal}} ->
          refused(refusal, SalixIM.TaskPlacement.message(refusal))

        {:error, {:station, reason}} ->
          refused(reason, station_refusal(reason))

        {:error, {:bad_request, message}} ->
          refused(:invalid, message)

        {:error, _reason} = error ->
          error
      end
    end)
  end

  # Why a Task did not move, with a reason clients word in their language
  # when they know it, and the text they show when they do not.
  defp refused(reason, message),
    do: {:error, {:task_run_refused, refusal_reason(reason), message}}

  defp refusal_reason({:runs_on, {reason, _info}, _source}) when is_atom(reason), do: reason
  defp refusal_reason({:runs_on, reason, _source}) when is_atom(reason), do: reason
  defp refusal_reason({:model, {reason, _models}}) when is_atom(reason), do: reason
  defp refusal_reason({:model, reason}) when is_atom(reason), do: reason
  defp refusal_reason({:station_refused, _why}), do: :station_refused
  defp refusal_reason(reason) when is_atom(reason), do: reason
  defp refusal_reason(_reason), do: :refused

  defp station_refusal(reason), do: SalixIM.TaskRun.refusal_message({:station, reason})

  @impl true
  def accept_task_review(workspace, conversation_id, review_version)
      when is_map(workspace) and is_integer(review_version) and review_version > 0 do
    observe_salix(:salix_boundary, fn ->
      SalixIM.ConversationServer.accept_task_review(
        workspace["default_group_id"],
        conversation_id,
        review_version
      )
    end)
  end

  @impl true
  def reserve_group_conversation_message(workspace, conversation_id, attrs)
      when is_map(workspace) and is_map(attrs) do
    observe_salix(:deliver, fn ->
      SalixIM.ConversationServer.reserve_group_conversation_message(
        workspace["default_group_id"],
        conversation_id,
        attrs
      )
    end)
  end

  defp observe_salix(operation, fun) do
    SystemsObservability.Context.with_surface("comma", fn ->
      SystemsObservability.Trace.with_span(
        :comma_salix,
        %{component: "comma_product", surface: "comma", operation: operation},
        fn -> observe_salix_result(operation, fun) end,
        kind: :client
      )
    end)
  end

  defp observe_salix_result(operation, fun) do
    started = SystemsClock.monotonic_time()

    try do
      result = fun.()
      outcome = if match?({:error, _}, result), do: "error", else: "ok"

      CommaProduct.Telemetry.emit_operation(
        operation,
        outcome,
        SystemsClock.monotonic_time() - started
      )

      result
    rescue
      exception ->
        CommaProduct.Telemetry.emit_operation(
          operation,
          "error",
          SystemsClock.monotonic_time() - started
        )

        reraise exception, __STACKTRACE__
    end
  end

  # The Loop runtime owns the Loop rows; one indexed read for the Tasks.
  @impl true
  def task_loops(workspace, conversation_ids)
      when is_map(workspace) and is_list(conversation_ids) do
    observe_salix(:salix_boundary, fn ->
      SalixAgent.Loops.task_loops(workspace["default_group_id"], conversation_ids)
    end)
  end

  # A coding Task keeps its branch's pull request on its Workload each time a turn ended or its panel read it
  # (`SalixWeb.CodingSandboxes.remember/4`): the card shows what GitHub said then, in one indexed read for the Tasks.
  @impl true
  def task_pull_requests(workspace, conversation_ids)
      when is_map(workspace) and is_list(conversation_ids) do
    observe_salix(:salix_boundary, fn ->
      found =
        for {id, workload} <-
              SalixStore.CodingSandboxes.get_by_conversations(
                workspace["salix_tenant_id"],
                conversation_ids
              ),
            %{"number" => number, "state" => state, "url" => url} <-
              [get_in(workload.spec, ["facts", "pull_request", "value"])],
            is_integer(number) and is_binary(state) and is_binary(url),
            into: %{},
            do: {id, %{"number" => number, "state" => state, "url" => url}}

      {:ok, found}
    end)
  end

  @impl true
  def task_models(workspace, conversation_ids)
      when is_map(workspace) and is_list(conversation_ids) do
    group_id = workspace["default_group_id"]
    tenant_id = workspace["salix_tenant_id"]

    observe_salix(:salix_boundary, fn ->
      case conversation_ids do
        [] ->
          {:ok, %{}}

        ids ->
          with {:ok, conversations} <- SalixIM.ConversationPGStore.read_many(group_id, ids),
               {:ok, stations_by_task} <- SalixStore.StationTaskSessions.of_tasks(group_id, ids) do
            sandboxes = SalixStore.CodingSandboxes.get_by_conversations(tenant_id, ids)

            {models, _caches} =
              Enum.reduce(conversations, {%{}, empty_task_model_caches()}, fn
                {id, %{"kind" => "agent_task"} = conversation}, {acc, caches} ->
                  stations = Map.get(stations_by_task, id, [])

                  {model, caches} =
                    resolve_summary_task_model(
                      workspace,
                      conversation,
                      stations,
                      Map.get(sandboxes, id),
                      caches
                    )

                  if is_map(model),
                    do: {Map.put(acc, id, model), caches},
                    else: {acc, caches}

                _other, state ->
                  state
              end)

            {:ok, models}
          end
      end
    end)
  end

  @impl true
  def task_activity_participants(workspace, conversation_id) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, %{"kind" => "agent_task"}} <-
             SalixIM.Conversations.get_group_conversation(
               workspace["default_group_id"],
               conversation_id
             ),
           {:ok, roster} <-
             SalixIM.ConversationServer.get_group_conversation_task_worker_identities(
               workspace["default_group_id"],
               conversation_id
             ) do
        # Strictly [router, primary] in PR 1 (safe with client .max(2) / Enum.take(2)).
        participants =
          [roster["router"], roster["primary"]]
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq_by(& &1["participant_id"])
          |> Enum.map(&Map.take(&1, ["participant_id", "name", "agent_id"]))

        {:ok, participants}
      else
        {:error, _} = error -> error
        _ -> {:error, :not_found}
      end
    end)
  end

  @impl true
  def task_worker_sessions(workspace, conversation_id) do
    group_id = workspace["default_group_id"]
    tenant_id = workspace["salix_tenant_id"]

    observe_salix(:salix_boundary, fn ->
      with {:ok, %{"kind" => "agent_task"} = conversation} <-
             SalixIM.Conversations.get_group_conversation(group_id, conversation_id),
           {:ok, roster} <-
             SalixIM.ConversationServer.get_group_conversation_task_worker_identities(
               group_id,
               conversation_id
             ) do
        stations =
          case SalixStore.StationTaskSessions.of_task(group_id, conversation_id) do
            {:ok, rows} when is_list(rows) -> rows
            _ -> []
          end

        station_by_pid =
          Map.new(stations, fn row ->
            {get_in(row.start || %{}, ["participant_id"]), row.start || %{}}
          end)

        station_by_slot =
          Map.new(stations, fn row ->
            {get_in(row.start || %{}, ["slot"]), row.start || %{}}
          end)

        salix_task? = is_nil(conversation["runs_on"]) and stations == []

        workers =
          (roster["workers"] || [])
          |> Enum.take(6)
          |> Enum.map(fn worker ->
            pid = worker["participant_id"]
            slot = worker["session_slot"] || worker["target_key"] || "lead"
            label = worker["session_label"] || worker["name"] || slot
            start = station_by_pid[pid] || station_by_slot[slot] || %{}

            {model_name, runtime} =
              worker_session_model_and_runtime(worker, start, tenant_id, workspace, salix_task?)

            %{
              "participant_id" => pid,
              "agent_id" => worker["agent_id"],
              "name" => worker["name"] || label,
              "slot" => slot,
              "label" => label,
              "is_primary" => worker["primary"] == true
            }
            |> maybe_put_non_empty("model", model_name)
            |> maybe_put_non_empty("runtime", runtime)
          end)

        {:ok, workers}
      else
        {:error, _} = error -> error
        _ -> {:error, :not_found}
      end
    end)
  end

  defp worker_session_model_and_runtime(worker, start, tenant_id, workspace, salix_task?) do
    choice =
      case worker["session_model"] do
        %{} = explicit ->
          explicit

        _ when salix_task? and map_size(start) == 0 ->
          case worker_task_model_choice(workspace, worker["agent_id"]) do
            {:ok, default_choice} -> default_choice
            _ -> nil
          end

        _ ->
          nil
      end

    cond do
      is_map(choice) ->
        case public_task_model(choice, tenant_id) do
          %{"kind" => "runtime", "provider" => provider, "name" => name} ->
            {name, provider}

          %{"kind" => "catalog", "name" => name} ->
            {name, "salix"}

          %{"kind" => "platform"} ->
            {"platform", "salix"}

          _ ->
            worker_session_from_start(start, tenant_id)
        end

      true ->
        worker_session_from_start(start, tenant_id)
    end
  end

  defp worker_session_from_start(start, tenant_id) when is_map(start) do
    runtime =
      case start["runtime"] do
        r when is_binary(r) and r != "" -> r
        _ -> nil
      end

    model =
      case start["model"] do
        m when is_binary(m) and m != "" ->
          case public_task_model(
                 %{"kind" => "runtime", "provider" => runtime, "model" => m},
                 tenant_id
               ) do
            %{"name" => name} when is_binary(name) and name != "" -> name
            _ -> m
          end

        _ ->
          nil
      end

    {model, runtime}
  end

  defp worker_session_from_start(_start, _tenant_id), do: {nil, nil}

  defp maybe_put_non_empty(map, key, value) when is_binary(value) and value != "",
    do: Map.put(map, key, value)

  defp maybe_put_non_empty(map, _key, _value), do: map

  @doc """
  Where a Task runs and the model it runs, which Task panels show instead of
  its Agent. `place` is `{kind: salix}`, `{kind: cloud_vm}` or
  `{kind: station, device_id, name}`. `model` is `{kind: platform}`,
  `{kind: catalog, name, vendor}`, `{kind: runtime, provider, name, vendor}`
  (`name` nil when the station runs its runtime's default), or nil when it is
  not known. `vendor` is the model's maker (`anthropic`, `openai`, …), whose
  mark clients show for the Task's Worker; nil when it is not known.

  A sandbox Task's run has `place` `{kind: sandbox, repo?, state, reason?,
  task_models?}` and `facts`: what its sandbox and GitHub answered last
  (`SalixWeb.CodingSandboxes.remember/4`), each part only once read:
  `usage` (the token use, nil when none), `changes` (`{files, additions,
  deletions}`) and `pull_request` (the branch's, nil when it has none). Its
  model is the one its station's Session runs now (`SalixIM.TaskRun` switches
  it), else the one its sandbox was made with. `task_models` lists, by
  runtime, the models its station runs (what a switch may name); absent
  while the sandbox is not connected.
  """
  @impl true
  def task_run(workspace, conversation_id) do
    group_id = workspace["default_group_id"]

    observe_salix(:salix_boundary, fn ->
      with {:ok, %{"kind" => "agent_task"} = conversation} <-
             SalixIM.Conversations.get_group_conversation(group_id, conversation_id) do
        read_task_run(workspace, conversation)
      else
        {:ok, _not_a_task} -> {:error, :not_found}
        {:error, _reason} = error -> error
      end
    end)
  end

  @impl true
  def task_run_for_conversation(workspace, %{"kind" => "agent_task"} = conversation) do
    observe_salix(:salix_boundary, fn -> read_task_run(workspace, conversation) end)
  end

  def task_run_for_conversation(_workspace, _conversation), do: {:error, :not_found}

  defp read_task_run(workspace, conversation) do
    group_id = workspace["default_group_id"]
    conversation_id = conversation["conversation_id"]

    with {:ok, stations} <- SalixStore.StationTaskSessions.of_task(group_id, conversation_id) do
      case {conversation, stations} do
        {%{"runs_on" => %{"kind" => "sandbox"}}, stations} ->
          {:ok, coding_task_run(workspace, conversation, stations)}

        {_conversation, []} ->
          {:ok,
           %{"place" => TaskPlace.salix(), "model" => salix_task_model(workspace, conversation)}}

        {_conversation, [_ | _]} ->
          case select_primary_station_row(group_id, conversation_id, stations) do
            nil ->
              {:ok, station_task_run_without_primary(workspace, hd(stations))}

            primary_station ->
              {:ok, station_task_run(workspace, primary_station)}
          end
      end
    end
  end

  defp resolve_summary_task_model(workspace, conversation, stations, workload, caches) do
    tenant_id = workspace["salix_tenant_id"]

    case {conversation, stations} do
      {%{"runs_on" => %{"kind" => "sandbox"}}, stations} ->
        sandbox = if workload, do: workload.spec, else: %{}

        start =
          case pick_primary_station_row(stations, nil) do
            %{start: start} when is_map(start) -> start
            _ -> if is_map(sandbox["start"]), do: sandbox["start"], else: %{}
          end

        coding_summary_task_model(tenant_id, sandbox, start, caches)

      {_conversation, []} ->
        salix_summary_task_model(workspace, conversation, caches)

      {_conversation, [_ | _]} ->
        case pick_primary_station_row(stations, nil) do
          nil -> {nil, caches}
          primary_station -> station_summary_task_model(workspace, primary_station, caches)
        end
    end
  end

  defp empty_task_model_caches,
    do: %{agents: %{}, devices: %{}, models: %{}, sandbox_codex: %{}}

  defp resolve_coding_task_model(tenant_id, sandbox, start, caches) do
    runtime = start["runtime"] || sandbox["runtime"]

    cond do
      is_binary(start["model"]) and start["model"] != "" ->
        cached_public_task_model(
          %{"kind" => "runtime", "provider" => runtime, "model" => start["model"]},
          tenant_id,
          caches
        )

      runtime in [nil, "", "codex"] ->
        {platform?, caches} =
          cached_sandbox_codex_platform?(tenant_id, sandbox["account_id"], caches)

        model =
          if platform?,
            do: %{"kind" => "platform"},
            else: %{
              "kind" => "runtime",
              "provider" => "codex",
              "name" => nil,
              "vendor" => "openai"
            }

        {model, caches}

      is_binary(runtime) and runtime != "" ->
        {%{
           "kind" => "runtime",
           "provider" => runtime,
           "name" => nil,
           "vendor" => runtime_vendor(runtime)
         }, caches}

      true ->
        {nil, caches}
    end
  end

  defp cached_sandbox_codex_platform?(tenant_id, account_id, caches) do
    key = {tenant_id, account_id}

    case Map.fetch(caches.sandbox_codex, key) do
      {:ok, value} ->
        {value, caches}

      :error ->
        value = SalixWeb.StationProfiles.sandbox_codex_platform?(tenant_id, account_id)
        {value, %{caches | sandbox_codex: Map.put(caches.sandbox_codex, key, value)}}
    end
  end

  defp coding_summary_task_model(tenant_id, sandbox, start, caches),
    do: resolve_coding_task_model(tenant_id, sandbox, start, caches)

  defp salix_summary_task_model(workspace, conversation, caches) do
    tenant_id = workspace["salix_tenant_id"]

    case SalixIM.TaskCardProjection.task_session_model(conversation) do
      %{} = choice ->
        cached_public_task_model(choice, tenant_id, caches)

      nil ->
        case conversation["task_worker_agent_id"] do
          agent_id when is_binary(agent_id) ->
            case Map.fetch(caches.agents, agent_id) do
              {:ok, cached} ->
                {cached, caches}

              :error ->
                {model, caches} =
                  case worker_task_model_choice(workspace, agent_id) do
                    {:ok, choice} -> cached_public_task_model(choice, tenant_id, caches)
                    {:error, _reason} -> {nil, caches}
                  end

                {model, %{caches | agents: Map.put(caches.agents, agent_id, model)}}
            end

          _ ->
            {nil, caches}
        end
    end
  end

  defp station_summary_task_model(workspace, %{device_id: device_id} = station, caches) do
    group_id = workspace["default_group_id"]
    tenant_id = workspace["salix_tenant_id"]
    start = if is_map(station.start), do: station.start, else: %{}
    runtime = start["runtime"]

    cond do
      is_binary(start["model"]) and start["model"] != "" ->
        cached_public_task_model(
          %{"kind" => "runtime", "provider" => runtime, "model" => start["model"]},
          tenant_id,
          caches
        )

      runtime in [nil, "", "codex"] ->
        {group_station?, caches} = cached_group_station?(tenant_id, group_id, device_id, caches)

        cond do
          group_station? ->
            {%{"kind" => "platform"}, caches}

          is_binary(runtime) and runtime != "" ->
            {%{
               "kind" => "runtime",
               "provider" => runtime,
               "name" => nil,
               "vendor" => runtime_vendor(runtime)
             }, caches}

          true ->
            {nil, caches}
        end

      is_binary(runtime) and runtime != "" ->
        {%{
           "kind" => "runtime",
           "provider" => runtime,
           "name" => nil,
           "vendor" => runtime_vendor(runtime)
         }, caches}

      true ->
        {nil, caches}
    end
  end

  defp cached_group_station?(tenant_id, group_id, device_id, caches) do
    key = {group_id, device_id}

    case Map.fetch(caches.devices, key) do
      {:ok, value} ->
        {value, caches}

      :error ->
        cloud_vm? = device_id == SalixStore.RuntimeIds.cloud_vm_device_id(group_id)

        group_station? =
          case SalixStore.ComputeStation.device_owner(tenant_id, group_id, device_id) do
            {_kind, %{"owner" => owner}} when owner in ["group_default", "group_station"] -> true
            :unmanaged -> cloud_vm?
            _ -> false
          end

        {group_station?, %{caches | devices: Map.put(caches.devices, key, group_station?)}}
    end
  end

  defp cached_public_task_model(choice, tenant_id, caches) do
    key = {choice, tenant_id}

    case Map.fetch(caches.models, key) do
      {:ok, value} ->
        {value, caches}

      :error ->
        value = public_task_model(choice, tenant_id)
        {value, %{caches | models: Map.put(caches.models, key, value)}}
    end
  end

  defp salix_task_model(workspace, conversation) do
    case task_model_choice(workspace, conversation) do
      {:ok, choice} -> public_task_model(choice, workspace["salix_tenant_id"])
      {:error, _reason} -> nil
    end
  end

  defp public_task_model(%{"kind" => "platform"}, _tenant_id), do: %{"kind" => "platform"}

  defp public_task_model(%{"kind" => kind} = choice, tenant_id)
       when kind in ["catalog", "runtime"] do
    public =
      case ModelChoice.public(choice, tenant_id) do
        {:ok, public} -> public
        {:error, _reason} -> %{}
      end

    name =
      case public["model_display_name"] do
        name when is_binary(name) and name != "" -> name
        _unknown -> choice["model"]
      end

    if kind == "runtime",
      do: %{
        "kind" => "runtime",
        "provider" => choice["provider"],
        "name" => name,
        "vendor" => public["model_vendor"] || runtime_vendor(choice["provider"])
      },
      else: %{"kind" => "catalog", "name" => name, "vendor" => public["model_vendor"]}
  end

  defp public_task_model(_choice, _tenant_id), do: nil

  # A station's Session runs what it was invited with (`start`). Group-owned
  # Stations run the platform model with Codex when the Task names no model
  # (`SalixWeb.StationTasks`); other Stations use their runtime's default.
  defp station_task_run(workspace, %{device_id: device_id} = station) do
    group_id = workspace["default_group_id"]
    cloud_vm? = device_id == SalixStore.RuntimeIds.cloud_vm_device_id(group_id)

    place =
      if cloud_vm?,
        do: TaskPlace.cloud_vm(),
        else: %{
          "kind" => "station",
          "device_id" => device_id,
          "name" => station_name(workspace, device_id)
        }

    %{"place" => place, "model" => station_task_model(workspace, station)}
  end

  defp station_task_model(workspace, %{device_id: device_id} = station) do
    group_id = workspace["default_group_id"]
    tenant_id = workspace["salix_tenant_id"]
    start = if is_map(station.start), do: station.start, else: %{}
    cloud_vm? = device_id == SalixStore.RuntimeIds.cloud_vm_device_id(group_id)

    group_station? =
      case SalixStore.ComputeStation.device_owner(tenant_id, group_id, device_id) do
        {_kind, %{"owner" => owner}} when owner in ["group_default", "group_station"] -> true
        :unmanaged -> cloud_vm?
        _ -> false
      end

    runtime = start["runtime"]

    cond do
      is_binary(start["model"]) and start["model"] != "" ->
        public_task_model(
          %{"kind" => "runtime", "provider" => runtime, "model" => start["model"]},
          tenant_id
        )

      group_station? and runtime in [nil, "", "codex"] ->
        %{"kind" => "platform"}

      is_binary(runtime) and runtime != "" ->
        %{
          "kind" => "runtime",
          "provider" => runtime,
          "name" => nil,
          "vendor" => runtime_vendor(runtime)
        }

      true ->
        nil
    end
  end

  defp station_task_run_without_primary(workspace, %{device_id: device_id}) do
    group_id = workspace["default_group_id"]
    cloud_vm? = device_id == SalixStore.RuntimeIds.cloud_vm_device_id(group_id)

    place =
      if cloud_vm?,
        do: TaskPlace.cloud_vm(),
        else: %{
          "kind" => "station",
          "device_id" => device_id,
          "name" => station_name(workspace, device_id)
        }

    %{"place" => place, "model" => nil}
  end

  # A sandbox Task runs on a managed sandbox (`SalixStore.CodingSandboxes`): the
  # place carries the sandbox's state and, for a coding Task, its repository
  # and session branch; a Task without a repository sends no `repo`. Its
  # model is what its station's Session was started with: the Session taking
  # part now (`stations`, a switch replaces it), else the sandbox's own start.
  # A start that names no model runs its runtime's default: for Codex, the
  # platform's `worker` model when the sandbox is lent no workspace Codex
  # account (`SalixWeb.StationProfiles.sandbox_codex_platform?/2`).
  defp coding_task_run(workspace, conversation, stations) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    sandbox =
      case SalixStore.CodingSandboxes.get_by_conversation(
             tenant_id,
             conversation["conversation_id"]
           ) do
        {:ok, workload} -> workload.spec
        {:error, _} -> %{}
      end

    start =
      case select_primary_station_row(group_id, conversation["conversation_id"], stations) do
        %{start: start} when is_map(start) -> start
        _ -> if is_map(sandbox["start"]), do: sandbox["start"], else: %{}
      end

    repo = conversation["repo"] || sandbox["repo"] || %{}
    device_id = sandbox["device_id"] || get_in(conversation, ["runs_on", "device_id"])

    model = coding_task_model(tenant_id, sandbox, start)

    %{
      "place" =>
        %{"kind" => "sandbox", "state" => sandbox["state"] || "starting"}
        |> then(fn place ->
          case Map.take(repo, ~w(owner name base_ref branch)) do
            %{"owner" => _, "name" => _} = repo -> Map.put(place, "repo", repo)
            _ -> place
          end
        end)
        |> then(fn place ->
          if is_binary(sandbox["reason"]),
            do: Map.put(place, "reason", sandbox["reason"]),
            else: place
        end)
        |> Map.merge(
          sandbox_station(
            tenant_id,
            group_id,
            device_id,
            SalixWeb.CodingSandboxes.screen_owner(sandbox, conversation)
          )
        ),
      "model" => model,
      "facts" => coding_facts(sandbox["facts"])
    }
  end

  defp coding_task_model(tenant_id, sandbox, start) do
    {model, _caches} =
      resolve_coding_task_model(tenant_id, sandbox, start, empty_task_model_caches())

    model
  end

  # What the sandbox's station last said of itself, while it is connected, in
  # the one read of its Device. `task_models`: the models it runs, by runtime,
  # which a switch of the Task's model may name, checked the same way
  # (`Salix.Bindings.AgentConversations`). `screen_owner`: it can show its
  # display, and to whom: the Task's owner
  # (`SalixWeb.CodingSandboxes.show_screen/4`), so that person's client offers
  # the screen and no one else's does. A display fact; it grants nothing.
  # `screen_device`: the Device the sandbox runs as, whose display a client
  # views (`SalixWeb.CodingSandboxes.show_screen/4` answers the same).
  # `screen_active`: something is on that display now (a Session's browser is
  # open on it in the turn under way), so the owner's client shows the screen
  # in the conversation while `screen_active` stands.
  defp sandbox_station(tenant_id, group_id, device_id, owner) do
    case SalixEnv.Registry.get_device(tenant_id, group_id, device_id) do
      {:ok, %{"status" => "connected"} = device} ->
        capabilities = get_in(device, ["meta", "capabilities"]) || %{}

        models =
          case capabilities["task_models"] do
            %{} = models ->
              %{
                "task_models" =>
                  Map.take(
                    models,
                    ~w(claude codex agy grok devin hermes kiro dsh pi cursor copilot)
                  )
              }

            _none ->
              %{}
          end

        cond do
          not (is_binary(owner) and SalixWeb.CodingSandboxes.serves_screen?(device)) ->
            models

          SalixWeb.CodingSandboxes.screen_active?(device) ->
            Map.merge(models, %{
              "screen_owner" => owner,
              "screen_device" => device_id,
              "screen_active" => true
            })

          true ->
            Map.merge(models, %{"screen_owner" => owner, "screen_device" => device_id})
        end

      _ ->
        %{}
    end
  end

  # What a coding Task's sandbox and GitHub answered last: each part's value, once read.
  defp coding_facts(%{} = facts) do
    for {part, %{"value" => value}} <- facts,
        part in ~w(usage changes pull_request),
        into: %{},
        do: {part, sanitize_coding_fact(part, value)}
  end

  defp coding_facts(_facts), do: %{}

  defp sanitize_coding_fact("usage", value), do: CommaWeb.Coding.Usage.public_usage(value)
  defp sanitize_coding_fact(_part, value), do: value

  @doc false
  def select_primary_station_row(_group_id, _conversation_id, []), do: nil

  def select_primary_station_row(group_id, conversation_id, stations) when is_list(stations) do
    primary_info =
      case SalixIM.ConversationServer.get_group_conversation_task_worker_identities(
             group_id,
             conversation_id
           ) do
        {:ok, %{"primary" => %{} = primary}} -> primary
        _ -> nil
      end

    pick_primary_station_row(stations, primary_info)
  end

  @doc false
  def pick_primary_station_row([], _primary_info), do: nil

  def pick_primary_station_row(stations, primary_info) when is_list(stations) do
    primary_pid = primary_info && primary_info["participant_id"]
    primary_slot = primary_info && (primary_info["session_slot"] || "lead")

    Enum.find(stations, fn row ->
      is_binary(primary_pid) and primary_pid != "" and
        get_in(row.start || %{}, ["participant_id"]) == primary_pid
    end) ||
      Enum.find(stations, fn row ->
        get_in(row.start || %{}, ["is_primary"]) == true
      end) ||
      Enum.find(stations, fn row ->
        slot = get_in(row.start || %{}, ["slot"])
        is_binary(slot) and slot != "" and slot == (primary_slot || "lead")
      end) ||
      Enum.find(stations, &untagged_legacy_lead_row?/1)
  end

  defp untagged_legacy_lead_row?(row) do
    start = row.start || %{}
    slot = start["slot"]
    is_primary = start["is_primary"]
    is_primary != false and (is_nil(slot) or slot == "" or slot == "lead")
  end

  # The maker of the models a runtime runs by default.
  defp runtime_vendor("claude"), do: "anthropic"
  defp runtime_vendor("codex"), do: "openai"
  defp runtime_vendor(_runtime), do: nil

  defp station_name(workspace, device_id) do
    case SalixEnv.Control.get_environment(
           device_id,
           workspace["default_group_id"],
           workspace["salix_tenant_id"]
         ) do
      {:ok, device} -> Comma.Devices.display_name(device)
      {:error, _reason} -> nil
    end
  end

  @impl true
  def suggestion_target(workspace, conversation_id, opts)
      when is_map(workspace) and is_binary(conversation_id) and is_list(opts) do
    observe_salix(:salix_boundary, fn ->
      with {:ok, resolved} <- resolve_workspace_scope(workspace) do
        resolve_opts = Keyword.put_new(opts, :router_agent_id, resolved["router_agent_id"])

        SalixIM.SuggestionTarget.resolve(
          resolved["default_group_id"],
          conversation_id,
          resolve_opts
        )
      end
    end)
  end

  @impl true
  def conversation_activity_context(workspace, conversation_id) when is_map(workspace) do
    with {:ok, workspace} <- resolve_workspace_scope(workspace),
         true <- conversation_id == workspace["router_conversation_id"],
         {:ok,
          %{
            "conversation_id" => ^conversation_id,
            "router_participant_id" => participant_id
          }} <- ensure_group_router_conversation(workspace),
         true <- SalixStore.Ids.valid_participant_id?(participant_id) do
      {:ok,
       %{
         participant_id: participant_id,
         conversation_id: conversation_id
       }}
    else
      false -> {:error, :invalid_group_router_conversation}
      {:error, _} = error -> error
      _ -> {:error, :conversation_agent_participant_not_found}
    end
  end

  @impl true
  def list_agent_skills(workspace) when is_map(workspace) do
    with {:ok, workspace} <- resolve_workspace_scope(workspace) do
      SalixAgent.SkillCatalog.list(workspace["router_agent_id"], workspace["salix_tenant_id"])
    end
  end

  @impl true
  def read_agent_skill_file(workspace, skill_id, path, max_bytes)
      when is_map(workspace) and is_binary(skill_id) and is_binary(path) and
             is_integer(max_bytes) and max_bytes > 0 do
    with {:ok, workspace} <- resolve_workspace_scope(workspace) do
      SalixAgent.SkillCatalog.read_file(
        workspace["router_agent_id"],
        workspace["salix_tenant_id"],
        skill_id,
        path,
        max_bytes
      )
    end
  end

  @impl true
  def write_agent_file(workspace, path, body)
      when is_map(workspace) and is_binary(path) and is_binary(body) do
    with {:ok, workspace} <- resolve_workspace_scope(workspace) do
      SalixAgent.Workspace.write(workspace["router_agent_id"], path, body)
    end
  end

  @impl true
  def write_agent_file_conditional(workspace, path, body, opts)
      when is_map(workspace) and is_binary(path) and is_binary(body) and is_list(opts) do
    if_match = Keyword.get(opts, :if_match)
    entrypoint = Keyword.get(opts, :entrypoint, "whiteboard")
    actor_type = Keyword.get(opts, :actor_type, "user")
    unique_key = Base.url_encode64(SystemsRuntime.Proc.random_bytes(16), padding: false)
    write_opts = [idempotency_key: unique_key, entrypoint: entrypoint, actor_type: actor_type]

    with {:ok, %{"router_agent_id" => agent_id}} when is_binary(agent_id) and agent_id != "" <-
           resolve_workspace_scope(workspace) do
      case if_match do
        "none" ->
          case SalixAgent.Workspace.write(
                 agent_id,
                 path,
                 body,
                 Keyword.put(write_opts, :if_none_match, true)
               ) do
            {:error, :destination_exists} -> {:error, :conflict}
            other -> other
          end

        "*" ->
          SalixAgent.Workspace.write(agent_id, path, body, write_opts)

        expected_hash when is_binary(expected_hash) and expected_hash != "" ->
          case SalixAgent.Workspace.replace_if_hash(
                 agent_id,
                 path,
                 body,
                 expected_hash,
                 write_opts
               ) do
            {:error, :hash_mismatch} -> {:error, :conflict}
            {:error, :not_found} -> {:error, :conflict}
            other -> other
          end

        _other ->
          {:error, :precondition_required}
      end
    else
      {:ok, _scope_without_router} -> {:error, :router_not_configured}
      {:error, _reason} = error -> error
    end
  end

  @impl true
  def write_agent_file_stream(workspace, path, stream)
      when is_map(workspace) and is_binary(path) do
    with {:ok, workspace} <- resolve_workspace_scope(workspace) do
      SalixAgent.Workspace.write_stream(workspace["router_agent_id"], path, stream)
    end
  end

  @impl true
  def begin_agent_file_upload(workspace, size) when is_map(workspace) and is_integer(size) do
    with {:ok, workspace} <- resolve_workspace_scope(workspace),
         {:ok, upload_id} <- SalixStore.Blob.begin_parts(workspace["router_agent_id"], size) do
      {:ok, %{upload_id: upload_id, part_size: SalixStore.Blob.upload_part_size()}}
    end
  end

  @impl true
  def put_agent_file_upload_part(workspace, upload_id, number, body)
      when is_map(workspace) and is_binary(body) do
    with {:ok, workspace} <- resolve_workspace_scope(workspace) do
      SalixStore.Blob.put_part(workspace["router_agent_id"], upload_id, number, body)
    end
  end

  @impl true
  def finish_agent_file_upload(workspace, upload_id, path, etags)
      when is_map(workspace) and is_binary(path) do
    with {:ok, workspace} <- resolve_workspace_scope(workspace),
         agent_id = workspace["router_agent_id"],
         {:ok, ref} <- SalixStore.Blob.finish_parts(agent_id, upload_id, etags),
         {:ok, _file} <- SalixAgent.Workspace.write_prepared(agent_id, path, ref) do
      {:ok, %{"path" => path, "size" => ref.size}}
    end
  end

  @impl true
  def read_agent_file(workspace, path, max_bytes)
      when is_map(workspace) and is_binary(path) and is_integer(max_bytes) and max_bytes > 0 do
    max_bytes = min(max_bytes, @max_workspace_file_read_bytes)

    with {:ok, workspace} <- resolve_workspace_scope(workspace) do
      case SalixAgent.Workspace.stream(workspace["router_agent_id"], path) do
        {:ok, _stream, size} when is_integer(size) and size > max_bytes ->
          {:error, :too_large}

        {:ok, stream, size} when is_integer(size) and size >= 0 ->
          read_bounded_stream(stream, max_bytes)

        {:ok, _stream, _invalid_size} ->
          {:error, :workspace_file_unavailable}

        {:error, _reason} = error ->
          error
      end
    end
  end

  @impl true
  def agent_file_ref(workspace, path) when is_map(workspace) and is_binary(path) do
    with {:ok, workspace} <- resolve_workspace_scope(workspace),
         agent_id = workspace["router_agent_id"],
         {:ok, ref} <- SalixAgent.Workspace.ref(agent_id, path) do
      {:ok, %{agent_id: agent_id, ref: ref}}
    end
  end

  @impl true
  def list_agent_files(workspace, dir, opts) when is_map(workspace) and is_binary(dir) do
    with {:ok, scope} <- resolve_workspace_scope(workspace),
         do: CommaWeb.AgentFiles.list(scope, dir, opts)
  end

  @impl true
  def read_agent_file_as(workspace, path, max_bytes, reader)
      when is_map(workspace) and is_binary(path) and is_integer(max_bytes) and max_bytes > 0 and
             is_binary(reader) do
    max_bytes = min(max_bytes, @max_workspace_file_read_bytes)

    with {:ok, scope} <- resolve_workspace_scope(workspace),
         do: CommaWeb.AgentFiles.read(scope, path, max_bytes, reader)
  end

  @impl true
  def write_agent_file_as(workspace, path, body, opts)
      when is_map(workspace) and is_binary(path) and is_binary(body) and is_list(opts) do
    with {:ok, scope} <- resolve_workspace_scope(workspace),
         do: CommaWeb.AgentFiles.write(scope, path, body, opts)
  end

  @impl true
  def delete_agent_file(workspace, path, opts)
      when is_map(workspace) and is_binary(path) and is_list(opts) do
    with {:ok, scope} <- resolve_workspace_scope(workspace),
         do: CommaWeb.AgentFiles.delete(scope, path, opts)
  end

  @impl true
  def get_router_instructions(workspace) when is_map(workspace) do
    with {:ok, scope} <- resolve_workspace_scope(workspace),
         {:ok, router} <- workspace_agent(scope, "router") do
      {:ok, SalixAgent.ToolPolicy.system_prompt("router", router) || ""}
    end
  end

  @impl true
  def set_router_instructions(workspace, content, opts)
      when is_map(workspace) and is_binary(content) and is_list(opts) do
    expected = Keyword.get(opts, :expected_hash)

    # Checked on the record each write attempt replaces, so a change saved
    # meanwhile (Drive, Settings, the Router's own import) is never overwritten.
    precondition = fn router ->
      with :ok <- instructions_unchanged(router, expected),
           do: instructions_clearable(content, router)
    end

    with {:ok, scope} <- resolve_workspace_scope(workspace),
         {:ok, router} <- workspace_agent(scope, "router"),
         {:ok, updated} <-
           SalixAgent.Control.configure_if(
             router["agent_id"],
             %{"router_system_prompt" => content},
             scope["salix_tenant_id"],
             precondition
           ) do
      {:ok, SalixAgent.ToolPolicy.system_prompt("router", updated) || ""}
    end
  end

  defp instructions_unchanged(_router, nil), do: :ok

  defp instructions_unchanged(router, expected) do
    current = SalixAgent.ToolPolicy.system_prompt("router", router) || ""

    if SalixStore.Crypto.hex(current) == expected,
      do: :ok,
      else: {:error, {:conflict, "the instructions changed"}}
  end

  # Without its own instructions the Router runs with the shared
  # `system_prompt`, which this does not change: clearing would only bring that
  # one back.
  defp instructions_clearable(content, router) do
    if String.trim(content) == "" and router["system_prompt"] not in [nil, ""],
      do: {:error, {:bad_request, "the instructions cannot be cleared"}},
      else: :ok
  end

  @impl true
  def read_agent_blob(workspace, agent_id, ref, max_bytes)
      when is_map(workspace) and is_binary(agent_id) and is_map(ref) and
             is_integer(max_bytes) and max_bytes > 0 do
    max_bytes = min(max_bytes, @max_workspace_file_read_bytes)

    with :ok <- authorize_agent_blob(workspace, agent_id),
         {:ok, stream, size, _filename} <-
           SalixIM.Ports.AgentWorkspace.read_ref_stream(agent_id, ref, "resource"),
         true <- is_integer(size) and size >= 0 and size <= max_bytes do
      read_bounded_stream(stream, max_bytes)
    else
      false -> {:error, :not_found}
      {:error, _reason} = error -> error
      _invalid -> {:error, :workspace_file_unavailable}
    end
  end

  def read_agent_blob(_workspace, _agent_id, _blob_ref, _max_bytes), do: {:error, :not_found}

  @impl true
  def stream_agent_blob(workspace, agent_id, ref, range)
      when is_map(workspace) and is_binary(agent_id) and is_map(ref) do
    with :ok <- authorize_agent_blob(workspace, agent_id),
         {:ok, stream, size, _filename} <- read_ref_stream(agent_id, ref, range),
         true <- is_integer(size) and size >= 0 do
      {:ok, stream, size}
    else
      false -> {:error, :not_found}
      {:error, _reason} = error -> error
      _invalid -> {:error, :workspace_file_unavailable}
    end
  end

  def stream_agent_blob(_workspace, _agent_id, _blob_ref, _range), do: {:error, :not_found}

  @impl true
  def presign_agent_blob(workspace, agent_id, ref, opts)
      when is_map(workspace) and is_binary(agent_id) and is_map(ref) and is_list(opts) do
    with :ok <- authorize_agent_blob(workspace, agent_id) do
      SalixStore.Blob.presign(agent_id, ref, opts)
    end
  end

  def presign_agent_blob(_workspace, _agent_id, _blob_ref, _opts), do: {:error, :not_found}

  @impl true
  def link_agent_blob(workspace, agent_id, ref, path)
      when is_map(workspace) and is_binary(agent_id) and is_map(ref) and is_binary(path) do
    with :ok <- authorize_agent_blob(workspace, agent_id),
         {:ok, workspace} <- resolve_workspace_scope(workspace) do
      SalixAgent.Workspace.put_ref(workspace["router_agent_id"], path, ref)
    end
  end

  def link_agent_blob(_workspace, _agent_id, _ref, _path), do: {:error, :not_found}

  defp read_ref_stream(agent_id, ref, nil),
    do: SalixIM.Ports.AgentWorkspace.read_ref_stream(agent_id, ref, "resource")

  defp read_ref_stream(agent_id, ref, range),
    do: SalixIM.Ports.AgentWorkspace.read_ref_stream(agent_id, ref, "resource", range)

  # Blob storage uses global UUID keys: the sender Agent must belong to the
  # caller's Group for its blob to be read.
  defp authorize_agent_blob(workspace, agent_id) do
    with {:ok, workspace} <- resolve_workspace_scope(workspace),
         group_id = workspace["default_group_id"],
         true <- SalixStore.Ids.valid_agent_id_for_group?(agent_id, group_id),
         {:ok, agent} <- SalixAgent.Control.get(agent_id, workspace["salix_tenant_id"]),
         true <- agent["group_id"] == group_id do
      :ok
    else
      false -> {:error, :not_found}
      {:error, _reason} = error -> error
      _invalid -> {:error, :workspace_file_unavailable}
    end
  end

  defp read_bounded_stream(stream, max_bytes) do
    result =
      try do
        Enum.reduce_while(stream, {[], 0}, fn
          chunk, {chunks, total_bytes} when is_binary(chunk) ->
            next_bytes = total_bytes + byte_size(chunk)

            if next_bytes > max_bytes do
              {:halt, {:error, :too_large}}
            else
              {:cont, {[chunk | chunks], next_bytes}}
            end

          _invalid_chunk, _state ->
            {:halt, {:error, :workspace_file_unavailable}}
        end)
      rescue
        _error -> {:error, :workspace_file_unavailable}
      catch
        _kind, _reason -> {:error, :workspace_file_unavailable}
      end

    case result do
      {:error, _reason} = error -> error
      {chunks, _total_bytes} -> {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
    end
  end

  defp ensure_workspace_tenant(workspace) do
    if shared_org_tenant?(workspace) do
      :ok
    else
      tenant_id = workspace["salix_tenant_id"]

      with {:ok, config} <- workspace_tenant_config(workspace) do
        ensure_salix_tenant(
          tenant_id,
          %{"tenant_id" => tenant_id, "name" => workspace["name"]}
          |> maybe_put("config", config)
        )
      end
    end
  end

  defp shared_org_tenant?(workspace) do
    Comma.Workspaces.shared_org_tenant?(
      workspace["kind"],
      workspace["salix_tenant_id"],
      workspace["org_salix_tenant_id"]
    )
  end

  # Comma ensures only Tenants it owns. CFT owns the Organization's Tenant.
  defp ensure_salix_tenant(id, attrs) do
    case Salix.Control.Tenants.get(id) do
      {:ok, _tenant} ->
        with {:ok, tenant} <- Salix.Control.Tenants.ensure_product(id, "comma") do
          ensure_salix_tenant_config(id, attrs["config"], tenant)
        end

      {:error, :not_found} ->
        attrs =
          attrs |> encode_config() |> Map.delete("tenant_id") |> Map.put("product", "comma")

        normalize_created(Salix.Control.Tenants.create_preallocated(attrs, id))

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp verify_workspace_group(group, workspace) do
    expected_owner = %{
      "surface" => "comma",
      "vm_profile_key" => "cf-standard-1",
      "product_owner_type" => "workspace",
      "product_owner_id" => workspace["id"],
      "billing_account_id" => workspace["billing_account_id"],
      "salix_tenant_id" => workspace["salix_tenant_id"],
      "salix_group_id" => workspace["default_group_id"],
      "router_agent_id" => workspace["router_agent_id"],
      "charge_policy" => "platform_paid"
    }

    actual_owner = Map.take(group["billing_owner"] || %{}, Map.keys(expected_owner))

    expected_owner =
      if is_nil(actual_owner["vm_profile_key"]),
        do: Map.delete(expected_owner, "vm_profile_key"),
        else: expected_owner

    if group["group_id"] == workspace["default_group_id"] and
         group["tenant_id"] == workspace["salix_tenant_id"] and
         group["router_agent_id"] == workspace["router_agent_id"] and
         actual_owner == expected_owner do
      :ok
    else
      {:error, :workspace_scope_conflict}
    end
  end

  defp verify_workspace_agent(agent, agent_id, tenant_id, group_id, role) do
    if agent["agent_id"] == agent_id and agent["tenant_id"] == tenant_id and
         agent["group_id"] == group_id and agent["role"] == role do
      :ok
    else
      {:error, :workspace_scope_conflict}
    end
  end

  defp encode_config(%{"config" => config} = attrs) when is_map(config),
    do: Map.put(attrs, "config", Jason.encode!(config))

  defp encode_config(attrs), do: attrs

  defp ensure_salix_tenant_config(_id, nil), do: :ok

  defp ensure_salix_tenant_config(id, config) do
    case Salix.Control.Tenants.get(id) do
      {:ok, tenant} -> ensure_salix_tenant_config(id, config, tenant)
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_salix_tenant_config(_id, nil, _tenant), do: :ok

  defp ensure_salix_tenant_config(id, config, tenant) when is_map(config) do
    current = decode_config(tenant["config"])
    merged = deep_merge(current, config)

    if merged == current do
      :ok
    else
      normalize_created(Salix.Control.Tenants.update(id, %{"config" => Jason.encode!(merged)}))
    end
  end

  defp ensure_salix_group(id, tenant_id, attrs) do
    case Salix.Control.Groups.get(id, tenant_id) do
      {:ok, _group} ->
        :ok

      {:error, :not_found} ->
        attrs = Map.delete(attrs, "group_id")
        normalize_created(Salix.Control.Groups.create_preallocated(attrs, tenant_id, id))

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_salix_group_router_if_absent(group_id, tenant_id, router_agent_id) do
    with {:ok, group} <- Salix.Control.Groups.get(group_id, tenant_id) do
      case group["router_agent_id"] do
        current when is_binary(current) and current != "" ->
          :ok

        _absent ->
          normalize_created(
            Salix.Control.Groups.update(
              group_id,
              %{"router_agent_id" => router_agent_id},
              tenant_id
            )
          )
      end
    end
  end

  defp ensure_salix_agent(id, tenant_id, attrs) do
    case SalixAgent.Control.get(id, tenant_id) do
      {:ok, agent} ->
        validate_agent_identity(agent, attrs)

      {:error, :not_found} ->
        attrs = Map.delete(attrs, "agent_id")
        normalize_created(SalixAgent.Control.create_preallocated(attrs, tenant_id, id))

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp validate_agent_identity(agent, attrs) do
    if agent["group_id"] == attrs["group_id"] and agent["role"] == attrs["role"] do
      :ok
    else
      {:error, :workspace_scope_conflict}
    end
  end

  # Legacy Cloudflare Container VMs are retired; existing workspaces with
  # `vm.provider = "cloudflare"` skip CF provider lookup and tenant VM writes.
  defp workspace_tenant_config(%{"vm" => %{"provider" => "cloudflare"}}), do: {:ok, nil}

  defp workspace_tenant_config(%{"vm" => %{"provider" => provider}}) when is_binary(provider) do
    with {:ok, providers} <- configured_vm_providers(provider) do
      {:ok,
       %{
         "vm" => %{
           "default_provider" => provider,
           "providers" => providers
         }
       }}
    end
  end

  defp workspace_tenant_config(_workspace), do: {:ok, nil}

  defp configured_vm_providers(provider) do
    configured = comma_vm_config()
    providers = normalize_map(configured["providers"] || configured[:providers] || %{})
    provider_section = providers[provider]

    if is_map(provider_section) do
      {:ok, Map.put(providers, provider, normalize_map(provider_section))}
    else
      {:error, {:bad_request, "vm provider #{provider} is not configured"}}
    end
  end

  defp comma_vm_config do
    case SystemsRuntime.get_env(:comma_core, :salix_vm, %{}) do
      cfg when is_map(cfg) -> cfg
      cfg when is_list(cfg) -> Map.new(cfg)
      _ -> %{}
    end
  end

  defp strip_vm_command_flags(vm) when is_map(vm), do: Map.delete(normalize_map(vm), "recreate")

  defp normalize_map(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      value =
        if is_map(value) do
          normalize_map(value)
        else
          value
        end

      {to_string(key), value}
    end)
  end

  defp normalize_map(_), do: %{}

  defp decode_config(nil), do: %{}
  defp decode_config(""), do: %{}
  defp decode_config(config) when is_map(config), do: config

  defp decode_config(config) when is_binary(config) do
    case Jason.decode(config) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp deep_merge(left, right) when is_map(left) and is_map(right) do
    Map.merge(left, right, fn _key, l, r -> deep_merge(l, r) end)
  end

  defp deep_merge(_left, right), do: right

  defp normalize_created({:ok, _}), do: :ok
  defp normalize_created({:error, :exists}), do: :ok
  defp normalize_created({:error, reason}), do: {:error, reason}

  # ---- Drive binding (the agents' /drive mount) ----

  # The row as stored, disabled or not: Comma decides whether to write from
  # what exists, not from what the agent mount may use right now.
  @impl true
  def drive_binding(workspace) when is_map(workspace) do
    with {:ok, group_id} <- default_group_id(workspace),
         {:ok, rec} <- Salix.Control.DriveBindings.stored(group_id) do
      case Salix.Control.DriveBindings.effective_base_url(group_id, rec) do
        {:ok, resolved} -> {:ok, Map.put(rec, "effective_base_url", resolved)}
        {:error, :not_configured} -> {:ok, Map.put(rec, "effective_base_url", "")}
        {:error, :unavailable} -> {:error, :unavailable}
      end
    end
  end

  @impl true
  def put_drive_binding(workspace, attrs) when is_map(workspace) and is_map(attrs) do
    with {:ok, group_id} <- default_group_id(workspace) do
      Salix.Control.DriveBindings.put(group_id, attrs)
    end
  end

  defp default_group_id(workspace) do
    case workspace["default_group_id"] do
      group_id when is_binary(group_id) and group_id != "" -> {:ok, group_id}
      _ -> {:error, :workspace_group_missing}
    end
  end
end
