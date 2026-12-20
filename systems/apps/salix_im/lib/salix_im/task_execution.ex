defmodule SalixIM.TaskExecution do
  @moduledoc """
  Owner-authorized IM operations for one ordinary Task command.

  The model proposes operations and fixed parameters. Canonical human source,
  Workspace ownership, Task participant and Session identity are server facts.
  Payload fields come from the operation owner; all other parameters, including
  absent optional targets, remain fixed. Existing provider checks still apply.
  """

  alias SalixIM.{
    ConversationParticipantActivity,
    ConversationSourceIdentity,
    Conversations,
    GroupDirectory,
    ProviderConnects
  }

  alias SalixIM.Provider.Manuals

  @key "task_execution"
  @limit 20

  def protected_source_ref_keys, do: [@key]

  def prepare(_scope, _ctx, %{"execution_requests" => requests}, _worker)
      when requests in [nil, []], do: {:ok, %{}}

  def prepare(scope, ctx, params, worker) do
    case params["execution_requests"] do
      nil ->
        {:ok, %{}}

      requests when is_list(requests) and length(requests) in 1..@limit ->
        origin = SalixStore.ActingPerson.origin(ctx) || %{}
        prepare_owner(scope, ctx, origin, params, requests, worker)

      _ ->
        {:error,
         "task_execution_invalid: execution_requests must contain 1 to #{@limit} operations"}
    end
  end

  defp prepare_owner(scope, ctx, origin, params, requests, worker) do
    with "router" <- scope.agent["role"],
         {:ok, group} <- GroupDirectory.get_group(scope.group_id),
         true <- group["router_agent_id"] == scope.agent_id,
         nil <- params["schedule"],
         "internal" <- origin["provider"],
         "user_chat" <- origin["conversation_kind"],
         true <- origin["agent_group_id"] == scope.group_id,
         {:ok, %{"role" => "worker"} = target} <- GroupDirectory.get_agent(worker),
         true <- target["group_id"] == scope.group_id,
         nil <- target["inspector_policy"],
         true <-
           SalixStore.ActingPerson.source_message_id(ctx) in List.wrap(
             value(ctx, :source_message_ids)
           ),
         {:ok, identity} <-
           ConversationSourceIdentity.decode(
             SalixStore.ActingPerson.source_message_id(ctx),
             origin["conversation_id"]
           ),
         true <-
           identity.message_id == origin["message_id"] and
             identity.participant_id == origin["participant_id"],
         :ok <- participant_session(scope, origin, value(ctx, :session_id)),
         {:ok, requester} <-
           requester(scope.group_id, origin["conversation_id"], origin["message_id"]),
         :ok <- authorize_owner(scope.group_id, requester),
         {:ok, requests} <- prepare_requests(scope.group_id, requests) do
      {:ok,
       %{
         @key => %{
           "requester_id" => requester,
           "worker_agent_id" => worker,
           "parent_conversation_id" => origin["conversation_id"],
           "parent_message_id" => origin["message_id"],
           "requests" => requests
         }
       }}
    else
      _ ->
        {:error,
         "task_execution_not_authorized: execution requests require a current personal Comma owner request and an ordinary one-shot Task"}
    end
  end

  @doc """
  The person whose own request created the Task this Worker turn runs: the
  author of the Router message the Task was created from. Only the Task's first
  command counts, in an ordinary one-shot Task the person asked for. A later
  command the Router sends into the Task may come from another member's request
  or from no person's, and a scheduled or Loop Task is work no person asked for
  at the time it runs.
  """
  def task_requester(ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}

    with {:ok, scope, task, _source} <- assigned_command(ctx),
         {:ok, command} <-
           Conversations.get_group_conversation_message(
             scope.group_id,
             origin["conversation_id"],
             origin["message_id"]
           ),
         1 <- command["seq"],
         true <- get_in(command, ["metadata", "task_command"]) == true,
         {:ok, nil} <- SalixIM.TaskLoop.get(scope.group_id, origin["conversation_id"]),
         refs when is_map(refs) <- task["source_refs"],
         {:ok, user_id} <-
           requester(scope.group_id, refs["parent_conversation_id"], refs["parent_message_id"]) do
      {:ok, user_id}
    else
      _ -> {:error, :requester_required}
    end
  end

  @doc """
  The encoded person (`comma_user|<id>` or `provider_user|<connect>|<subject>`)
  whose personal OAuth credentials a regular `agent_task` turn acts for, or
  `{:error, :requester_required}`.

  Unlike `task_requester/1` (which gates Station execution to the initial
  non-scheduled Worker command), personal OAuth credentials also serve
  follow-up Worker turns and Router callback turns within the same active,
  non-collaborative Task. Collaborative Tasks, Triage investigations, Meeting
  preparations, inactive Tasks, and turns with mismatched session/source
  provenance all fail closed.
  """
  def oauth_requester(ctx) do
    case oauth_requester_task(ctx) do
      {:ok, requester, _source_refs} -> {:ok, requester}
      {:error, _} = err -> err
    end
  end

  @doc """
  Same validation as `oauth_requester/1`, also returning the Task's sealed
  `source_refs` map so callers can inspect `origin_chat` for 1:1 DM checks.
  """
  def oauth_requester_context(ctx), do: oauth_requester_task(ctx)

  defp oauth_requester_task(ctx) when is_map(ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}
    source_id = SalixStore.ActingPerson.source_message_id(ctx)

    with false <- SalixStore.ActingPerson.unnamed?(ctx),
         {:ok, scope} <- GroupDirectory.scope_for_agent(value(ctx, :agent_id)),
         "internal" <- origin["provider"],
         "agent_task" <- origin["conversation_kind"],
         true <- origin["agent_group_id"] == scope.group_id,
         true <- source_id in List.wrap(value(ctx, :source_message_ids)),
         {:ok, identity} <-
           ConversationSourceIdentity.decode(source_id, origin["conversation_id"]),
         true <-
           identity.message_id == origin["message_id"] and
             identity.participant_id == origin["participant_id"],
         {:ok, group} <- GroupDirectory.get_group(scope.group_id),
         false <- group["purpose"] == "collaboration",
         {:ok, task} <-
           Conversations.get_group_conversation_record(scope.group_id, origin["conversation_id"]),
         "agent_task" <- task["kind"],
         "active" <- task["status"],
         false <- collaborative_task?(task),
         true <- ordinary_task_refs?(task["source_refs"]),
         true <- authorized_task_oauth_actor?(scope, group, task),
         :ok <- participant_session(scope, origin, value(ctx, :session_id)),
         {:ok, participant} <-
           Conversations.get_group_conversation_participant(
             scope.group_id,
             origin["conversation_id"],
             origin["participant_id"]
           ),
         "active" <- participant["state"],
         requester when is_binary(requester) and requester != "" <-
           get_in(task, ["source_refs", "ifc_requester"]),
         true <- person_requester?(requester) do
      source_refs = if is_map(task["source_refs"]), do: task["source_refs"], else: %{}
      {:ok, requester, source_refs}
    else
      _ -> {:error, :requester_required}
    end
  end

  defp oauth_requester_task(_ctx), do: {:error, :requester_required}

  defp collaborative_task?(%{"metadata" => %{"collaboration" => %{} = collab}})
       when map_size(collab) > 0,
       do: true

  defp collaborative_task?(_task), do: false

  defp ordinary_task_refs?(%{} = refs) do
    is_nil(refs["triage_investigation"]) and is_nil(refs["meeting_preparation"])
  end

  defp ordinary_task_refs?(_), do: false

  defp authorized_task_oauth_actor?(
         %{agent: %{"role" => "worker"}, agent_id: agent_id},
         _group,
         task
       ),
       do: task["task_worker_agent_id"] == agent_id

  defp authorized_task_oauth_actor?(
         %{agent: %{"role" => "router"}, agent_id: agent_id},
         group,
         _task
       ),
       do: group["router_agent_id"] == agent_id

  defp authorized_task_oauth_actor?(_scope, _group, _task), do: false

  defp person_requester?(requester) do
    case SalixAgent.Principal.decode(requester) do
      {:ok, {:comma_user, _}} -> true
      {:ok, {:provider_user, _, _}} -> true
      _ -> false
    end
  end

  # The consumed Message that started this Worker turn, when the assignment
  # itself sent it: a command from the Router that created the Task.
  defp assigned_command(ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}
    source_id = SalixStore.ActingPerson.source_message_id(ctx)

    with {:ok, scope} <- GroupDirectory.scope_for_agent(value(ctx, :agent_id)),
         "worker" <- scope.agent["role"],
         "internal" <- origin["provider"],
         "agent_task" <- origin["conversation_kind"],
         true <- origin["agent_group_id"] == scope.group_id,
         true <- source_id in List.wrap(value(ctx, :source_message_ids)),
         {:ok, identity} <-
           ConversationSourceIdentity.decode(source_id, origin["conversation_id"]),
         true <-
           identity.message_id == origin["message_id"] and
             identity.participant_id == origin["participant_id"],
         {:ok, task} <-
           Conversations.get_group_conversation_record(scope.group_id, origin["conversation_id"]),
         "agent_task" <- task["kind"],
         "active" <- task["status"],
         true <- ordinary_schedule?(task["schedule"]),
         true <- task["task_worker_agent_id"] == scope.agent_id,
         :ok <- participant_session(scope, origin, value(ctx, :session_id)),
         {:ok, participant} <-
           Conversations.get_group_conversation_participant(
             scope.group_id,
             origin["conversation_id"],
             origin["participant_id"]
           ),
         "active" <- participant["state"],
         {:ok, command} <-
           Conversations.get_group_conversation_message(
             scope.group_id,
             origin["conversation_id"],
             origin["message_id"]
           ),
         true <- delegated?(command, task) do
      {:ok, scope, task, source_id}
    else
      _ -> :none
    end
  end

  defp delegated?(%{"actor_type" => "agent", "agent_id" => agent}, task),
    do: is_binary(agent) and agent != "" and agent == task["created_by_agent_id"]

  defp delegated?(_command, _task), do: false

  def requests(scope, ctx) do
    {entries, _unknown} = requests_with_status(scope, ctx)
    Enum.map(entries, fn {request, _connect} -> request end)
  end

  @doc false
  def requests_with_status(scope, ctx) do
    case resolve(scope, ctx) do
      {:ok, grant} ->
        {entries, unknown} =
          Enum.reduce(grant["requests"], {[], []}, fn request, {acc, unknown} ->
            case check_installation_with_status(scope.group_id, request) do
              {:ok, connect} ->
                {[{request, connect} | acc], unknown}

              :mismatch ->
                {acc, unknown}

              {:error, _reason} ->
                provider = request["provider"]

                unknown =
                  if is_binary(provider) and provider != "",
                    do: [provider | unknown],
                    else: unknown

                {acc, unknown}
            end
          end)

        {Enum.reverse(entries), unknown |> Enum.uniq() |> Enum.sort()}

      _ ->
        {[], []}
    end
  end

  def active?(scope, ctx), do: match?({:ok, _}, resolve(scope, ctx))

  defp check_installation_with_status(group_id, request) do
    expected = request["installation"]

    case ProviderConnects.get_delegatable_connect_by_id_with_status(
           group_id,
           request["connect_id"],
           request["provider"]
         ) do
      {:ok, connect} ->
        case installation(connect) do
          {:ok, ^expected} -> {:ok, connect}
          _ -> :mismatch
        end

      {:error, :not_found} ->
        :mismatch

      {:error, reason} ->
        {:error, reason}
    end
  end

  def authorize(scope, ctx, provider, api, connect_id, params) do
    with {:ok, grant} <- resolve(scope, ctx),
         {:ok, payload_keys, _definition} <- operation(provider, api),
         request when is_map(request) <-
           Enum.find(grant["requests"], fn request ->
             request["provider"] == provider and request["api"] == api and
               request["connect_id"] == connect_id and
               Map.drop(params, payload_keys) == request["params"]
           end),
         {:ok, connect} <-
           ProviderConnects.get_delegatable_connect_by_id(scope.group_id, connect_id, provider),
         {:ok, installation} <- installation(connect),
         true <- installation == request["installation"] do
      {:ok, connect}
    else
      _ ->
        {:error,
         "task_execution_not_authorized: this Task command does not permit that operation, connection, or target"}
    end
  end

  defp resolve(scope, ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}
    group_id = scope.group_id

    with "worker" <- scope.agent["role"],
         "internal" <- origin["provider"],
         "agent_task" <- origin["conversation_kind"],
         true <- origin["agent_group_id"] == group_id,
         true <-
           SalixStore.ActingPerson.source_message_id(ctx) in List.wrap(
             value(ctx, :source_message_ids)
           ),
         {:ok, identity} <-
           ConversationSourceIdentity.decode(
             SalixStore.ActingPerson.source_message_id(ctx),
             origin["conversation_id"]
           ),
         true <-
           identity.message_id == origin["message_id"] and
             identity.participant_id == origin["participant_id"],
         {:ok, task} <-
           Conversations.get_group_conversation_record(group_id, origin["conversation_id"]),
         "agent_task" <- task["kind"],
         "active" <- task["status"],
         true <- ordinary_schedule?(task["schedule"]),
         grant when is_map(grant) <- get_in(task, ["source_refs", @key]),
         true <- grant["worker_agent_id"] == scope.agent_id,
         :ok <- participant_session(scope, origin, value(ctx, :session_id)),
         {:ok, command} <-
           Conversations.get_group_conversation_message(
             group_id,
             origin["conversation_id"],
             origin["message_id"]
           ),
         1 <- command["seq"],
         true <- get_in(command, ["metadata", "task_command"]) == true,
         {:ok, requester} <-
           requester(group_id, grant["parent_conversation_id"], grant["parent_message_id"]),
         true <- requester == grant["requester_id"],
         :ok <- authorize_owner(group_id, requester),
         requests when is_list(requests) and length(requests) in 1..@limit <- grant["requests"] do
      {:ok, Map.put(grant, "requests", Enum.map(requests, &current_request/1))}
    else
      _ -> {:error, :task_execution_not_authorized}
    end
  end

  # Read-time compatibility for already authorized, immutable pre-split grants.
  # Only the operation spelling changes; the installation and exact destination
  # stay pinned. New create commands must use the current operation catalog.
  defp current_request(
         %{"provider" => "slack", "api" => "slack.post_message", "params" => params} = request
       )
       when is_map(params) do
    case params["thread_ts"] do
      empty when empty in [nil, ""] ->
        request
        |> Map.put("api", "slack.post_channel_message")
        |> Map.put("params", Map.delete(params, "thread_ts"))

      thread when is_binary(thread) and thread != "" ->
        Map.put(request, "api", "slack.reply_message")

      _ ->
        request
    end
  end

  defp current_request(request), do: request

  defp ordinary_schedule?(nil), do: true

  defp ordinary_schedule?(%{"schedule_id" => nil, "command" => command} = schedule),
    do: is_binary(command) and map_size(schedule) == 2

  defp ordinary_schedule?(_), do: false

  defp participant_session(scope, origin, session_id) do
    with true <- is_binary(session_id) and session_id != "",
         {:ok, participant} <-
           Conversations.get_group_conversation_participant(
             scope.group_id,
             origin["conversation_id"],
             origin["participant_id"]
           ),
         true <-
           is_nil(SalixIM.TaskSessionSlots.normalize_target_key(participant["target_key"])),
         {agent_id, ^session_id} <- ConversationParticipantActivity.session_ref(participant),
         true <- agent_id == scope.agent_id do
      :ok
    else
      _ -> {:error, :task_execution_participant_invalid}
    end
  end

  defp requester(group_id, conversation_id, message_id) do
    with {:ok, group} <- GroupDirectory.get_group(group_id),
         {:ok, ^conversation_id} <- SalixIM.ConversationIds.group_router(group),
         {:ok, %{"kind" => "user_chat"}} <-
           Conversations.get_group_conversation_record(group_id, conversation_id),
         {:ok, %{"actor_type" => "user", "user_id" => user_id} = message} <-
           Conversations.get_group_conversation_message(group_id, conversation_id, message_id),
         true <- is_binary(user_id) and user_id not in ["", "current"],
         {:ok, participant} <-
           Conversations.get_group_conversation_participant(
             group_id,
             conversation_id,
             message["participant_id"]
           ),
         "active" <- participant["state"],
         true <- participant["actor_type"] == "user" and participant["user_id"] == "current" do
      {:ok, user_id}
    else
      _ -> {:error, :task_execution_source_invalid}
    end
  end

  defp authorize_owner(group_id, user_id) do
    case SystemsRuntime.get_env(:salix_im, :task_execution_owner_mod) do
      nil -> {:error, :task_execution_owner_unavailable}
      mod -> mod.authorize_owner(group_id, user_id)
    end
  end

  defp prepare_requests(group_id, requests) do
    Enum.reduce_while(requests, {:ok, []}, fn request, {:ok, acc} ->
      case prepare_request(group_id, request) do
        {:ok, normalized} -> {:cont, {:ok, acc ++ [normalized]}}
        error -> {:halt, error}
      end
    end)
  end

  defp prepare_request(group_id, request) do
    with %{"api" => api, "connect_id" => connect_id, "params" => params} <- request,
         true <- Enum.sort(Map.keys(request)) == ~w(api connect_id params),
         true <- is_binary(api) and is_binary(connect_id),
         [provider, _operation] <- String.split(api, ".", parts: 2),
         {:ok, payload_keys, definition} <- operation(provider, api),
         true <- is_map(params) and Enum.all?(Map.keys(params), &is_binary/1),
         true <-
           Enum.all?(
             definition["required_params"] -- payload_keys,
             &(params[&1] not in [nil, ""])
           ),
         true <- Enum.all?(Map.keys(params), &Map.has_key?(definition["parameters"], &1)),
         {:ok, connect} <-
           ProviderConnects.get_delegatable_connect_by_id(group_id, connect_id, provider),
         {:ok, installation} <- installation(connect),
         true <-
           connect["managed_by"] != "comma_product" or
             params["chat_id"] == connect["managed_peer_id"] do
      {:ok,
       %{
         "provider" => provider,
         "api" => api,
         "connect_id" => connect_id,
         "installation" => installation,
         "params" => Map.drop(params, payload_keys)
       }}
    else
      _ -> {:error, :task_execution_operation_invalid}
    end
  end

  # Bind an existing installation, not a reusable record locator. These are
  # provider-owned account facts, never token material or model assertions.
  defp installation(connect) do
    required =
      case connect["provider"] do
        "slack" -> ~w(connect_generation workspace_id)
        "telegram" -> ~w(bot_user_id)
        "feishu" -> ~w(app_id tenant_key)
        _ -> []
      end

    if required != [] and Enum.all?(required, &(connect[&1] not in [nil, ""])),
      do:
        {:ok, Map.take(connect, required ++ ~w(provider connect_id managed_by managed_peer_id))},
      else: {:error, :task_execution_installation_unknown}
  end

  defp operation(provider, api) do
    with {:ok, manual} <- Manuals.manual(provider),
         definition when is_map(definition) <- Enum.find(manual["apis"], &(&1["name"] == api)),
         payload when is_list(payload) <- definition["task_payload_params"] do
      {:ok, payload, definition}
    else
      _ -> {:error, :task_execution_operation_unsupported}
    end
  end

  defp value(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
end
