defmodule SalixIM.QuickCuaTask do
  @moduledoc """
  Single-hop Quick Control Computer Worker Task (`SalixIM.Conversations.quick_cua_task?/1`).

  An authenticated text-only call creates one direct Task for its target device.
  The call queues commands during creation. Each follow-up supersedes the previous
  delegation and uses the same Worker session. A follow-up to a Task in
  `ready_for_review` reopens it as `active`. A device change or a closed Task
  starts a new Task. When the call ends, a Task in review becomes `completed`
  and an active Task becomes `cancelled`.

  The Worker reply's source message sequence identifies the command it answered.
  The call checks the delegation ID and `turn_seq` on progress and settlement.

    * The Task runs inside Salix with `voice_cua_mode: true` and `computer_use: true`,
      defaulting to `gpt-6.1-terra` (`low`) when organization policy and platform keys
      allow (falling back to the static default otherwise) and skipping platform Jev
      routing (`SalixIM.TaskConversationInput`).
    * The Group's Router is its delegator in name only: it receives no messages or
      status notifications (`SalixIM.TaskConversationInput`, `SalixIM.ConversationActor`,
      `SalixIM.TaskWorkerWatch`).
    * Worker progress messages, settled outcomes (`:complete`, `:fail`, `:cancelled`),
      and terminal stalls push non-blockingly in strict FIFO order to the live `CallActor`
      via `SalixIM.Provider.Voice.notify_call/5` (`SystemsRuntime.Server.cast/2`).
  """

  alias SalixIM.{
    ConversationActor,
    ConversationMessage,
    ConversationMilestone,
    ConversationServer,
    Conversations,
    GroupDirectory,
    TaskModelSelection,
    TaskPlacement,
    TaskRequestTask
  }

  alias SalixIM.Provider.Voice

  @settled ~w(ready_for_review completed failed cancelled archived)
  @with_result ~w(ready_for_review completed)
  @recoverable_stalls ~w(cannot_start vm_not_ready)
  @max_title_app_graphemes 24
  @max_title_graphemes 60
  @max_summary_graphemes 160

  @doc """
  Creates a direct QCC Worker Task for `router_agent_id` in `group_id`.

  Returns:
    * `{:ok, %{"task_id" => conversation_id, "task_title" => title}}` when created
      (or recovered after an ambiguous error via `lookup_task_create_request/2`),
    * `{:fallback, reason}` only for definite pre-create refusals where no Task was
      created and Router fallback is safe,
    * `{:error, reason}` when creation outcome is indeterminate (callers must NOT
      fall back to the Router to avoid duplicate computer execution).
  """
  @spec dispatch(String.t(), String.t(), map()) ::
          {:ok, map()} | {:fallback, term()} | {:error, term()}
  def dispatch(group_id, router_agent_id, attrs)
      when is_binary(group_id) and group_id != "" and is_binary(router_agent_id) and
             router_agent_id != "" and is_map(attrs) do
    attrs = stringify(attrs)

    with {:ok, device_id} <- required_string(attrs["device_id"]),
         {:ok, call_id} <- required_string(attrs["call_id"]),
         {:ok, connect_id} <- required_string(attrs["connect_id"]),
         {:ok, delegation_id} <- required_string(attrs["delegation_id"]),
         {:ok, text} <- required_string(attrs["text"]),
         {:ok, caller_user_id} <- required_string(attrs["caller_user_id"]) do
      active_app = optional_string(attrs["active_app"])
      title = build_title(text, active_app)
      content = build_content(text, device_id, active_app)
      client_request_id = "qcc:#{connect_id}:#{call_id}:#{delegation_id}"

      metadata =
        %{
          "voice_cua_mode" => true,
          "voice_cua_device_id" => device_id,
          "computer_use" => true,
          "quick_cua_direct" => true,
          "voice_text_only" => true,
          "voice_call_id" => call_id,
          "voice_connect_id" => connect_id,
          "voice_delegation_id" => delegation_id,
          "voice_turn_seq" => 1,
          "voice_caller_user_id" => caller_user_id
        }
        |> put_present("voice_active_app", active_app)

      task_attrs = %{
        "title" => title,
        "content" => content,
        "client_request_id" => client_request_id,
        # Run inside Salix so Group default sandbox/Cloud VM/station places do not
        # hijack a computer-use Task and `apply_cua_default_model` applies the CUA default.
        "runs_on" => %{"kind" => "salix"},
        "conversation_metadata" => metadata
      }

      trusted_context = %{requester_user_id: caller_user_id}

      # Check explicit model policy BEFORE any Task reservation is made so explicit-mode
      # Groups fall back cleanly to the Router with zero reservations created.
      with :ok <- precheck_explicit_model_policy(group_id) do
        result =
          try do
            TaskPlacement.create_task_conversation(
              group_id,
              router_agent_id,
              task_attrs,
              trusted_context
            )
          catch
            kind, reason -> {:error, {kind, reason}}
          end

        case result do
          {:ok, %{"conversation" => %{"conversation_id" => id} = conv}} ->
            {:ok, %{"task_id" => id, "task_title" => optional_string(conv["title"]) || title}}

          {:ok, %{"conversation_id" => id} = conv} ->
            {:ok, %{"task_id" => id, "task_title" => optional_string(conv["title"]) || title}}

          {:error, reason} ->
            classify_dispatch_error(group_id, client_request_id, title, reason)

          other ->
            classify_dispatch_error(
              group_id,
              client_request_id,
              title,
              {:unexpected_task_create_result, other}
            )
        end
      end
    else
      _ -> {:fallback, :invalid_quick_cua_task}
    end
  end

  def dispatch(_group_id, _router_agent_id, _attrs), do: {:fallback, :invalid_quick_cua_task}

  defdelegate append_turn(group_id, task_id, router_id, attrs),
    to: ConversationServer,
    as: :append_quick_cua_turn

  def close(group_id, task_id) do
    ConversationServer.close_quick_cua_task(group_id, task_id)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Atomically cancels a direct QCC Task only if it is still `"active"`.
  Never overwrites a Task that already reached `ready_for_review`, `completed`, or `failed`.
  """
  @spec cancel(String.t(), String.t()) :: :ok
  def cancel(group_id, conversation_id)
      when is_binary(group_id) and group_id != "" and is_binary(conversation_id) and
             conversation_id != "" do
    _ = ConversationServer.cancel_quick_cua_if_active(group_id, conversation_id)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  def cancel(_group_id, _conversation_id), do: :ok

  @doc """
  Pushes the terminal settlement (`:complete`, `:fail`, or `:cancelled`) of a direct QCC
  Task to its live `CallActor` via non-blocking `Server.cast`. Never blocks `ConversationActor`.
  """
  @spec settle(map(), (-> {:ok, [map()]} | {:error, term()})) :: :ok
  def settle(conversation, recent_messages) when is_function(recent_messages, 0) do
    case build_settle_event(conversation, recent_messages) do
      nil -> :ok
      event -> deliver_event(event)
    end
  end

  def settle(_conversation, _recent_messages), do: :ok

  @doc """
  Pushes a progress (`:note`) update when a direct QCC Task's Worker appends a non-empty
  text message while active, via non-blocking `Server.cast`.
  """
  @spec report_progress(map(), map()) :: :ok
  def report_progress(conversation, message) do
    case build_progress_event(conversation, message) do
      nil -> :ok
      event -> deliver_event(event)
    end
  end

  defp build_settle_event(conversation, recent_messages) do
    case conversation do
      %{"kind" => "agent_task", "status" => status} when status in @settled ->
        if Conversations.quick_cua_task?(conversation) do
          settle_event_for_status(conversation, status, recent_messages)
        else
          nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @doc false
  def current_worker_message?(_message, nil), do: true

  def current_worker_message?(message, epoch) do
    case TaskRequestTask.source_seq(message) do
      n when is_integer(n) -> n >= epoch
      _ -> false
    end
  end

  defp build_progress_event(conversation, message)
       when is_map(conversation) and is_map(message) do
    with true <- Conversations.quick_cua_task?(conversation),
         "active" <- conversation["status"],
         true <- worker_message?(message, conversation["task_worker_agent_id"]),
         true <-
           current_worker_message?(
             message,
             get_in(conversation, ["metadata", "voice_turn_epoch"])
           ),
         summary when is_binary(summary) and summary != "" <- summarize_message(message) do
      build_event(conversation, :note, summary)
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp build_progress_event(_conversation, _message), do: nil

  defp deliver_event(%{
         call_id: call_id,
         connect_id: connect_id,
         group_id: group_id,
         op: op,
         params: params
       }) do
    Voice.notify_call(call_id, connect_id, group_id, op, params)
  end

  @doc """
  Called by `SalixIM.TaskWorkerWatch` when the Worker of a direct QCC Task stops
  without a result at `tail_seq`. Uses an atomic `message_tail_seq == tail_seq` fence
  in `ConversationActor.quick_cua_worker_stopped/2`. Returns:
    * `:ok` when the Task transitioned to `"failed"` (settlement pushes `:fail`),
    * `:unchanged` when already terminal or not applicable,
    * `:error` when the Task is still `"active"` (stale `tail_seq`) or the update failed,
      so `TaskWorkerWatch` runs `retry_later` and re-reads the latest state.
  """
  @spec stopped(pid(), map(), term(), non_neg_integer()) :: :ok | :unchanged | :error
  def stopped(owner, conversation, reason, tail_seq)
      when is_pid(owner) and is_integer(tail_seq) do
    if Conversations.quick_cua_task?(conversation) and
         to_string(reason) not in @recoverable_stalls do
      case ConversationActor.quick_cua_worker_stopped(owner, tail_seq) do
        {:ok, "failed"} ->
          :ok

        {:ok, "active"} ->
          :error

        {:ok, _terminal} ->
          :unchanged

        {:error, _reason} ->
          :error
      end
    else
      :unchanged
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  def stopped(_owner, _conversation, _reason, _tail_seq), do: :unchanged

  # ---- Dispatch error classification (P1-4) ----

  defp precheck_explicit_model_policy(group_id) do
    case GroupDirectory.get_group(group_id) do
      {:ok, group} ->
        case TaskModelSelection.validate_explicit(group, %{}) do
          :ok -> :ok
          {:error, _reason} -> {:fallback, :explicit_model_required}
        end

      {:error, reason} ->
        {:fallback, {:group, reason}}
    end
  end

  defp classify_dispatch_error(group_id, client_request_id, title, reason) do
    if definite_pre_create_refusal?(reason) do
      {:fallback, reason}
    else
      case safe_lookup_create_request(group_id, client_request_id) do
        {:ok, %{"disposition" => "created", "conversation_id" => id}}
        when is_binary(id) and id != "" ->
          {:ok, %{"task_id" => id, "task_title" => title}}

        _other ->
          # Indeterminate outcome (e.g. timeout, exit, reserved_task_unavailable, or
          # unexpected storage error): never fall back to the Router.
          {:error, reason}
      end
    end
  end

  defp safe_lookup_create_request(group_id, client_request_id) do
    ConversationServer.lookup_task_create_request(group_id, client_request_id)
  rescue
    _ -> {:error, :lookup_failed}
  catch
    :exit, _ -> {:error, :lookup_failed}
  end

  defp definite_pre_create_refusal?(:invalid_quick_cua_task), do: true
  defp definite_pre_create_refusal?(:invalid_requester_parameter), do: true
  defp definite_pre_create_refusal?(:task_worker_required), do: true
  defp definite_pre_create_refusal?(:explicit_model_required), do: true
  defp definite_pre_create_refusal?({:explicit_model_required, _}), do: true
  defp definite_pre_create_refusal?({:task_worker, _}), do: true
  defp definite_pre_create_refusal?({:runs_on, _, _}), do: true
  defp definite_pre_create_refusal?({:model, _}), do: true
  defp definite_pre_create_refusal?({:bound_runs_on, _}), do: true
  defp definite_pre_create_refusal?({:bound_model, _}), do: true
  defp definite_pre_create_refusal?({:group, _}), do: true
  defp definite_pre_create_refusal?({:agent, _}), do: true
  defp definite_pre_create_refusal?(_other), do: false

  # ---- Direct QCC Worker voice.present_file authorization ----

  @doc """
  Authorizes an active direct QCC Worker to call `voice.present_file` strictly for its own
  bound `call_id`, `connect_id`, and `device_id` (server-fact fail-closed).
  """
  @spec authorize_present_file(map(), map(), String.t() | nil, map()) ::
          {:ok,
           %{
             call_id: String.t(),
             connect_id: String.t(),
             device_id: String.t(),
             caller_user_id: String.t()
           }}
          | :error
  def authorize_present_file(
        %{agent: %{"role" => "worker"}, group_id: group_id, agent_id: agent_id},
        tool_context,
        connect_id,
        params
      )
      when is_binary(group_id) and group_id != "" and is_binary(agent_id) and agent_id != "" and
             is_map(tool_context) and is_map(params) do
    authorize_present_file_worker(group_id, agent_id, tool_context, connect_id, params)
  end

  def authorize_present_file(_scope, _tool_context, _connect_id, _params), do: :error

  @doc false
  def authorize_present_file_for_agent(group_id, agent_id, tool_context, connect_id, params)
      when is_binary(group_id) and group_id != "" and is_binary(agent_id) and agent_id != "" and
             is_map(tool_context) and is_map(params) do
    case GroupDirectory.get_agent(agent_id) do
      {:ok, %{"role" => "worker", "group_id" => ^group_id}} ->
        authorize_present_file_worker(group_id, agent_id, tool_context, connect_id, params)

      _ ->
        :error
    end
  end

  def authorize_present_file_for_agent(_group_id, _agent_id, _ctx, _connect_id, _params),
    do: :error

  @doc """
  Returns the scoped `voice.present_file` discovery grant for an active direct QCC Worker
  Task, or `[]` for all other agents/Tasks. Used by `SalixIM.Provider` so `im_router`
  exposes ONLY `voice.present_file` and the bound `voice` connect to the active QCC Worker.
  """
  @spec discovery_requests(map(), map() | nil) :: [map()]
  def discovery_requests(
        %{agent: %{"role" => "worker"}, group_id: group_id, agent_id: agent_id},
        tool_context
      )
      when is_binary(group_id) and group_id != "" and is_binary(agent_id) and agent_id != "" and
             is_map(tool_context) do
    case active_qcc_worker_binding(group_id, agent_id, tool_context) do
      {:ok, %{call_id: call_id, connect_id: connect_id, device_id: device_id}} ->
        [
          %{
            "provider" => "voice",
            "connect_id" => connect_id,
            "api" => "voice.present_file",
            "params" => %{"call_id" => call_id, "device_id" => device_id}
          }
        ]

      :error ->
        []
    end
  end

  def discovery_requests(_scope, _tool_context), do: []

  defp active_qcc_worker_binding(group_id, agent_id, tool_context) do
    origin = SalixStore.ActingPerson.origin(tool_context) || %{}

    with "internal" <- origin["provider"],
         "agent_task" <- origin["conversation_kind"],
         ^group_id <- origin["agent_group_id"],
         conv_id when is_binary(conv_id) and conv_id != "" <- origin["conversation_id"],
         {:ok, task} <- Conversations.get_group_conversation_record(group_id, conv_id),
         "agent_task" <- task["kind"],
         "active" <- task["status"],
         true <- Conversations.quick_cua_task?(task),
         ^agent_id <- task["task_worker_agent_id"],
         meta when is_map(meta) <- task["metadata"],
         {:ok, bound_call_id} <- required_string(meta["voice_call_id"]),
         {:ok, bound_connect_id} <- required_string(meta["voice_connect_id"]),
         {:ok, bound_device_id} <- required_string(meta["voice_cua_device_id"]),
         {:ok, caller_user_id} <- required_string(meta["voice_caller_user_id"]) do
      {:ok,
       %{
         call_id: bound_call_id,
         connect_id: bound_connect_id,
         device_id: bound_device_id,
         caller_user_id: caller_user_id
       }}
    else
      _ -> :error
    end
  end

  defp authorize_present_file_worker(group_id, agent_id, tool_context, connect_id, params) do
    with {:ok,
          %{
            call_id: bound_call_id,
            connect_id: bound_connect_id,
            device_id: bound_device_id
          } = binding} <- active_qcc_worker_binding(group_id, agent_id, tool_context),
         true <- connect_id in [nil, "", bound_connect_id],
         {:ok, req_device_id} <- required_string(params["device_id"]),
         true <- req_device_id == bound_device_id,
         true <- optional_string(params["call_id"]) in [nil, bound_call_id] do
      {:ok, binding}
    else
      _ -> :error
    end
  end

  # ---- Settlement & event building ----

  defp settle_event_for_status(conversation, status, recent_messages)
       when status in @with_result do
    summary = latest_worker_summary(conversation, recent_messages) || "Done."
    build_event(conversation, :complete, summary)
  end

  defp settle_event_for_status(conversation, "failed", recent_messages) do
    summary = latest_worker_summary(conversation, recent_messages, true) || "Couldn't finish."
    build_event(conversation, :fail, summary)
  end

  defp settle_event_for_status(conversation, "cancelled", _recent_messages) do
    build_event(conversation, :cancelled, nil)
  end

  defp settle_event_for_status(_conversation, _archived, _recent_messages), do: nil

  defp build_event(conversation, op, text) do
    meta = conversation["metadata"] || %{}
    call_id = meta["voice_call_id"]
    connect_id = meta["voice_connect_id"]
    group_id = conversation["agent_group_id"]
    delegation_id = meta["voice_delegation_id"]
    task_id = conversation["conversation_id"]

    if is_binary(call_id) and call_id != "" and is_binary(connect_id) and connect_id != "" and
         is_binary(group_id) and group_id != "" do
      params =
        %{}
        |> put_present("text", text)
        |> put_present("task_id", task_id)
        |> put_present("delegation_id", delegation_id)
        |> put_present("turn_seq", meta["voice_turn_seq"])

      %{
        call_id: call_id,
        connect_id: connect_id,
        group_id: group_id,
        op: op,
        params: params
      }
    else
      nil
    end
  end

  defp latest_worker_summary(conversation, recent_messages, failed? \\ false) do
    worker = conversation["task_worker_agent_id"]

    case recent_messages.() do
      {:ok, messages} when is_list(messages) ->
        epoch =
          messages
          |> Enum.reject(fn m ->
            m["agent_id"] == worker or TaskRequestTask.non_reply_notice?(m)
          end)
          |> Enum.map(&(&1["seq"] || 0))
          |> Enum.max(fn -> 0 end)

        messages
        |> Enum.filter(fn m ->
          (m["seq"] || 0) > epoch and
            worker_message?(m, worker) and
            current_worker_message?(m, get_in(conversation, ["metadata", "voice_turn_epoch"])) and
            (not failed? or get_in(m, ["metadata", "worker_task_failure"]) == true)
        end)
        |> Enum.max_by(&(&1["seq"] || 0), fn -> nil end)
        |> summarize_message()

      _ ->
        nil
    end
  end

  defp worker_message?(%{"actor_type" => "agent", "agent_id" => worker} = message, worker)
       when is_binary(worker) and worker != "" do
    not TaskRequestTask.non_reply_notice?(message) and
      not ConversationMilestone.only_milestones?(message["content"])
  end

  defp worker_message?(_message, _worker), do: false

  defp summarize_message(%{"content" => content}) do
    content
    |> ConversationMessage.text_content()
    |> first_line(@max_summary_graphemes)
  end

  defp summarize_message(_), do: nil

  defp build_title(text, active_app) do
    single =
      text
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    app =
      case active_app do
        value when is_binary(value) ->
          value
          |> String.replace(~r/\s+/u, " ")
          |> String.trim()

        _ ->
          nil
      end

    cjk? = Regex.match?(~r/[\x{3040}-\x{30FF}\x{3400}-\x{9FFF}\x{AC00}-\x{D7AF}]/u, single)
    action = classify_title_action(single, cjk?)

    title =
      if is_binary(app) and app != "" and action not in ["打开应用", "Open"] do
        bounded_app = truncate_graphemes(app, @max_title_app_graphemes)
        label = action || if(cjk?, do: "电脑操作", else: "Control")
        "#{bounded_app} · #{label}"
      else
        case action do
          nil -> if(cjk?, do: "电脑操控", else: "Desktop Control")
          label -> if(cjk?, do: "电脑 · #{label}", else: "Desktop · #{label}")
        end
      end

    truncate_graphemes(title, @max_title_graphemes)
  end

  defp classify_title_action(text, cjk?) do
    cleaned =
      Regex.replace(
        ~r/(?:不要|别|勿|无需|不用)(?:直接)?(?:回复|发消息|发送|发给|发邮件)|\b(?:don't|do\s+not|never)\s+(?:reply|send)\b/iu,
        text,
        " "
      )

    cond do
      Regex.match?(~r/\b(?:reply|send|message)\b|回复|发消息|发送|发给|发邮件/iu, cleaned) ->
        if(cjk?, do: "回复消息", else: "Reply")

      Regex.match?(~r/\b(?:search|find|look\s+up|check|inspect)\b|查|找|搜索|看看|检查/iu, cleaned) ->
        if(cjk?, do: "查看内容", else: "Check")

      Regex.match?(~r/\b(?:open|switch|launch)\b|打开|切到|切回|切换/iu, cleaned) ->
        if(cjk?, do: "打开应用", else: "Open")

      Regex.match?(~r/\b(?:write|edit|draft|fill|type)\b|写|改|编辑|草稿|填|输入/iu, cleaned) ->
        if(cjk?, do: "编辑内容", else: "Edit")

      Regex.match?(~r/\b(?:scroll|read|summarize|summary)\b|翻|滚|总结|读|浏览/iu, cleaned) ->
        if(cjk?, do: "浏览内容", else: "Review")

      Regex.match?(~r/\b(?:click|select|tap|point)\b|点|选/iu, cleaned) ->
        if(cjk?, do: "界面操作", else: "Interact")

      true ->
        nil
    end
  end

  defp build_content(text, device_id, active_app) do
    context =
      %{"device_id" => device_id}
      |> put_present(
        "fallback",
        if(is_binary(active_app) and active_app != "", do: %{"active_app" => active_app})
      )
      |> Jason.encode!(escape: :javascript_safe)

    """
    Quick Control Computer context: #{context}

    #{text}

    If the user answers a clarifying question, carry out the action they clarified.
    If the user cancels, only corrects a slip, or gives no actionable request, reply briefly to confirm and stop.
    If the requested app is unclear, ask which app to use. In either case, do not click, press keys, or type.
    Use `env.computer_use` on `device_id` directly. Skip `device.list` and `action="help"`, and omit `environment`.
    `fallback.active_app` only records which app had focus when the user spoke.
    If the user names a target app or asks to open or switch to one, ignore `fallback.active_app`.
    Call `env.computer_use(action="get_app_state", args={app: "<target app>"})` directly with the requested app name.
    Use the target app's snapshot for its actions. Never redirect them to the previous window.
    Only use `get_app_state` on `fallback.active_app` if present and the request concerns the current window or names no other app.
    Batch deterministic UI steps into one `action="actions"` call (up to 20 steps). Skip unnecessary intermediate screenshots.
    When finished, reply with one short plain sentence summarizing the outcome.
    """
    |> String.trim()
  end

  defp first_line(text, limit) when is_binary(text) do
    text
    |> String.split(~r/\r?\n/u)
    |> Enum.map(&String.trim/1)
    |> Enum.find(&(&1 != ""))
    |> case do
      nil -> nil
      line -> truncate_graphemes(line, limit)
    end
  end

  defp first_line(_, _limit), do: nil

  defp truncate_graphemes(text, limit) when is_binary(text) do
    if String.length(text) <= limit do
      text
    else
      String.slice(text, 0, limit - 1) <> "…"
    end
  end

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp required_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> :error
      trimmed -> {:ok, trimmed}
    end
  end

  defp required_string(_), do: :error

  defp optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp optional_string(_), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, ""), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
