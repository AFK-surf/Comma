defmodule SalixIM.QuickCuaTask do
  @moduledoc """
  Single-hop Quick Control Computer Worker Task (`SalixIM.Conversations.quick_cua_task?/1`).

  A text-only QCC call with a target `device_id` and authenticated `caller_user_id`
  dispatches a Worker Task directly via `SalixIM.TaskPlacement.create_task_conversation/4`,
  skipping the Router on both ingress and settlement:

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
      title = build_title(text)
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

  defp build_progress_event(conversation, message)
       when is_map(conversation) and is_map(message) do
    with true <- Conversations.quick_cua_task?(conversation),
         "active" <- conversation["status"],
         true <- worker_message?(message, conversation["task_worker_agent_id"]),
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

  # ---- Settlement & event building ----

  defp settle_event_for_status(conversation, status, recent_messages)
       when status in @with_result do
    summary = latest_worker_summary(conversation, recent_messages) || "Done."
    build_event(conversation, :complete, summary)
  end

  defp settle_event_for_status(conversation, "failed", recent_messages) do
    summary = latest_worker_summary(conversation, recent_messages) || "Couldn't finish."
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

  defp latest_worker_summary(conversation, recent_messages) do
    worker = conversation["task_worker_agent_id"]

    case recent_messages.() do
      {:ok, messages} when is_list(messages) ->
        messages
        |> Enum.filter(&worker_message?(&1, worker))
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

  defp build_title(text) do
    single =
      text
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    truncate_graphemes(single, @max_title_graphemes)
  end

  defp build_content(text, device_id, active_app) do
    context =
      %{"device_id" => device_id}
      |> put_present("active_app", active_app)
      |> Jason.encode!()

    """
    Quick Control Computer context: #{context}

    #{text}

    Use `env.computer_use` on the named device to complete this request. If `active_app` is present, target it directly with `get_app_state` before listing apps. When finished, reply with one short plain sentence summarizing the outcome.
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
