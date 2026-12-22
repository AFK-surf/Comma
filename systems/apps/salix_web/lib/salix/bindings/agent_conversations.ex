defmodule Salix.Bindings.AgentConversations do
  @moduledoc false

  @behaviour SalixIM.Ports.TaskCreate
  @behaviour SalixIM.Ports.TaskSchedule
  @behaviour SalixAgent.MemoryConsultationSource

  @conversation_search_limit 100

  @impl SalixAgent.MemoryConsultationSource
  def search_worker_sessions(group_id, keywords, [], limit) do
    with {:ok, hits} <-
           SalixIM.Conversations.search_group_conversations_by_keywords(
             group_id,
             keywords,
             limit: @conversation_search_limit
           ) do
      targets =
        hits
        |> Enum.filter(&(&1["conversation_kind"] == "agent_task"))
        |> Enum.sort_by(&(&1["created_at"] || 0), :desc)
        |> Enum.flat_map(&worker_targets_for_hit(group_id, &1))

      {:ok, target_page(targets, length(hits) >= @conversation_search_limit, limit)}
    end
  end

  def search_worker_sessions(group_id, _keywords, conversation_refs, limit) do
    targets =
      conversation_refs
      |> Enum.take(limit)
      |> Enum.flat_map(&worker_targets_for_ref(group_id, &1))

    {:ok, target_page(targets, length(conversation_refs) > limit, limit)}
  end

  @impl SalixAgent.MemoryConsultationSource
  def consult_worker_session(group_id, target, question, request_id, opts) do
    conversation_id = get_in(target, [:conversation_ref, "conversation_id"])
    participant_id = target[:participant_id]

    with {:ok, resolved} <-
           SalixIM.ConversationServer.resolve_worker_memory_target(
             group_id,
             conversation_id,
             participant_id
           ),
         :ok <- same_target(resolved, target),
         {:ok, agent} <- SalixAgent.Control.get_record(resolved["agent_id"]),
         :ok <- eligible_worker(agent, group_id),
         {:ok, result} <-
           SalixIM.Ports.AgentDelivery.consult_memory(
             resolved["agent_id"],
             resolved["session_id"],
             question,
             request_id,
             opts
           ),
         {:ok, current} <-
           SalixIM.ConversationServer.resolve_worker_memory_target(
             group_id,
             conversation_id,
             participant_id
           ),
         :ok <- same_target(current, target),
         {:ok, current_agent} <- SalixAgent.Control.get_record(current["agent_id"]),
         :ok <- eligible_worker(current_agent, group_id) do
      {:ok, result}
    end
  end

  @impl SalixIM.Ports.TaskCreate
  def create_task_conversation(
        group_id,
        delegator_agent_id,
        target_agent_id,
        attrs
      ) do
    SalixCluster.TaskSchedules.create_task_conversation(
      group_id,
      delegator_agent_id,
      target_agent_id,
      attrs
    )
  end

  @impl SalixIM.Ports.TaskCreate
  def select_model(context, policy, content) do
    ctx =
      Map.new(
        [:tenant_id, :group_id, :agent_id, :session_id, :billing_context],
        &{&1, context[Atom.to_string(&1)]}
      )

    with {:ok, answer} <- routing_decision(policy, content, ctx),
         {:ok, configured, routing} <- SalixIM.TaskModelSelection.candidate(policy, answer),
         {:ok, candidate, learning} <-
           Salix.TaskRoutingLearning.choose(
             context,
             policy,
             routing,
             configured,
             context["conversation_id"] || content
           ),
         {:ok, model} <-
           selected_model(
             context["routing_scope"],
             Map.put(ctx, :runs_on, nil),
             candidate
             |> Map.take(~w(kind model tier reasoning_effort allow_paid profile_id))
             |> Map.put_new("kind", "catalog")
             |> then(fn choice ->
               if policy["profile_id"],
                 do: Map.put(choice, "profile_id", policy["profile_id"]),
                 else: choice
             end)
           ) do
      {:ok, model,
       Map.merge(
         %{
           "routing_scope" => context["routing_scope"] || "group",
           "policy_mode" => policy["mode"],
           "decision_source" =>
             if(policy["mode"] == "routes" and length(policy["entries"]) == 1,
               do: "direct",
               else: "jev"
             ),
           "selected_model" => model
         },
         Map.merge(Map.merge(routing, Map.take(answer, ["usage"])), learning)
       )}
    else
      {:error, reason} -> selection_error(reason)
      _ -> selection_error(:invalid_response)
    end
  end

  @impl SalixIM.Ports.TaskCreate
  def platform_routing, do: SalixAgent.PlatformModels.routing()

  # Under a restricted hosted model allowance the platform route table keeps
  # only the models the allowance allows. One model or none left is no
  # choice: the Task runs the built-in model, which the allowance governs
  # to its default model (`SalixAgent.HostedModelPolicy.govern/3`). An
  # allowance that cannot be read routes nothing.
  @impl SalixIM.Ports.TaskCreate
  def govern_platform_routing(group, %{"entries" => entries} = policy) when is_list(entries) do
    case SalixAgent.HostedModelPolicy.for_group(routing_group(group)) do
      {:ok, hosted} ->
        if SalixAgent.HostedModelPolicy.restricted?(hosted) do
          case Enum.filter(
                 entries,
                 &SalixAgent.HostedModelPolicy.allows_choice?(hosted, &1["model"])
               ) do
            [_, _ | _] = allowed -> %{policy | "entries" => allowed}
            _one_or_none -> nil
          end
        else
          policy
        end

      {:error, _reason} ->
        nil
    end
  end

  def govern_platform_routing(_group, _policy), do: nil

  defp routing_group(%{"billing_owner" => _} = group), do: group

  defp routing_group(%{"group_id" => group_id, "tenant_id" => tenant_id})
       when is_binary(group_id) and is_binary(tenant_id) do
    case Salix.Control.Groups.get(group_id, tenant_id) do
      {:ok, group} -> group
      _unread -> nil
    end
  end

  defp routing_group(_group), do: nil

  @impl SalixIM.Ports.TaskCreate
  def release_quick_cua(agent_id, session_id) do
    SalixAgent.Placement.run_on_owner(
      agent_id,
      {SalixAgent.InternalSessionActor, :release_quick_cua, [agent_id, session_id]},
      1_000
    )

    :ok
  catch
    _, _ -> :ok
  end

  @impl SalixIM.Ports.TaskCreate
  def task_status_changed(conversation),
    do: Salix.TaskRoutingLearning.task_status_changed(conversation)

  # The platform route table's models are the operator's, not a member's
  # choice: `SalixAgent.PlatformModels.put_routing/2` checked them. Every other
  # choice is checked as a member's.
  defp selected_model("platform", scope, choice) do
    if SalixAgent.PlatformModels.routed_model?(choice),
      do: {:ok, choice},
      else: session_model(scope, choice)
  end

  defp selected_model(_scope_name, scope, choice), do: session_model(scope, choice)

  # A single route has no classification ambiguity and needs no model call.
  defp routing_decision(%{"mode" => "routes", "entries" => [_]}, _content, _ctx),
    do: {:ok, %{"answers" => %{"route" => %{"choice" => "r0"}}}}

  defp routing_decision(policy, content, ctx),
    do:
      SalixAgent.Decide.task_model_selection_call(
        SalixIM.TaskModelSelection.request(policy, content),
        ctx
      )

  @selection_recovery %{
    "input_too_large" =>
      "Task content and routing questions exceed 64 KiB. Shorten the content or descriptions, supply an authorized model, or disable routing.",
    "routing_learning_unavailable" =>
      "Restore the routing evidence store or disable routing before retrying.",
    "timeout" => "Retry the Task when the decision service responds.",
    "rate_limited" => "Retry the Task after the decision rate limit clears.",
    "not_configured" => "Configure the decision provider or disable routing.",
    "invalid_request" => "Check the routing question configuration.",
    "billing_unavailable" => "Check the decision billing account before retrying."
  }

  @billing_reasons ["insufficient_credits", "account_inactive", "missing_account"]
  @exhaustion_scopes ["team_pool_exhausted", "team_member_cap", "org_spend_cap_exceeded"]

  defp selection_error({:billing_unavailable, reason}) when reason in @billing_reasons,
    do: billing_selection_error(reason)

  defp selection_error({:billing_unavailable, reason, scope})
       when reason in @billing_reasons and scope in @exhaustion_scopes,
       do: billing_selection_error("#{reason}, #{scope}")

  defp selection_error({:billing_unavailable, reason, _scope}) when reason in @billing_reasons,
    do: billing_selection_error(reason)

  defp selection_error(reason) do
    code = if is_atom(reason), do: Atom.to_string(reason), else: reason

    retryable =
      ~w(invalid_response unavailable provider_error context_unavailable result_too_large)

    code =
      if Map.has_key?(@selection_recovery, code) or code in retryable,
        do: code,
        else: "model_unavailable"

    recovery =
      Map.get(
        @selection_recovery,
        code,
        "Retry the Task. Check the decision provider and the Group's model, reasoning effort and Profile access if it still fails."
      )

    {:error,
     {:task_model_selection_failed,
      "#{code}: #{recovery} The Task was not created. No default model was substituted."}}
  end

  defp billing_selection_error(detail) do
    {:error,
     {:task_model_selection_failed,
      "billing_unavailable (#{detail}): #{@selection_recovery["billing_unavailable"]} The Task was not created. No default model was substituted."}}
  end

  @doc """
  Structured classification of a `selection_error/1` message for HTTP
  endpoints. A billing refusal carries its exhaustion scope when the decision
  named one.
  """
  @spec classify_selection_error(term()) ::
          {:billing_unavailable, String.t()}
          | {:billing_unavailable, String.t(), String.t()}
          | :rate_limited
          | {:bad_request, String.t()}
          | :unavailable
  def classify_selection_error(message) when is_binary(message) do
    billing_prefix =
      ~r/\Abilling_unavailable \((insufficient_credits|account_inactive|missing_account)(?:, (team_pool_exhausted|team_member_cap|org_spend_cap_exceeded))?\):/

    case Regex.run(billing_prefix, message, capture: :all_but_first) do
      [reason, scope] when scope != "" -> {:billing_unavailable, reason, scope}
      [reason | _] -> {:billing_unavailable, reason}
      nil -> classify_other_selection_error(message)
    end
  end

  def classify_selection_error(_message), do: :unavailable

  defp classify_other_selection_error(message) do
    cond do
      String.starts_with?(message, "billing_unavailable:") ->
        {:billing_unavailable, "billing_unavailable"}

      String.starts_with?(message, "rate_limited:") ->
        :rate_limited

      String.starts_with?(message, "input_too_large:") ->
        {:bad_request, "input_too_large"}

      String.starts_with?(message, "invalid_request:") ->
        {:bad_request, "invalid_request"}

      true ->
        :unavailable
    end
  end

  @impl SalixIM.Ports.TaskCreate
  def task_worker(scope),
    do:
      SalixAgent.AgentManagement.Ports.task_worker(%{
        tenant_id: scope.tenant_id,
        group_id: scope.group_id
      })

  @impl SalixIM.Ports.TaskCreate
  def default_task_model(scope),
    do:
      SalixAgent.AgentManagement.Ports.default_task_model(%{
        tenant_id: scope.tenant_id,
        group_id: scope.group_id
      })

  @impl SalixIM.Ports.TaskCreate
  def voice_cua_task_model(scope),
    do:
      {:ok,
       SalixAgent.VoiceCuaModel.resolve_choice(
         %{tenant_id: scope.tenant_id, group_id: scope.group_id},
         "worker"
       )}

  @impl SalixIM.Ports.TaskCreate
  # A runtime without a model id, on a station: the station's default model of
  # that runtime, which it must run (a sandbox Task's switch and
  # `SalixIM.TaskPlacement`, for a person's computer or a new sandbox, ask
  # this).
  def session_model(
        %{runs_on: %{"device_id" => _}} = scope,
        %{"kind" => "runtime", "provider" => _} = choice
      )
      when not is_map_key(choice, "model") do
    with :ok <- station_runs(scope, choice), do: {:ok, choice}
  end

  def session_model(
        %{runs_on: %{"kind" => "sandbox"}} = scope,
        %{"kind" => "runtime", "provider" => _} = choice
      )
      when not is_map_key(choice, "model") do
    with :ok <- station_runs(scope, choice), do: {:ok, choice}
  end

  def session_model(scope, choice) do
    with :ok <- station_runs(scope, choice) do
      SalixAgent.AgentManagement.Ports.session_model(
        %{
          tenant_id: scope.tenant_id,
          group_id: scope.group_id,
          runs_on: scope[:runs_on],
          account_id: sandbox_account_id(scope)
        },
        choice
      )
    end
  end

  defp sandbox_account_id(%{runs_on: %{"kind" => "sandbox"}} = scope), do: scope[:account_id]
  defp sandbox_account_id(_scope), do: nil

  # A Task that runs on a station takes a model the station's profiles have
  # enabled, as the station last said (`task_models`), or a runtime it has
  # enabled any model for. One that has said nothing runs no model a Task can
  # name. A Comma station lists a runtime with no model under an account
  # source of none; a still.fail station lists a runtime whose profiles name
  # no model, which runs that runtime's default (`SalixWeb.TaskStations`).
  #
  # A sandbox not made yet has no station to ask. Its station will run the
  # runtimes of the profiles Salix lends it (`SalixAgent.Sandboxes.runtimes/2`), and
  # refuses a Task of any other runtime when it is invited, after the sandbox
  # started. A Task that selected one account (`account_id`) is lent only
  # that one. Accounts that cannot be read now refuse nothing: the station
  # decides then, as before.
  defp station_runs(
         %{runs_on: %{"kind" => "sandbox"} = place} = scope,
         %{"kind" => "runtime", "provider" => provider}
       )
       when not is_map_key(place, "device_id") do
    case SalixAgent.Sandboxes.runtimes(scope.tenant_id, scope[:account_id],
           billing_account_id: group_billing_account(scope)
         ) do
      {:ok, runtimes} ->
        if provider in runtimes, do: :ok, else: {:error, {:not_in_sandbox, runtimes}}

      {:error, _unread} ->
        :ok
    end
  end

  defp station_runs(
         %{runs_on: %{"device_id" => device_id}} = scope,
         %{"kind" => "runtime", "provider" => provider} = choice
       ) do
    {models, stillfail?} = station_models(scope, device_id)

    cond do
      not is_map(models) ->
        {:error, not_on_station(%{}, stillfail?)}

      is_map_key(choice, "model") and choice["model"] in List.wrap(models[provider]) ->
        :ok

      not is_map_key(choice, "model") and
          SalixWeb.TaskStations.runs_runtime?(models, provider, stillfail?) ->
        :ok

      true ->
        {:error,
         not_on_station(
           Map.take(models, ~w(claude codex agy grok devin hermes kiro dsh pi cursor copilot)),
           stillfail?
         )}
    end
  end

  defp station_runs(_scope, _choice), do: :ok

  # The Group's billing account, whose hosted model allowance decides whether
  # Salix lends the sandbox the platform's runtime (`SalixAgent.Sandboxes.runtimes/3`).
  defp group_billing_account(scope) do
    case Salix.Control.Groups.get(scope.group_id, scope.tenant_id) do
      {:ok, group} -> SalixAgent.HostedModelPolicy.group_account(group)
      {:error, :not_found} -> nil
      _unread -> :unread
    end
  end

  defp not_on_station(models, true), do: {:not_on_stillfail, models}
  defp not_on_station(models, false), do: {:not_on_station, models}

  defp station_models(scope, device_id) do
    device_group =
      SalixEnv.StillfailDevices.owner_group(scope.tenant_id, scope.group_id, device_id)

    case SalixEnv.Registry.get_device(scope.tenant_id, device_group, device_id) do
      {:ok, device} ->
        {get_in(device, ["meta", "capabilities", "task_models"]),
         get_in(device, ["meta", "device_kind"]) == "stillfail"}

      _ ->
        {nil, false}
    end
  end

  # A desktop station must be connected now, and take Tasks as stations ask
  # each other (`tasks` 2, systems/station/docs/tasks.md): nothing wakes a
  # person's computer. The Group's Cloud VM need not be running: a Task runs
  # there when the Group has one (`SalixAgent.CloudVM.allowed?/1`), and one made while the VM
  # sleeps, wakes, or was never made is kept for it and given to it once
  # Salix has it up (`SalixWeb.StationTasks`). A Loop Task never asks: it runs
  # inside Salix.
  #
  @impl SalixIM.Ports.TaskCreate
  def runs_on(scope, request), do: resolve_runs_on(scope, request)

  @impl SalixIM.Ports.TaskCreate
  def personal_computers(scope), do: SalixWeb.TaskStations.personal_computers(scope)

  @impl SalixIM.Ports.TaskCreate
  def external_choice_messages(scope, origin, limit) do
    with key when not is_nil(key) <- SalixIM.ComputerChoice.external_thread_key(origin),
         provider <- origin["provider"],
         {:ok, agent_id, session_id} <- router_session_for_choice(scope) do
      SalixAgent.InternalSessionStore.recent_messages(
        agent_id,
        session_id,
        limit,
        &external_choice_entry(&1, provider, key)
      )
    else
      _ -> {:ok, []}
    end
  end

  defp router_session_for_choice(scope) do
    agent_id = get_in(scope, [:agent, "agent_id"]) || scope[:agent_id]

    session_id =
      scope[:computer_choice_session_id] ||
        case scope[:agent] do
          %{} = agent ->
            case SalixStore.RuntimeIds.persisted_router_session_id(agent) do
              {:ok, id} -> id
              _ -> nil
            end

          _ ->
            nil
        end

    if is_binary(agent_id) and agent_id != "" and is_binary(session_id) and session_id != "",
      do: {:ok, agent_id, session_id},
      else: :error
  end

  defp external_choice_entry(message, provider, key) when is_map(message) do
    case choice_field(message, :role) do
      "user" ->
        message
        |> user_choice_origins()
        |> Enum.reverse()
        |> Enum.flat_map(&external_user_choice_entry(&1, key))

      "assistant" ->
        case external_reply_text(message, provider, key) do
          "" ->
            []

          text ->
            [
              %{
                "actor_type" => "agent",
                "external_reply" => true,
                "content" => [%{"type" => "text", "text" => text}]
              }
            ]
        end

      _ ->
        []
    end
  end

  defp external_choice_entry(_message, _provider, _key), do: []

  defp user_choice_origins(message) do
    case choice_field(message, :trusted_origins) do
      list when is_list(list) and list != [] ->
        Enum.filter(list, &is_map/1)

      _ ->
        case choice_field(message, :trusted_origin) do
          %{} = origin -> [origin]
          _ -> []
        end
    end
  end

  defp external_user_choice_entry(origin, key) do
    with true <- choice_field(origin, :source_actor_type) == "provider_user",
         true <-
           SalixIM.ComputerChoice.external_thread_key(stringify_choice_origin(origin)) == key,
         text when is_binary(text) and text != "" <- choice_field(origin, :source_text) do
      [
        %{
          "actor_type" => "user",
          "message_id" => choice_field(origin, :source_message_id),
          "content" => [%{"type" => "text", "text" => text}]
        }
      ]
    else
      _ -> []
    end
  end

  defp stringify_choice_origin(origin) when is_map(origin) do
    Map.new(origin, fn
      {k, v} when is_map(v) -> {to_string(k), stringify_choice_origin(v)}
      {k, v} -> {to_string(k), v}
    end)
  end

  defp external_reply_text(message, provider, key) do
    prefix = "im_api.#{provider}."

    message
    |> choice_field(:tool_calls)
    |> List.wrap()
    |> Enum.flat_map(fn call ->
      {tool_name, params} = unwrap_reply_tool_call(call)

      if String.starts_with?(tool_name, prefix) and reply_matches_key?(provider, params, key),
        do: extract_reply_args_text(params),
        else: []
    end)
    |> Enum.join("\n")
    |> String.trim()
  end

  defp unwrap_reply_tool_call(call) do
    name = to_string(choice_field(call, :name) || "")
    args = decode_choice_args(choice_field(call, :arguments) || choice_field(call, :args))

    case name do
      "call" ->
        {to_string(choice_field(args, :tool) || ""),
         decode_choice_args(choice_field(args, :params))}

      "end_turn" ->
        reply = decode_choice_args(choice_field(args, :reply))

        {to_string(choice_field(reply, :tool) || ""),
         decode_choice_args(choice_field(reply, :params))}

      _other ->
        {name, args}
    end
  end

  defp decode_choice_args(args) when is_map(args), do: args

  defp decode_choice_args(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp decode_choice_args(_args), do: %{}

  defp reply_matches_key?("slack", params, {"slack", _connect, {channel, thread}}) do
    param_channel = choice_field(params, :channel) || choice_field(params, :channel_id)
    param_thread = choice_field(params, :thread_ts)

    (is_nil(param_channel) or param_channel == channel) and
      (is_nil(thread) or is_nil(param_thread) or param_thread == thread)
  end

  defp reply_matches_key?(_provider, params, {_p, _connect, {room, _thread}}) do
    param_room =
      choice_field(params, :chat_id) || choice_field(params, :channel) ||
        choice_field(params, :conversation_id)

    is_nil(room) or is_nil(param_room) or param_room == room
  end

  defp reply_matches_key?(_provider, _params, _key), do: true

  defp extract_reply_args_text(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, decoded} when is_map(decoded) -> extract_reply_args_text(decoded)
      _ -> []
    end
  end

  defp extract_reply_args_text(args) when is_map(args) do
    text =
      choice_field(args, :text) || choice_field(args, :content) || choice_field(args, :message) ||
        choice_field(args, :body)

    question = choice_field(args, :question)

    question_parts =
      if is_map(question) do
        prompt = choice_field(question, :prompt)

        labels =
          question
          |> choice_field(:choices)
          |> List.wrap()
          |> Enum.map(&choice_field(&1, :label))

        [prompt | labels]
      else
        []
      end

    [text | question_parts]
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
  end

  defp extract_reply_args_text(_args), do: []

  defp choice_field(map, key) when is_map(map),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp choice_field(_map, _key), do: nil

  @doc "A sandbox for the Task, as automatic placement chooses it (`SalixWeb.TaskStations`)."
  def sandbox_place(scope), do: resolve_runs_on(scope, %{"kind" => "sandbox"})

  # Where the Group's Cloud VM is retired (`SalixAgent.Sandboxes.cloud_vm_retired?/1`),
  # a sandbox takes it. Elsewhere the Group's Cloud VM
  # decides; a binding only makes the Cloud VM the Worker's default Task
  # location.
  defp resolve_runs_on(scope, %{"kind" => "cloud_vm"} = request) when map_size(request) == 1 do
    case SalixAgent.Sandboxes.cloud_vm_retired_status(scope.group_id) do
      {:ok, true} -> {:error, :cloud_vm_retired}
      {:ok, false} -> cloud_vm_place(scope)
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  defp resolve_runs_on(scope, %{"kind" => "automatic", "model" => model}),
    do: SalixWeb.TaskStations.resolve(scope, model)

  # A Monoid (`stillfail`) workspace's station may take the Task on one of the
  # workspace's stations (`station`, the id the workspace gave it). Its relay
  # station decides whether that station takes it (`task.invite`'s
  # `start.station`): the workspace's list may have changed since it said it.
  defp resolve_runs_on(scope, %{"kind" => "station", "device_id" => device_id} = request)
       when map_size(request) in [2, 3] and is_binary(device_id) and device_id != "" do
    with {:ok, station} <- requested_station(request) do
      cond do
        device_id != SalixStore.RuntimeIds.cloud_vm_device_id(scope.group_id) ->
          case authorize_station_device(scope, device_id, station) do
            {:ok, place} ->
              {:ok, place}

            {:error, :device_not_found} when is_nil(station) ->
              resolve_station_by_station_id(scope, device_id)

            {:error, _} = error ->
              error
          end

        is_nil(station) ->
          group_vm_station(scope, device_id)

        true ->
          {:error, :invalid_runs_on}
      end
    end
  end

  # A sandbox Task may reuse the requester's member sandbox (`SalixWeb.CodingSandboxes`).
  # Without a repository it needs only sandboxes set up and the Group under
  # its limit of them.
  defp resolve_runs_on(scope, %{"kind" => "sandbox"} = request) when map_size(request) == 1 do
    with true <- SalixWeb.L4ES.enabled?() || {:error, :sandbox_unavailable},
         :ok <- sandbox_room(scope),
         :ok <- sandbox_billing(scope),
         do: {:ok, %{"kind" => "sandbox"}}
  end

  # A coding Task: a sandbox (`SalixWeb.CodingSandboxes`) with
  # GitHub repository `repo` checked out. The repository must be one the
  # Group's connected GitHub account reads, and the Group under its limit of
  # sandboxes. Answers the repository with its base ref.
  #
  # A Task that continues pull request `repo.pull_request` works on that pull
  # request's head branch, into its base: the sandbox's grant pushes to the
  # Task branch, so the Worker's pushes update the pull request itself.
  defp resolve_runs_on(scope, %{"kind" => "sandbox", "repo" => repo} = request)
       when map_size(request) == 2 do
    with true <- SalixWeb.L4ES.enabled?() || {:error, :sandbox_unavailable},
         {:ok, repo} <- repo(repo),
         {:ok, %{token: token}} <-
           SalixWeb.CodingSandboxes.github().token(
             scope.tenant_id,
             SalixWeb.CodingSandboxes.github_group_id(scope.group_id)
           ),
         {:ok, found} <- github_repo(token, repo),
         {:ok, repo} <- carried_pull_request(token, repo),
         :ok <- sandbox_room(scope, repo),
         :ok <- sandbox_billing(scope) do
      {:ok,
       %{
         "kind" => "sandbox",
         "repo" => Map.put_new(repo, "base_ref", found.default_branch)
       }}
    end
  end

  defp resolve_runs_on(_scope, _request), do: {:error, :invalid_runs_on}

  defp authorize_station_device(scope, device_id, station) do
    device_group =
      SalixEnv.StillfailDevices.owner_group(scope.tenant_id, scope.group_id, device_id)

    with :ok <-
           SalixStore.ComputeStation.admit_device(
             scope.tenant_id,
             device_group,
             device_id
           ),
         {:ok, device} <- device(scope.tenant_id, device_group, device_id),
         :ok <- station_of_stillfail(device, station),
         {:ok, _device} <- connected_station(device),
         {:ok, _owner} <-
           SalixEnv.StationConnection.authorize(
             SalixStore.ComputeStation.connection(scope.tenant_id, device_group, device)
           ),
         do: {:ok, station_place(device_id, station)}
  end

  # Older clients may pass a station id (`st_...`) where a Connector `device_id`
  # is expected. Resolve it within the same `(tenant_id, group_id)` scope and run
  # the full device authorization checks on each candidate.
  defp resolve_station_by_station_id(scope, station_id) do
    cloud_vm_id = SalixStore.RuntimeIds.cloud_vm_device_id(scope.group_id)

    candidates =
      SalixStore.StationDeviceLookup.devices_of_station(
        scope.tenant_id,
        scope.group_id,
        station_id
      )
      |> Enum.reject(&(&1 in [station_id, cloud_vm_id]))

    Enum.reduce_while(candidates, {:error, :device_not_found}, fn candidate_id, fallback ->
      case authorize_station_device(scope, candidate_id, nil) do
        {:ok, place} ->
          {:halt, {:ok, place}}

        {:error, :device_not_found} ->
          {:cont, fallback}

        {:error, _} = refusal ->
          {:cont, if(fallback == {:error, :device_not_found}, do: refusal, else: fallback)}
      end
    end)
  end

  defp requested_station(request) when map_size(request) == 2, do: {:ok, nil}

  defp requested_station(%{"station" => station}) when is_binary(station) do
    station = String.trim(station)
    if byte_size(station) in 1..256, do: {:ok, station}, else: {:error, :invalid_runs_on}
  end

  defp requested_station(_request), do: {:error, :invalid_runs_on}

  defp station_place(device_id, nil), do: %{"kind" => "station", "device_id" => device_id}

  defp station_place(device_id, station),
    do: %{"kind" => "station", "device_id" => device_id, "station" => station}

  defp station_of_stillfail(_device, nil), do: :ok

  defp station_of_stillfail(device, _station) do
    if get_in(device, ["meta", "device_kind"]) == "stillfail",
      do: :ok,
      else: {:error, :invalid_runs_on}
  end

  @github_name ~r/^[A-Za-z0-9_.-]{1,100}$/
  @git_ref ~r/^(?!\/)(?!.*\.\.)(?!.*\/\/)[A-Za-z0-9._\/-]{1,255}(?<!\/)(?<!\.lock)$/

  # A pull request names the Task's branches itself: it comes without them.
  defp repo(%{"pull_request" => number} = repo)
       when is_integer(number) and number > 0 do
    with false <- Map.has_key?(repo, "base_ref") or Map.has_key?(repo, "branch"),
         {:ok, rest} <- repo(Map.delete(repo, "pull_request")) do
      {:ok, Map.put(rest, "pull_request", number)}
    else
      true -> {:error, :invalid_repo}
      error -> error
    end
  end

  defp repo(%{"owner" => owner, "name" => name} = repo)
       when is_binary(owner) and is_binary(name) do
    refs = Map.take(repo, ["base_ref", "branch"])

    if Regex.match?(@github_name, owner) and Regex.match?(@github_name, name) and
         map_size(Map.drop(repo, ["owner", "name", "base_ref", "branch"])) == 0 and
         Enum.all?(refs, fn {_k, v} -> is_binary(v) and Regex.match?(@git_ref, v) end),
       do: {:ok, Map.merge(%{"owner" => owner, "name" => name}, refs)},
       else: {:error, :invalid_repo}
  end

  defp repo(_repo), do: {:error, :invalid_repo}

  # An open pull request of the repository, its head branch in the repository
  # itself: the sandbox's grant covers that repository only.
  defp carried_pull_request(
         token,
         %{"owner" => owner, "name" => name, "pull_request" => number} = repo
       ) do
    case SalixWeb.CodingSandboxes.github().pull_request_refs(token, owner, name, number) do
      {:ok, %{state: state}} when state not in ["open", "draft"] ->
        {:error, {:pull_request_not_open, number, state}}

      {:ok, %{head_ref: head, head_repo: head_repo, base_ref: base}} ->
        cond do
          not is_binary(head_repo) or not Regex.match?(@git_ref, head) or
              not Regex.match?(@git_ref, base) ->
            {:error, {:pull_request_branch_unusable, number}}

          String.downcase(head_repo) != String.downcase("#{owner}/#{name}") ->
            {:error, {:pull_request_from_fork, number}}

          true ->
            {:ok, Map.merge(repo, %{"base_ref" => base, "branch" => head})}
        end

      {:error, :github_reauthorization_required} = error ->
        error

      {:error, :not_found} ->
        {:error, {:pull_request_not_found, "#{owner}/#{name}##{number}"}}

      {:error, _} ->
        {:error, {:pull_request_unreadable, "#{owner}/#{name}##{number}"}}
    end
  end

  defp carried_pull_request(_token, repo), do: {:ok, repo}

  # The Group's own VM named as a station. On its Agent VMM Host it is that
  # Host's Station, taken as the Cloud VM is: admitted, and kept for it while
  # it is not connected, the VM woken (`SalixWeb.StationTasks.invite/1`). On
  # Cloudflare it is the Cloud VM, named as `{kind: cloud_vm}` and refused
  # where retired.
  defp group_vm_station(scope, device_id) do
    case SalixStore.ComputeGroupStation.group_vm_on_vmm_host(scope.group_id) do
      {:ok, true} ->
        with :ok <-
               SalixStore.ComputeStation.admit_device(
                 scope.tenant_id,
                 scope.group_id,
                 device_id
               ),
             do: {:ok, %{"kind" => "station", "device_id" => device_id}}

      {:ok, false} ->
        case SalixAgent.Sandboxes.cloud_vm_retired_status(scope.group_id) do
          {:ok, true} -> {:error, :cloud_vm_retired}
          {:ok, false} -> {:error, :use_cloud_vm_kind}
          {:error, :unavailable} -> {:error, :unavailable}
        end

      {:error, _} = error ->
        error
    end
  end

  defp cloud_vm_place(scope) do
    case SalixAgent.Control.get_record(scope.agent_id) do
      {:ok, %{"tenant_id" => tenant, "group_id" => group} = agent}
      when tenant == scope.tenant_id and group == scope.group_id ->
        if SalixAgent.CloudVM.allowed?(agent),
          do: {:ok, %{"kind" => "cloud_vm", "device_id" => cloud_vm_device_id(scope)}},
          else: {:error, :cloud_vm_disabled}

      {:ok, _other_group} ->
        {:error, :not_found}

      {:error, _reason} = error ->
        error
    end
  end

  # A create made again under a reservation (`SalixIM.TaskPlacement`) does
  # not count the sandbox its own Task holds already.
  defp sandbox_room(scope, repo \\ nil) do
    max = SalixWeb.L4ES.max_sandboxes(scope.tenant_id, scope.group_id)
    live = SalixStore.CodingSandboxes.live_count(scope.tenant_id, scope.group_id)
    own = if own_live_sandbox?(scope, repo), do: 1, else: 0

    if live - own < max,
      do: :ok,
      else: {:error, {:sandbox_limit, max}}
  end

  defp own_live_sandbox?(%{reserved_conversation_id: conversation} = scope, repo)
       when is_binary(conversation) do
    case SalixStore.CodingSandboxes.get_by_conversation(scope.tenant_id, conversation) do
      {:ok, %{spec: %{"group_id" => group, "state" => state}}}
      when group == scope.group_id and state in ["starting", "ready"] ->
        true

      _none ->
        scope |> Map.delete(:reserved_conversation_id) |> own_live_sandbox?(repo)
    end
  end

  defp own_live_sandbox?(scope, repo) do
    with {:ok, group} <- SalixIM.GroupDirectory.get_group(scope.group_id, scope.tenant_id),
         member when is_binary(member) <-
           SalixStore.CodingSandboxes.member(group, scope[:requester_user_id], scope[:account_id]),
         {:ok, workload} <-
           SalixStore.CodingSandboxes.get_member(scope.tenant_id, scope.group_id, member) do
      SalixStore.CodingSandboxes.live_member_can_attach?(workload, repo)
    else
      _ -> false
    end
  end

  # The Workspace pays for the sandbox's time: a start the fee control
  # refuses (no credits) makes no Task, and so does one it could not decide
  # (`SalixWeb.CodingSandboxes.authorize/5`), told apart for the Router.
  defp sandbox_billing(scope) do
    if own_reserved_sandbox?(scope), do: :ok, else: charge_sandbox(scope)
  end

  # A create made again under its reservation holds its sandbox already:
  # it was paid for when it started, and a refusal now would hide the Task.
  defp own_reserved_sandbox?(%{reserved_conversation_id: conversation} = scope)
       when is_binary(conversation) do
    case SalixStore.CodingSandboxes.get_by_conversation(scope.tenant_id, conversation) do
      {:ok, %{spec: %{"group_id" => group, "state" => state}}} ->
        group == scope.group_id and state in ["starting", "ready"]

      _none ->
        false
    end
  end

  defp own_reserved_sandbox?(_scope), do: false

  defp charge_sandbox(scope) do
    case SalixWeb.CodingSandboxes.authorize(
           scope.tenant_id,
           scope.group_id,
           "sandbox_place",
           "user"
         ) do
      :ok -> :ok
      {:error, {:billing_unavailable, _decision}} = refused -> refused
      {:error, reason} -> {:error, {:billing_error, reason}}
    end
  end

  defp github_repo(token, %{"owner" => owner, "name" => name}) do
    case SalixWeb.CodingSandboxes.github().repo(token, owner, name) do
      {:ok, found} -> {:ok, found}
      {:error, :github_reauthorization_required} = error -> error
      {:error, _} -> {:error, {:repo_not_found, "#{owner}/#{name}"}}
    end
  end

  # Its station is Salix's own image's: it takes Tasks as Salix asks, once
  # the VM is ready and it has connected (`SalixWeb.StationTasks.invite/1`).
  defp cloud_vm_device_id(scope), do: SalixStore.RuntimeIds.cloud_vm_device_id(scope.group_id)

  # A device that reports no `tasks` capability runs the old connector
  # (`salix-connect`), which runs no Task: its user installs the Comma station
  # (`device_needs_station`); an older `tasks` is a station to update
  # (`station_outdated`). A computer below Full Device Access reports no
  # `tasks` either: its user raises Access (`device_needs_access`). See
  # `SalixStore.StationReadiness`.
  #
  # The capabilities are those of the device's last connection, which its
  # record keeps while it is offline. A device that cannot take Tasks is
  # refused with how to upgrade it whether it is connected or not: coming
  # back online would not let it take the Task. A record that never
  # connected holds no capabilities: that device is only known to be offline.
  defp connected_station(device) do
    capabilities = get_in(device, ["meta", "capabilities"])

    case {SalixStore.StationReadiness.check_with_access(capabilities), online(device)} do
      {:ready, online} -> online
      {_unknown, {:error, _} = offline} when not is_map(capabilities) -> offline
      {refusal, _online} -> {:error, refusal}
    end
  end

  defp device(tenant_id, group_id, device_id) do
    case SalixEnv.Registry.get_device(tenant_id, group_id, device_id) do
      {:ok, device} -> {:ok, device}
      {:error, _reason} -> {:error, :device_not_found}
    end
  end

  defp online(%{"status" => "connected", "connector_run_id" => run_id} = device)
       when is_binary(run_id) and run_id != "",
       do: {:ok, device}

  defp online(_device), do: {:error, :device_offline}

  @impl SalixIM.Ports.TaskSchedule
  def update_task_schedule(group_id, conversation_id, schedule) do
    SalixCluster.TaskSchedules.update_task_schedule(group_id, conversation_id, schedule)
  end

  defp worker_targets_for_ref(group_id, ref) when is_map(ref) do
    conversation_id = ref["conversation_id"] || ref[:conversation_id]
    message_id = ref["message_id"] || ref[:message_id]

    with true <- is_binary(conversation_id),
         {:ok, conversation} <-
           SalixIM.Conversations.get_group_conversation(group_id, conversation_id),
         true <- conversation["kind"] == "agent_task",
         {:ok, hit} <- referenced_hit(group_id, conversation, message_id) do
      worker_targets_for_hit(group_id, hit)
    else
      _ -> []
    end
  end

  defp worker_targets_for_ref(_group_id, _ref), do: []

  defp referenced_hit(_group_id, conversation, message_id) when message_id in [nil, ""] do
    {:ok,
     %{
       "conversation_id" => conversation["conversation_id"],
       "conversation_kind" => conversation["kind"],
       "title" => conversation["title"] || "",
       "created_at" => conversation["updated_at"] || conversation["created_at"] || 0,
       "snippet" => ""
     }}
  end

  defp referenced_hit(group_id, conversation, message_id) when is_binary(message_id) do
    case SalixIM.Conversations.get_group_conversation_message(
           group_id,
           conversation["conversation_id"],
           message_id
         ) do
      {:ok, message} ->
        {:ok,
         %{
           "conversation_id" => conversation["conversation_id"],
           "conversation_kind" => conversation["kind"],
           "title" => conversation["title"] || "",
           "message_id" => message_id,
           "created_at" =>
             message["created_at"] || conversation["updated_at"] ||
               conversation["created_at"] || 0,
           "snippet" => message |> Map.get("content") |> content_text() |> String.slice(0, 160)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp referenced_hit(_group_id, _conversation, _message_id), do: {:error, :invalid_message_id}

  defp worker_targets_for_hit(group_id, hit) do
    conversation_id = hit["conversation_id"]

    with {:ok, conversation} <-
           SalixIM.Conversations.get_group_conversation(group_id, conversation_id),
         true <- conversation["kind"] == "agent_task",
         {:ok, %{"participants" => participants}} <-
           SalixIM.Conversations.list_group_conversation_participants(
             group_id,
             conversation_id
           ) do
      workers = Enum.filter(participants, &worker_participant?(group_id, &1))
      relevant = relevant_workers(group_id, conversation_id, hit, workers)

      Enum.map(relevant, fn participant ->
        agent_id = participant["agent_id"]
        session_id = get_in(participant, ["payload", "session_id"])

        %{
          agent_id: agent_id,
          session_id: session_id,
          participant_id: participant["participant_id"],
          worker_role: participant["role_label"] || "worker",
          runtime_kind: "internal",
          rank_at: hit["created_at"] || 0,
          conversation_ref:
            %{
              "conversation_id" => conversation_id,
              "title" => hit["title"] || conversation["title"] || "",
              "snippet" => hit["snippet"] || ""
            }
            |> maybe_put("message_id", hit["message_id"])
        }
      end)
    else
      _ -> []
    end
  end

  defp worker_participant?(group_id, participant) do
    agent_id = participant["agent_id"]
    session_id = get_in(participant, ["payload", "session_id"])

    participant["actor_type"] == "agent" and participant["state"] != "inactive" and
      is_binary(agent_id) and is_binary(session_id) and
      case SalixAgent.Control.get_record(agent_id) do
        {:ok, agent} ->
          agent["group_id"] == group_id and agent["role"] == "worker" and
            SalixAgent.Control.visible?(agent)

        _ ->
          false
      end
  end

  defp relevant_workers(_group_id, _conversation_id, %{"message_id" => nil}, workers),
    do: workers

  defp relevant_workers(group_id, conversation_id, %{"message_id" => message_id}, workers)
       when is_binary(message_id) do
    case SalixIM.Conversations.get_group_conversation_message(
           group_id,
           conversation_id,
           message_id
         ) do
      {:ok, message} ->
        mentioned_ids = get_in(message, ["mentions", "participant_ids"]) || []
        sender_id = message["participant_id"]
        sender_agent_id = message["agent_id"]

        selected =
          Enum.filter(workers, fn participant ->
            participant["participant_id"] == sender_id or
              participant["agent_id"] == sender_agent_id or
              participant["participant_id"] in mentioned_ids
          end)

        if selected == [], do: workers, else: selected

      _ ->
        workers
    end
  end

  defp relevant_workers(_group_id, _conversation_id, _hit, workers), do: workers

  defp content_text(content) when is_binary(content), do: content
  defp content_text(%{"text" => text}) when is_binary(text), do: text

  defp content_text(content) when is_list(content) do
    content
    |> Enum.map(&content_text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
  end

  defp content_text(_content), do: ""

  defp same_target(resolved, target) do
    if resolved["participant_id"] == target[:participant_id] and
         resolved["agent_id"] == target[:agent_id] and
         resolved["session_id"] == target[:session_id] do
      :ok
    else
      {:error, :participant_binding_changed}
    end
  end

  defp eligible_worker(agent, group_id) do
    # A Task together's Worker holds what its people said: no other Agent of
    # the Group, its host's Router included, consults it.
    if agent["group_id"] == group_id and agent["role"] == "worker" and
         SalixAgent.Control.visible?(agent) and
         not SalixAgent.CollaborationPolicy.collaboration_purpose?(agent["purpose"]) and
         not SalixAgent.PrivacyCftPolicy.privacy_purpose?(agent["purpose"]) and
         not SalixAgent.CrossSwarmAskPolicy.ask_worker_purpose?(agent["purpose"]) and
         not SalixAgent.CxoDreamingPolicy.dreaming_worker_purpose?(agent["purpose"]) and
         not SalixAgent.GroupTriagePolicy.triage_worker_purpose?(agent["purpose"]) do
      :ok
    else
      {:error, :target_unavailable}
    end
  end

  defp target_page(targets, truncated, limit) do
    unique =
      targets
      |> Enum.sort_by(&Map.get(&1, :rank_at, 0), :desc)
      |> Enum.uniq_by(&{&1.agent_id, &1.session_id})

    %{
      targets: Enum.take(unique, limit),
      truncated: truncated or length(unique) > limit
    }
  end

  defp maybe_put(map, _key, value) when value in [nil, ""], do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
