defmodule SalixIM.TaskRun do
  @moduledoc """
  A member of the Group (via Comma's `PUT …/conversations/:id/run`) or the
  Task's Router (via `im_api.internal.task.update`) runs a Task that exists
  on another model, and so perhaps in another place: inside Salix, on the
  Group's Cloud VM, or on a station (`runs_on`). Its products offer it where
  the Task's model cannot start (a station's `task_run_blocked` Message,
  `SalixWeb.StationTasks`) and on the Task's panel; Routers also use it when
  asked to switch models or recovering from a model failure without creating
  a replacement Task.

  The new place and model are checked as a new Task's are
  (`SalixIM.TaskPlacement.resolve/4`): the place is named, never the Group's
  default; with no model, a Task inside Salix runs the Group's default Task
  model and a station its runtime's default. Then, in order, each step
  failing leaves what follows undone:

    0. A Worker inside Salix in the middle of a turn refuses the switch
       (`:task_running`): it would go on writing beside the new model. A
       station's Session in a turn is stopped by its station when it leaves.
    1. A station that runs the Task now is asked first (`task.invite`): one
       that cannot (not connected, no such model, no account for it there)
       refuses the switch, and nothing changes. A station that ran the Task
       already starts a new Session in place of the old one (`replace`); a
       station too old to do so answers with the Session it had, and the switch
       is refused.
    2. The stations that ran the Task leave it (`SalixIM.Ports.TaskStations`
       `moved/1`, told with `task.leave`), and the new one takes part.
    3. The Task's owner records where it runs (`runs_on`, nil inside Salix)
       and its Worker participant: delivered Messages and given the model
       inside Salix, delivered nothing on a station
       (`SalixIM.TaskConversationInput.station_worker?/1`). It writes a
       `task_run_switched` Message to the Worker, which takes the Task up: a
       Worker inside Salix reads the Task from its start, as it always does; a
       station's new Session is given the Task from its start, and handed what
       its station had not answered.

  The Task keeps its id, Messages, labels, status and Router.

  A sandbox Task (`runs_on {kind: sandbox}`) stays on the sandbox made for
  it: it is switched to another runtime model there (`runs_on {kind:
  sandbox}`, `model {kind: runtime, provider, model?, reasoning_effort?}`, or
  nil for the sandbox's default), and its station starts a new Session in
  place of the old one (`replace`, step 1 above). Nothing is placed again: no
  sandbox is started, authorized or counted. A sandbox that is not running
  takes no Session (`{:station, :sandbox_not_running}`): a Message to the
  Task starts it. Archived, coding (with `repo`), collaborative, and multi-session
  Tasks are not switched; Router switches also refuse completed and cancelled
  Tasks.
  """

  alias SalixIM.{ConversationParticipantActivity, ConversationServer, ConversationSource}
  alias SalixIM.{Conversations, GroupDirectory}
  alias SalixIM.{TaskConversationInput, TaskLoop, TaskPlacement}
  alias SalixIM.Ports.{TaskCreate, TaskStations}

  @message_type "task_run_switched"

  @doc "The `message_type` of the Message a switch writes to the Worker."
  def message_type, do: @message_type

  @doc """
  Run Task `conversation_id` of Group `group_id` where `params` says
  (`"runs_on"`: `{kind: salix}`, `{kind: cloud_vm}` or `{kind: station,
  device_id}`; `{kind: sandbox}` for a sandbox Task, which stays there) with
  its `"model"` (a Model Choice, or nil for the default), as `actor` asks (a
  person's `user_id` or `{:router, router_agent_id}`).
  Answers the Task record, or why not: a refusal of `SalixIM.TaskPlacement`
  (`{:placement, refusal}`), `{:station, reason}` when the station did not
  take it, or an error of the reads.
  """
  @spec switch(String.t(), String.t(), map(), String.t() | {:router, String.t()}, keyword()) ::
          {:ok, map()} | {:error, term()}
  def switch(group_id, conversation_id, params, actor, opts \\ [])

  def switch(group_id, conversation_id, params, actor, opts)
      when is_map(params) and is_list(opts) and
             (is_binary(actor) or
                (tuple_size(actor) == 2 and elem(actor, 0) == :router and
                   is_binary(elem(actor, 1)))) do
    with {:ok, conversation} <- task(group_id, conversation_id, actor),
         {:ok, switch_token} <-
           ConversationServer.acquire_task_run_switch(group_id, conversation_id) do
      try do
        with {:ok, runs_on} <- requested_place(conversation, params["runs_on"]),
             {:ok, group} <- GroupDirectory.get_group(group_id),
             scope =
               opts
               |> Keyword.get(:placement_scope, %{})
               |> Map.merge(%{tenant_id: group["tenant_id"], group_id: group_id}),
             worker_agent_id = conversation["task_worker_agent_id"],
             {:ok, worker} <- worker(group_id, conversation_id, worker_agent_id),
             {:ok, placement} <-
               placement(scope, conversation, worker_agent_id, runs_on, params),
             :ok <- validate_router_model_policy(actor, group, placement),
             :ok <- not_mid_turn(group_id, conversation_id, worker),
             {:ok, stations} <- TaskStations.sessions(group_id, conversation_id),
             {:ok, to} <- invite(scope, conversation_id, worker_agent_id, placement, stations),
             :ok <- moved(group_id, conversation_id, stations, to) do
          case ConversationServer.switch_task_run(group_id, conversation_id, %{
                 "runs_on" => placement.runs_on,
                 "worker" => desired_worker(worker, placement, group),
                 "notice" => notice(placement, actor),
                 "refuse_ended" => match?({:router, _}, actor)
               }) do
            {:ok, updated} ->
              {:ok, updated}

            {:error, {:bad_request, _reason}} = err ->
              log_orphan_station_move(conversation_id, to, err)
              err

            {:error, _reason} = err ->
              err
          end
        end
      after
        _ = ConversationServer.release_task_run_switch(group_id, conversation_id, switch_token)
      end
    end
  end

  def switch(_group_id, _conversation_id, _params, _actor, _opts),
    do: {:error, {:bad_request, "runs_on and model are required"}}

  @doc "Readable explanation for a refusal returned by `switch/5`, or nil for unrelated errors."
  @spec refusal_message(term()) :: String.t() | nil
  def refusal_message({:placement, refusal}), do: TaskPlacement.message(refusal)

  def refusal_message({:station, :station_outdated}),
    do: SalixStore.StationReadiness.instructions(:station_outdated)

  def refusal_message({:station, :device_offline}), do: "that station is not connected now"

  def refusal_message({:station, :sandbox_not_running}),
    do: "the Task's sandbox is not running now; send the Task a message to start it, then switch"

  def refusal_message({:station, :task_running}),
    do: "the Task's model is in the middle of a turn; switch once it ends"

  def refusal_message({:station, {:station_refused, why}}) when is_binary(why), do: why

  def refusal_message({:station, reason}),
    do: "the station did not take the Task: #{inspect(reason)}"

  def refusal_message({:bad_request, message}) when is_binary(message), do: message
  def refusal_message({:conflict, message}) when is_binary(message), do: message
  def refusal_message(_other), do: nil

  @doc """
  Localizes a `task_run_refused` reason/message pair for human-facing Comma UIs.
  Returns `message` unchanged for English callers or when a station provided its
  own custom explanation.
  """
  @spec user_refusal_message(atom(), String.t(), keyword()) :: String.t()
  def user_refusal_message(reason, message, opts \\ []) do
    if SalixIM.Locale.zh?(opts[:locale]) do
      user_refusal_message_zh(reason, message)
    else
      message
    end
  end

  defp user_refusal_message_zh(:station_refused, message)
       when is_binary(message) and message != "",
       do: message

  defp user_refusal_message_zh(:station_outdated, _message),
    do: "目标设备版本过旧，请更新后再试。"

  defp user_refusal_message_zh(:device_offline, _message),
    do: "目标设备当前离线，请待设备上线后重试。"

  defp user_refusal_message_zh(:device_not_found, _message),
    do: "未找到目标设备，请检查设备连接状态。"

  defp user_refusal_message_zh(:device_needs_access, _message),
    do: "目标设备尚未开启任务访问权限，请在设备设置中授权后重试。"

  defp user_refusal_message_zh(:device_needs_station, _message),
    do: "目标设备尚未就绪，请检查客户端连接状态后重试。"

  defp user_refusal_message_zh(:sandbox_not_running, _message),
    do: "任务沙箱当前未运行，请先向任务发送一条消息将其唤醒后再切换。"

  defp user_refusal_message_zh(:task_running, _message),
    do: "任务当前正在运行中，请待本轮结束后再切换。"

  defp user_refusal_message_zh(:model_not_allowed, _message),
    do: "组织策略不允许使用该模型，请选择其他模型或联系管理员开启。"

  defp user_refusal_message_zh(:model_not_served, _message),
    do: "当前工作区没有可用账号支持该模型，请连接相应账号或更换其他模型。"

  defp user_refusal_message_zh(:pay_per_use_required, _message),
    do: "该模型仅支持按量付费 API Key，请选择订阅可用的模型或启用按量付费。"

  defp user_refusal_message_zh(:not_on_station, _message),
    do: "当前所选设备不支持该模型，请更换模型或执行环境。"

  defp user_refusal_message_zh(:not_in_sandbox, _message),
    do: "当前沙箱环境没有支持该模型的可用账号，请更换模型或执行环境。"

  defp user_refusal_message_zh(:not_on_stillfail, _message),
    do: "当前 Monoid 工作区不支持该模型，请更换模型或使用默认设置。"

  defp user_refusal_message_zh(:sandbox_limit, _message),
    do: "当前工作区已达到同时运行沙箱的上限，请先结束其他任务或稍后再试。"

  defp user_refusal_message_zh(:sandbox_unavailable, _message),
    do: "当前工作区未开启沙箱环境。"

  defp user_refusal_message_zh(:billing_unavailable, _message),
    do: "工作区额度或计费状态不可用，请检查后重试。"

  defp user_refusal_message_zh(:billing_error, _message),
    do: "计费服务暂时不可用，请稍后再试。"

  defp user_refusal_message_zh(:cloud_vm_disabled, _message),
    do: "当前工作区没有可用的云端虚拟机。"

  defp user_refusal_message_zh(:cloud_vm_retired, _message),
    do: "该工作区的云端虚拟机已停用，请在设置中更新默认执行环境。"

  defp user_refusal_message_zh(:cloud_vm_not_running, _message),
    do: "云端虚拟机未能及时启动，请稍后再试。"

  defp user_refusal_message_zh(_reason, _message),
    do: "当前无法切换执行环境或模型，请检查配置后重试。"

  defp validate_router_model_policy({:router, _agent_id}, group, %{runs_on: nil} = placement) do
    SalixIM.TaskModelSelection.validate_explicit(group, %{
      "runs_on" => nil,
      "session_model" => placement.session_model
    })
  end

  defp validate_router_model_policy(_actor, _group, _placement), do: :ok

  defp log_orphan_station_move(conversation_id, %{device_id: device_id}, err)
       when is_binary(device_id) and device_id != "" do
    require Logger

    Logger.warning(
      "task_run_switch commit rejected after station move conversation=#{conversation_id} " <>
        "device=#{device_id} err=#{inspect(err)}; leaving orphan cleanup to Station gone"
    )

    :ok
  end

  defp log_orphan_station_move(_conversation_id, _to, _err), do: :ok

  defp task(group_id, conversation_id, actor) do
    refuse_ended? = match?({:router, _}, actor)

    case Conversations.get_group_conversation(group_id, conversation_id) do
      # A coding Task's Session holds the checkout on its sandbox: no other
      # Session takes its place.
      {:ok, %{"kind" => "agent_task", "runs_on" => %{"kind" => "sandbox"}, "repo" => %{}}} ->
        {:error,
         {:bad_request, "a coding Task runs on its own sandbox; its model is not switched"}}

      # A Task together stays on Comma's own servers and model: its members can
      # have its Worker act, so it never runs on its host's machine or account
      # (`SalixIM.TaskPlacement.create_collaborative_task_conversation/4`).
      {:ok, %{"kind" => "agent_task", "metadata" => %{"collaboration" => %{}}}} ->
        {:error, {:bad_request, "a Task together runs on Comma's own model; it is not switched"}}

      {:ok, %{"kind" => "agent_task", "archived_at" => archived_at}}
      when is_integer(archived_at) ->
        {:error,
         {:bad_request, "cannot switch model or place on an archived Task; unarchive it first"}}

      {:ok, %{"kind" => "agent_task", "status" => status}}
      when refuse_ended? and status in ~w(completed cancelled) ->
        {:error,
         {:bad_request,
          "cannot switch model or place on a #{status} Task; reopen it or create a new Task"}}

      {:ok, %{"kind" => "agent_task", "task_worker_agent_id" => worker} = conversation}
      when is_binary(worker) and worker != "" ->
        {:ok, conversation}

      {:ok, _not_a_task} ->
        {:error, :not_found}

      {:error, _reason} = error ->
        error
    end
  end

  # The place is always named: a switch never falls to the Group's default.
  # A sandbox Task names its sandbox; no other Task moves to one.
  defp requested_place(%{"runs_on" => %{"kind" => "sandbox"}}, %{"kind" => "sandbox"} = place)
       when map_size(place) == 1,
       do: {:ok, place}

  defp requested_place(%{"runs_on" => %{"kind" => "sandbox"}}, _place),
    do:
      {:error,
       {:bad_request, "a sandbox Task stays on its sandbox: runs_on must be {kind: sandbox}"}}

  defp requested_place(_conversation, %{"kind" => "sandbox"}),
    do:
      {:error,
       {:bad_request,
        "a Task is not moved to a sandbox; a sandbox Task is made with runs_on {kind: sandbox}"}}

  defp requested_place(_conversation, %{"kind" => "salix"} = place) when map_size(place) == 1,
    do: {:ok, place}

  defp requested_place(_conversation, %{"kind" => "cloud_vm"} = place)
       when map_size(place) == 1,
       do: {:ok, place}

  defp requested_place(_conversation, %{"kind" => "station", "device_id" => device} = place)
       when map_size(place) == 2 and is_binary(device) and device != "",
       do: {:ok, place}

  # One station of a Monoid workspace (`station`, checked with the place).
  defp requested_place(
         _conversation,
         %{"kind" => "station", "device_id" => device, "station" => station} = place
       )
       when map_size(place) == 3 and is_binary(device) and device != "" and is_binary(station),
       do: {:ok, place}

  defp requested_place(_conversation, _place),
    do:
      {:error,
       {:bad_request,
        "runs_on must be {kind: salix}, {kind: cloud_vm} or {kind: station, device_id, station?}"}}

  defp worker(group_id, conversation_id, agent_id) do
    with {:ok, %{"participant_id" => participant_id}} <-
           ConversationServer.get_group_conversation_primary_worker_identity(
             group_id,
             conversation_id,
             agent_id
           ),
         {:ok, %{"state" => "active"} = participant} <-
           Conversations.get_group_conversation_participant(
             group_id,
             conversation_id,
             participant_id
           ) do
      {:ok, participant}
    else
      {:ok, _inactive} -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  # A Worker inside Salix that is in a turn would go on writing into the Task
  # beside the new model: the switch waits for the turn to end. A station's
  # Session in a turn is stopped by its station instead (`task.leave`, or
  # `replace`). A status that cannot be read is no turn.
  defp not_mid_turn(group_id, conversation_id, worker) do
    with true <- ConversationSource.receives_messages?(worker),
         {:ok, %{"activity" => %{"state" => "active"}}} <-
           ConversationParticipantActivity.read(
             group_id,
             conversation_id,
             worker["participant_id"],
             worker
           ) do
      {:error, {:station, :task_running}}
    else
      _idle -> :ok
    end
  end

  # A sandbox Task is not placed again: it keeps its sandbox (`runs_on`, with
  # the device its sandbox's stations register as), and its model is a
  # runtime choice checked against what the sandbox's station runs, as a
  # station's is (`SalixIM.Ports.TaskCreate.session_model/2`).
  defp placement(
         scope,
         %{"runs_on" => %{"kind" => "sandbox"} = runs_on},
         _worker_agent_id,
         _requested,
         params
       ) do
    with {:ok, model} <- sandbox_model(Map.put(scope, :runs_on, runs_on), params["model"]) do
      {:ok,
       %{
         params: params,
         runs_on: runs_on,
         repo: nil,
         mini_app: nil,
         session_model: model,
         source: :requested
       }}
    end
  end

  defp placement(scope, conversation, worker_agent_id, runs_on, params) do
    case TaskPlacement.resolve(
           scope,
           worker_agent_id,
           %{"runs_on" => runs_on, "model" => params["model"]},
           TaskLoop.loop_runs?(conversation)
         ) do
      {:ok, placement} -> {:ok, placement}
      {:error, refusal} -> {:error, {:placement, refusal}}
    end
  end

  defp sandbox_model(_scope, nil), do: {:ok, nil}

  defp sandbox_model(scope, %{"kind" => "runtime", "provider" => provider} = choice)
       when provider in ~w(codex claude) do
    if valid_sandbox_model_choice?(choice) do
      station_model(scope, choice)
    else
      invalid_sandbox_model()
    end
  end

  defp sandbox_model(_scope, _choice), do: invalid_sandbox_model()

  defp valid_sandbox_model_choice?(choice) do
    Map.keys(choice) -- ~w(kind provider model reasoning_effort) == [] and
      optional_non_empty_string?(choice, "model") and
      optional_non_empty_string?(choice, "reasoning_effort")
  end

  defp optional_non_empty_string?(map, key) do
    case Map.fetch(map, key) do
      :error -> true
      {:ok, value} -> is_binary(value) and value != ""
    end
  end

  defp invalid_sandbox_model do
    {:error,
     {:bad_request,
      "a sandbox Task's model is {kind: runtime, provider: codex | claude, model?, reasoning_effort?}, " <>
        "or null for the sandbox's default"}}
  end

  # The sandbox's station must run the runtime, and the model when one is
  # named, as it last said: a Session that cannot start would be the only
  # answer otherwise.
  defp station_model(scope, choice) do
    case TaskCreate.session_model(scope, choice) do
      {:ok, model} -> {:ok, model}
      {:error, {:model, _reason} = refusal} -> {:error, {:placement, refusal}}
      {:error, reason} -> {:error, {:placement, {:model, reason}}}
    end
  end

  # The station that runs the Task now is asked first; one that ran it
  # already replaces its Session. Inside Salix, no station is asked.
  defp invite(_scope, _conversation_id, _worker_agent_id, %{runs_on: nil}, _stations),
    do: {:ok, nil}

  defp invite(scope, conversation_id, worker_agent_id, placement, stations) do
    device = placement.runs_on["device_id"]
    sandbox? = placement.runs_on["kind"] == "sandbox"

    start =
      TaskConversationInput.station_start(worker_agent_id, placement.session_model, nil, nil,
        station: placement.runs_on["station"]
      )

    before = Map.get(stations, device)

    case TaskStations.invite(%{
           tenant_id: scope.tenant_id,
           group_id: scope.group_id,
           conversation_id: conversation_id,
           device_id: device,
           start: start,
           replace: not is_nil(before)
         }) do
      # A station from before `replace` keeps its Session: it would run the
      # old model on, so nothing changes.
      {:ok, ^before} when is_binary(before) ->
        {:error, {:station, :station_outdated}}

      # The Group's Cloud VM is not up: the Task moves to it all the same, its
      # station expected and invited once the VM is ready (`joined/1`).
      {:ok, :when_connected} ->
        {:ok, to(scope, conversation_id, device, nil, worker_agent_id, start)}

      {:ok, session} ->
        {:ok, to(scope, conversation_id, device, session, worker_agent_id, start)}

      # The Task's sandbox is not running (stopped idle, or not up yet): it
      # takes no Session now. A Message to the Task starts it.
      {:error, :device_offline} when sandbox? ->
        {:error, {:station, :sandbox_not_running}}

      {:error, reason} ->
        {:error, {:station, reason}}
    end
  end

  defp to(scope, conversation_id, device, session, worker_agent_id, start) do
    %{
      tenant_id: scope.tenant_id,
      group_id: scope.group_id,
      conversation_id: conversation_id,
      device_id: device,
      session: session,
      agent_id: worker_agent_id,
      start: start
    }
  end

  # No station took part or takes part now: nothing to move.
  defp moved(_group_id, _conversation_id, stations, nil) when map_size(stations) == 0, do: :ok

  defp moved(group_id, conversation_id, _stations, to),
    do: TaskStations.moved(%{group_id: group_id, conversation_id: conversation_id, to: to})

  # The Worker participant as it is from now on: inside Salix delivered the
  # Task's Messages in a new Session made with its explicit model (or with no
  # `session_model` when none is named, so it follows the Group's live default
  # Task model dynamically); on a station delivered nothing, its Session id
  # kept.
  defp desired_worker(worker, placement, _group) do
    base = %{"session_id" => get_in(worker, ["payload", "session_id"])}

    {filter, payload} =
      case placement.runs_on do
        nil ->
          model = placement.session_model
          # A Session takes its explicit model when it is made, so the Worker
          # gets a new one: it reads the Task from its source start, the old
          # one is delivered nothing more.
          new = %{"session_id" => SalixStore.Ids.new_session_id()}

          payload =
            if is_map(model) and map_size(model) > 0 do
              new
              |> Map.put("session_model", model)
              |> Map.put("session_model_explicit", true)
            else
              new
            end

          {%{"messages" => "all", "statuses" => "none"}, payload}

        %{} ->
          {TaskConversationInput.station_worker_filter(), base}
      end

    worker
    |> Map.take(["agent_id", "role_label", "agent_name"])
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.merge(%{"state" => "active", "notification_filter" => filter, "payload" => payload})
  end

  # What the Worker is told, and people see in the Task: who switched it, and
  # that the earlier Messages are the Task so far.
  defp notice(placement, {:router, agent_id}) do
    %{
      "idempotency_key" => "task-run:" <> SalixStore.Ids.new_message_id(),
      "role_label" => "runtime",
      "content" =>
        "The Router switched this Task to run on #{place_words(placement.runs_on)} with " <>
          "#{model_words(placement)}. You take the Task over from here: read its earlier " <>
          "Messages first (they are the Task so far, including what was said before the switch), " <>
          "then go on with what was asked and not yet answered.",
      "metadata" => %{
        "message_type" => @message_type,
        @message_type => %{"runs_on" => placement.runs_on, "by_agent_id" => agent_id}
      }
    }
  end

  defp notice(placement, user_id) do
    %{
      "idempotency_key" => "task-run:" <> SalixStore.Ids.new_message_id(),
      "role_label" => "runtime",
      "content" =>
        "A person switched this Task to run on #{place_words(placement.runs_on)} with " <>
          "#{model_words(placement)}. You take the Task over from here: read its earlier " <>
          "Messages first (they are the Task so far, including what was said before the switch), " <>
          "then go on with what was asked and not yet answered.",
      "metadata" => %{
        "message_type" => @message_type,
        @message_type => %{"runs_on" => placement.runs_on, "by_user_id" => user_id}
      }
    }
  end

  defp place_words(nil), do: "Comma's own servers"
  defp place_words(%{"kind" => "cloud_vm"}), do: "the workspace's Cloud VM"
  defp place_words(%{"kind" => "sandbox"}), do: "its sandbox"
  defp place_words(%{"device_id" => device}), do: "the computer #{device}"

  defp model_words(%{session_model: %{"model" => model}}) when is_binary(model),
    do: "the model #{model}"

  defp model_words(%{session_model: %{"kind" => "platform"}}), do: "Comma's own model"

  defp model_words(%{session_model: %{"provider" => runtime}}),
    do: "#{runtime}'s default model"

  defp model_words(%{runs_on: nil}), do: "the workspace's default Task model"
  defp model_words(%{runs_on: %{"kind" => "sandbox"}}), do: "the sandbox's default model"
  defp model_words(_placement), do: "the station's default model"
end
