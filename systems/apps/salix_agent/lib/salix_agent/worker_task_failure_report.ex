defmodule SalixAgent.WorkerTaskFailureReport do
  @moduledoc """
  Reports to a Task that its Worker stopped without a result.

  The kernel's runtime failure notice (`Session.Loop.guardNotice`) answers only
  a human source: its reply targets (`RoundQuery.replyTargets`) cover a person
  in a Comma chat or an IM provider. A Worker whose input is a Task message
  from its Router therefore stopped silently after a final model failure or a
  guard park. On staging on 2026-10-08 the Worker "Atlas" stopped this way six
  times, and its Router saw the failures only when it read the Task.

  A model call that ended without a response (its job died, or the request
  time limit killed it) is a model failure too. No round reports it, so its
  owner asks for the report (`SalixAgent.Round.report_lost_call/3`).

  After such a stop, when the input that started the activation came from an
  `agent_task` Conversation, this sends one message to that Conversation
  through the ordinary `im_api.internal.send_message` dispatch. A Worker report
  wakes the Router like any other. Sources the kernel answers itself are left
  to the kernel. The send is best effort: a failure is logged and changes
  nothing else.
  """

  require Logger

  alias SalixAgent.{GuardFailureReply, InternalSession, SessionToolDispatch}

  @send "im_api.internal.send_message"

  @doc """
  Send the report for `reason` (`:model` or `:guard`) when the activation's
  input came from a Task Conversation. `source_ids` are the activation's
  source ids, read before the failure acknowledged them. `detail` is the model
  failure or guard metadata, or nil.
  """
  @spec maybe_send(term(), map() | nil, map(), [String.t()], :model | :guard, map() | nil) ::
          :sent | :skipped | :failed
  def maybe_send(session, config, runtime_context, source_ids, reason, detail \\ nil) do
    case task_origin(session, source_ids) do
      # A Router reads Task messages too; its failures stay with its own sources.
      {source_id, origin_idx, %{"conversation_id" => conversation_id} = origin}
      when is_map(config) and config.role == "worker" ->
        if suppress_after_reply?(session, reason, detail, origin_idx, conversation_id) do
          :skipped
        else
          sent =
            send_report(
              session,
              config,
              runtime_context,
              source_ids,
              source_id,
              origin,
              conversation_id,
              text(reason, detail, loop_state(origin, conversation_id)),
              failure_detail(reason, detail)
            )

          log_model_stop(reason, detail, session, origin, conversation_id, sent)

          # Counted when the Task was told, as a station's and a sandbox's are.
          if sent == :sent do
            SystemsRuntime.Telemetry.execute([:salix, :task, :interrupted], %{count: 1}, %{
              kind: :worker,
              reason: interruption(reason, detail)
            })
          end

          sent
        end

      _ ->
        :skipped
    end
  rescue
    error ->
      Logger.warning("worker_task_failure_report_failed reason=#{inspect(error.__struct__)}")
      :failed
  end

  defp send_report(
         session,
         config,
         runtime_context,
         source_ids,
         source_id,
         origin,
         cid,
         text,
         detail
       ) do
    session_id = InternalSession.session_id(session)

    ctx =
      session
      |> GuardFailureReply.context(config, runtime_context, %{
        "source_message_ids" => source_ids,
        "trusted_origin" => origin
      })
      |> SalixAgent.ToolCallProvenance.act_for(origin, source_id)
      # The Task's message is marked as the report it is (`worker_task_failure`):
      # a Task that goes into review by itself takes it for no result.
      |> Map.put(:worker_task_failure, true)
      |> Map.put(:worker_task_failure_detail, detail)

    call = %{
      id: "worker-task-failure:#{session_id}:#{SystemsRuntime.Proc.unique_integer([:positive])}",
      name: "call",
      args: %{
        "tool" => @send,
        "params" => %{
          "connect_id" => "internal",
          "conversation_id" => cid,
          "content" => [%{"type" => "text", "text" => text}]
        }
      }
    }

    # Synchronous: a report that finished later would wake the stopped session.
    case SessionToolDispatch.execute([call], ctx) do
      [%{status: "completed"}] ->
        :sent

      results ->
        Logger.warning(
          "worker_task_failure_report_refused session_id=#{session_id} " <>
            "status=#{inspect(Enum.map(results, & &1[:status]))}"
        )

        :failed
    end
  end

  # One line per Worker stopped by a model failure: the Worker's session is
  # deleted with its Task, and the report holds only its message. The model's
  # error class is `model_error_class`: the production formatter keeps
  # `error_class` for its own closed list. The provider's answer is logged as
  # its structured error fields when it has them, else as its first 300
  # characters, with credentials and payload fields redacted (`CommaLog.Crash`).
  # A log that cannot be written changes nothing else.
  defp log_model_stop(:model, detail, session, origin, conversation_id, sent) do
    detail = if is_map(detail), do: detail, else: %{}
    funding = field(detail, :funding)
    category = text_field(detail, :category)
    status = integer_field(detail, :status)
    error_class = text_field(detail, :error_class)
    reason = text_field(detail, :reason)
    answer = answer(detail)

    Logger.warning(
      "worker_task_model_stop category=#{category} status=#{status} " <>
        "model_error_class=#{error_class} reason=#{reason}",
      [
        event: "worker_task_model_stop",
        component: "salix_agent",
        session_id: InternalSession.session_id(session),
        conversation_id: conversation_id,
        group_id: origin["agent_group_id"],
        provider: text_field(detail, :provider),
        category: category,
        http_status: status,
        provider_status: text_field(detail, :provider_status),
        model_error_class: error_class,
        reason: reason,
        message: redacted(field(detail, :message), 200),
        funding_source: if(is_map(funding), do: text_field(funding, :source)),
        report: sent
      ] ++ answer
    )
  rescue
    _ -> :ok
  end

  defp log_model_stop(_reason, _detail, _session, _origin, _conversation_id, _sent), do: :ok

  defp answer(detail) do
    body =
      Enum.find([field(detail, :body), field(detail, :details)], fn value ->
        value not in [nil, ""]
      end)

    case provider_error(body) do
      %{} = error ->
        [
          provider_error_type: redacted(error["type"], 100),
          provider_error_code: redacted(error["code"], 100),
          provider_error_message: redacted(error["message"], 300)
        ]

      nil ->
        [body_bytes: if(is_binary(body), do: byte_size(body)), body_preview: redacted(body, 300)]
    end
  end

  # `{"error": {...}}` or `{"type": "error", "error": {...}}`, as a provider
  # sends it, from the body text or from its decoded map.
  defp provider_error(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> provider_error(decoded)
      _ -> nil
    end
  end

  defp provider_error(%{"error" => %{} = error}), do: error
  defp provider_error(%{"error" => error}) when is_binary(error), do: %{"message" => error}
  defp provider_error(_body), do: nil

  defp redacted(nil, _limit), do: nil

  defp redacted(value, limit) when is_binary(value) do
    value
    |> String.replace_invalid()
    |> String.slice(0, limit)
    |> CommaLog.Crash.reason()
  end

  defp redacted(value, limit) when is_number(value) or is_atom(value),
    do: value |> to_string() |> redacted(limit)

  defp redacted(value, limit),
    do: value |> inspect(limit: 20, printable_limit: limit) |> redacted(limit)

  defp text_field(map, key) do
    case field(map, key) do
      value when is_binary(value) -> String.slice(value, 0, 100)
      value when is_atom(value) and not is_nil(value) -> Atom.to_string(value)
      _ -> nil
    end
  end

  defp integer_field(map, key) do
    case field(map, key) do
      value when is_integer(value) -> value
      _ -> nil
    end
  end

  # The last Task message among the activation's sources, acknowledged or not.
  defp task_origin(session, source_ids) when is_list(source_ids) and source_ids != [] do
    session
    |> InternalSession.get(:messages)
    |> List.wrap()
    |> Enum.with_index()
    |> Enum.filter(fn {message, _idx} ->
      field(message, :role) == "user" and field(message, :source_message_id) in source_ids
    end)
    |> Enum.map(fn {message, idx} ->
      {field(message, :source_message_id), idx, field(message, :trusted_origin)}
    end)
    |> Enum.filter(fn {_id, _idx, origin} ->
      is_map(origin) and origin["provider"] == "internal" and
        origin["conversation_kind"] == "agent_task" and is_binary(origin["conversation_id"]) and
        origin["conversation_id"] != ""
    end)
    |> List.last()
  end

  defp task_origin(_session, _source_ids), do: nil

  # A Worker that already sent a visible (non-milestone-only) reply to its Task
  # after the triggering input and then stopped calling tools without `end_turn`
  # (`runaway_guard_parked`) did not stop without a result. Tool-loop guards
  # (`repeated_tool_result_parked`, `input_round_budget_parked`) and `:model`
  # stops still report even after an interim progress update.
  defp suppress_after_reply?(session, :guard, detail, origin_idx, conversation_id) do
    runaway_guard?(detail) and
      replied_to_task_since?(session, origin_idx, conversation_id)
  end

  defp suppress_after_reply?(_session, _reason, _detail, _origin_idx, _conversation_id),
    do: false

  defp runaway_guard?(nil), do: true
  defp runaway_guard?(%{} = detail), do: field(detail, :guard) in [nil, "runaway_guard_parked"]
  defp runaway_guard?(_detail), do: false

  defp replied_to_task_since?(session, origin_idx, conversation_id) do
    tail =
      session
      |> InternalSession.get(:messages)
      |> List.wrap()
      |> Enum.drop(origin_idx + 1)

    completed_ids =
      tail
      |> Enum.map(&completed_tool_call_id/1)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    if MapSet.size(completed_ids) == 0 do
      false
    else
      Enum.any?(tail, fn message ->
        field(message, :role) == "assistant" and
          message
          |> field(:tool_calls)
          |> List.wrap()
          |> Enum.any?(&completed_task_reply_call?(&1, completed_ids, conversation_id))
      end)
    end
  end

  # Recognizes both synchronous `role: "tool"` completions and async-window
  # `role: "runtime"` `tool_call_completed` notifications.
  defp completed_tool_call_id(message) do
    case field(message, :role) do
      "tool" ->
        if successful_tool_fields?(message),
          do: field(message, :tool_call_id) || field(message, :tool_use_id)

      "runtime" ->
        if field(message, :type) == "tool_call_completed" do
          refs = decode_map(field(message, :source_refs)) || decode_map(field(message, :content))

          if is_map(refs) and successful_tool_fields?(refs),
            do: field(refs, :tool_call_id)
        end

      _ ->
        nil
    end
  end

  defp successful_tool_fields?(fields) do
    field(fields, :error) != true and
      field(fields, :status) in ["completed", "success"] and
      blank?(field(fields, :error_class)) and
      blank?(field(fields, :error_message)) and
      blank?(field(fields, :guidance_reason))
  end

  defp completed_task_reply_call?(call, completed_ids, conversation_id) when is_map(call) do
    call_id = field(call, :id)

    is_binary(call_id) and MapSet.member?(completed_ids, call_id) and
      case extract_send_params(call) do
        {:ok, params} ->
          field(params, :conversation_id) == conversation_id and
            visible_task_content?(field(params, :content))

        :error ->
          false
      end
  end

  defp completed_task_reply_call?(_call, _completed_ids, _conversation_id), do: false

  defp extract_send_params(call) do
    name = field(call, :name)
    args = decode_map(field(call, :args))

    cond do
      name == @send and is_map(args) ->
        {:ok, args}

      name == "call" and is_map(args) and field(args, :tool) == @send ->
        case decode_map(field(args, :params)) do
          %{} = params -> {:ok, params}
          _ -> :error
        end

      name == "end_turn" and is_map(args) ->
        reply = decode_map(field(args, :reply))

        if is_map(reply) and field(reply, :tool) == @send do
          case decode_map(field(reply, :params)) do
            %{} = params -> {:ok, params}
            _ -> :error
          end
        else
          :error
        end

      true ->
        :error
    end
  end

  defp visible_task_content?(content) when is_binary(content), do: String.trim(content) != ""

  defp visible_task_content?(content) when is_list(content),
    do: Enum.any?(content, &visible_content_block?/1)

  defp visible_task_content?(_content), do: false

  defp visible_content_block?(%{} = block) do
    case field(block, :type) do
      "milestone" ->
        false

      "text" ->
        text = field(block, :text)
        is_binary(text) and String.trim(text) != ""

      type when is_binary(type) ->
        String.trim(type) != ""

      _ ->
        false
    end
  end

  defp visible_content_block?(_block), do: false

  defp decode_map(%{} = map), do: map

  defp decode_map(raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = map} -> map
      _ -> nil
    end
  end

  defp decode_map(_other), do: nil

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  @billing_stops ~w(model_unavailable quota_exhausted provider_quota_exhausted
                    subscription_authentication_required
                    insufficient_credits account_inactive missing_account)

  @idle " Nothing more will happen on this Task until it receives a new message."

  @doc false
  def failure_detail(:guard, detail) do
    guard = if is_map(detail), do: detail["guard"] || detail[:guard]
    base = %{"reason" => "guard_parked"}

    if is_binary(guard) and guard != "",
      do: Map.put(base, "guard", guard),
      else: base
  end

  def failure_detail(:model, %{} = detail) do
    billing_reason = field(detail, :reason)

    if field(detail, :error_class) == "billing_unavailable" and billing_reason in @billing_stops do
      base = %{"reason" => billing_reason}

      case billing_reason do
        "quota_exhausted" ->
          funding = field(detail, :funding)

          case if(is_map(funding), do: field(funding, :reset_at)) do
            reset_at when is_integer(reset_at) -> Map.put(base, "reset_at", reset_at)
            _ -> base
          end

        "model_unavailable" ->
          if field(detail, :pay_per_use_required) == true,
            do: Map.put(base, "pay_per_use_required", true),
            else: base

        _ ->
          base
      end
    else
      model_failure_detail(detail)
    end
  end

  def failure_detail(:model, _detail), do: %{"reason" => "model_failed"}

  defp model_failure_detail(detail) do
    status = integer_field(detail, :status)

    valid_status =
      if is_integer(status) and status >= 100 and status <= 599, do: status, else: nil

    category = text_field(detail, :category)

    cause =
      case detail["message"] || detail[:message] do
        msg when is_binary(msg) and msg != "" -> redacted(msg, 200)
        _ -> nil
      end

    reason =
      cond do
        valid_status == 429 or category == "rate_limit" or
            (valid_status == nil and is_binary(cause) and Regex.match?(~r/\bHTTP\s+429\b/i, cause)) ->
          "rate_limit"

        is_binary(cause) and String.contains?(cause, "the model was still producing output") ->
          "timeout_producing"

        category == "timeout" or
            (is_binary(cause) and String.contains?(cause, "the model did not answer in time")) ->
          "timeout"

        true ->
          "model_failed"
      end

    %{"reason" => reason}
    |> then(fn map ->
      if valid_status != nil, do: Map.put(map, "http_status", valid_status), else: map
    end)
    |> then(fn map ->
      if is_binary(cause) and cause != "", do: Map.put(map, "cause", cause), else: map
    end)
  end

  # Why the work was cut, for `salix.tasks.interrupted.total`.
  defp interruption(:guard, _detail), do: :guard_parked

  defp interruption(:model, %{} = detail) do
    if field(detail, :error_class) == "billing_unavailable" and
         field(detail, :reason) in @billing_stops,
       do: :billing,
       else: :model_failed
  end

  defp interruption(:model, _detail), do: :model_failed

  # A billing stop (`SalixAgent.AccountPool`, `SalixAgent.LLM.Error`,
  # `SalixAgent.BillingAvailability`) is not a provider outage: a retry fails
  # the same way. The report names the reason and what changes the outcome, as
  # the kernel's notice to a person does (`SalixVerifiedKernel.Session.Loop` `notice_text`),
  # so the Router neither retries nor tells people the provider is down
  # (HyperShell, 2026-11-18).
  defp text(:model, %{} = detail, loop_state) do
    reason = field(detail, :reason)

    case field(detail, :error_class) do
      "billing_unavailable" when reason in @billing_stops ->
        "I stopped without a result: this Task cannot run (#{reason}" <>
          body(detail) <>
          "). This is not a temporary provider failure. " <> remedy(reason, detail, loop_state)

      _ ->
        generic(detail)
    end
  end

  defp text(:model, detail, _loop_state), do: generic(detail)

  defp text(:guard, _detail, _loop_state) do
    "I stopped without a result: the runtime ended this execution because my responses stopped making progress. " <>
      "Nothing more will happen on this Task until it receives a new message."
  end

  defp generic(detail) do
    "I stopped without a result: the model service could not continue this request" <>
      cause(detail) <> "." <> @idle
  end

  @verify_goal "If this conversation's original request is not already in your context, read this Task with im_api.internal.read_conversation first; never infer its goal from unrelated messages or notices. "

  @replace_loop_warning "If you create a replacement Loop Task, end this old Task so two Loops do not run. "

  # Only the workspace's API keys serve the model, and the choice does not
  # let them (`SalixAgent.AccountPool`). Paying with a member's own key needs
  # their consent, so the Router asks before it allows pay-per-use.
  defp remedy("model_unavailable", %{"pay_per_use_required" => true}, loop_state) do
    replace_warning = if loop_state, do: @replace_loop_warning, else: ""

    tail =
      if loop_state,
        do:
          "Otherwise tell the requester that an admin can turn on Allow pay-per-use (API keys) for this model in Settings > Model & API. " <>
            loop_tail(loop_state),
        else:
          "Otherwise mark this Task failed and tell the requester that an admin can turn on " <>
            "Allow pay-per-use (API keys) for this model in Settings > Model & API." <> @idle

    "Only this workspace's own pay-per-use API keys serve this model, and this Task's model choice " <>
      "does not allow pay-per-use, so every retry with it fails. " <>
      @verify_goal <>
      "Ask the requester whether their API key may pay for this Task. Only after they agree, switch this Task in place " <>
      "with im_api.internal.task.update using the same model and allow_paid true (or a model agent.models " <>
      "lists as served by a subscription); create a replacement Task only if switching in place is not supported for this Task. " <>
      replace_warning <>
      tail
  end

  # Leaving out the model does not avoid the stop: the swarm's or org's
  # default Task model may be the same model no account serves.
  defp remedy("model_unavailable", _detail, loop_state) do
    replace_warning = if loop_state, do: @replace_loop_warning, else: ""

    tail =
      if loop_state,
        do:
          "Otherwise tell the requester that an admin must enable an account that serves the model or change the default Task model. " <>
            loop_tail(loop_state),
        else:
          "Otherwise mark this Task failed and tell the requester " <>
            "that an admin must enable an account that serves the model or change the default Task model." <>
            @idle

    "No enabled account of this workspace serves this model, so every retry with it fails. " <>
      @verify_goal <>
      "Call agent.models and switch this Task in place with im_api.internal.task.update using a model it lists or its platform model " <>
      "({\"kind\":\"platform\",\"tier\":\"worker\"}) only after confirming this Task's goal (create a replacement Task only if switching in place is not supported and it can be recreated). " <>
      "Leaving out the model may run the default Task model, " <>
      "which can be the same unserved model. " <>
      replace_warning <>
      tail
  end

  defp remedy("quota_exhausted", detail, loop_state) do
    reset =
      case get_in(detail, ["funding", "reset_at"]) do
        seconds when is_integer(seconds) ->
          " It resets at " <>
            (seconds |> DateTime.from_unix!() |> DateTime.to_iso8601()) <> "."

        _ ->
          " It resets on its own."
      end

    replace_warning = if loop_state, do: " " <> @replace_loop_warning, else: ""
    tail = if loop_state, do: loop_tail(loop_state), else: @idle

    "The workspace's own subscription for this model has reached its usage limit." <>
      reset <>
      " " <>
      @verify_goal <>
      "Switch this Task in place with im_api.internal.task.update to another model that agent.models lists only after confirming this Task's goal (create a replacement Task only if switching in place is not supported), or send this Task a message after the reset." <>
      replace_warning <>
      tail
  end

  defp remedy("provider_quota_exhausted", _detail, loop_state) do
    replace_warning = if loop_state, do: @replace_loop_warning, else: ""

    tail =
      if loop_state,
        do: "or tell the requester to add funds with that provider. " <> loop_tail(loop_state),
        else:
          "or mark this Task failed and tell the requester to add funds with that provider." <>
            @idle

    "The provider account behind the workspace's own API key or subscription has run out, " <>
      "and Comma credits do not cover it; it does not refill by itself. " <>
      @verify_goal <>
      "Switch this Task in place with im_api.internal.task.update to another model that agent.models lists only after confirming this Task's goal (create a replacement Task only if switching in place is not supported), " <>
      replace_warning <>
      tail
  end

  defp remedy("subscription_authentication_required", _detail, nil) do
    "The workspace's own subscription for this model needs reauthorization before it can run again, " <>
      "so every retry with it fails until it is reauthorized. " <>
      @verify_goal <>
      "Switch this Task in place with im_api.internal.task.update to another model that agent.models lists only after confirming this Task's goal (create a replacement Task only if switching in place is not supported), " <>
      "or mark this Task failed and tell the requester to reauthorize this subscription in Settings > Model & API." <>
      @idle
  end

  defp remedy("subscription_authentication_required", _detail, loop_state) do
    "The workspace's own subscription for this model needs reauthorization before it can run again, " <>
      "so every retry with it fails until it is reauthorized. " <>
      @verify_goal <>
      "Switch this Task in place with im_api.internal.task.update to another model that agent.models lists only after confirming this Task's goal (create a replacement Task only if switching in place is not supported), " <>
      "or tell the requester to reauthorize this subscription in Settings > Model & API. " <>
      @replace_loop_warning <>
      " " <>
      loop_tail(loop_state)
  end

  # Comma credits or the billing account (`SalixAgent.BillingAvailability`):
  # another model or a wait does not help.
  defp remedy(_denial, _detail, nil) do
    "The workspace's Comma credits or billing account cannot pay for this request; another model or a wait " <>
      "does not change that. Mark this Task failed and tell the requester to add credits or have an admin " <>
      "check the billing account." <> @idle
  end

  defp remedy(_denial, _detail, loop_state) do
    "The workspace's Comma credits or billing account cannot pay for this request; another model or a wait " <>
      "does not change that. Tell the requester to add credits or have an admin check the billing account. " <>
      loop_tail(loop_state)
  end

  defp loop_tail(:active) do
    "Keep this Loop Task active so its Background Loop stays scheduled; only mark it failed if " <>
      "the requester asks to stop the recurring Loop (ending the Task ends its Loop for good)."
  end

  defp loop_tail(:paused) do
    "This Task's Background Loop is currently paused rather than running, but has not ended. " <>
      "Keep this Loop Task active so it can be resumed once resolved; only mark it failed if " <>
      "the requester asks to stop the recurring Loop for good." <> @idle
  end

  defp loop_tail(:failed) do
    "This Task's Background Loop is currently stopped in a failed state rather than running, " <>
      "so nothing will run on its own once resolved until this Task receives instructions with " <>
      "im_api.internal.send_message to repair it; mark it failed if the recurring Loop should " <>
      "end for good." <> @idle
  end

  defp loop_tail(:pending) do
    "This Task's requested Background Loop is still pending (never created), so nothing will " <>
      "run on its own once resolved until this Task receives instructions again with " <>
      "im_api.internal.send_message, or mark it failed (which ends the requested Loop)." <> @idle
  end

  # One indexed read: an unended requested Loop is ended for good if the Router
  # marks the Task failed, so a single blocked run must not instruct the Router
  # to fail an active/paused Loop Task. Fails open to `:active` if the Loop
  # store is unavailable so a transient read fault never tells the Router to
  # destroy a running Loop.
  defp loop_state(%{"agent_group_id" => group_id}, conversation_id)
       when is_binary(group_id) and group_id != "" do
    case SalixAgent.Loops.task_loops(group_id, [conversation_id]) do
      {:ok, %{^conversation_id => %{"trigger" => %{}, "status" => "active"}}} -> :active
      {:ok, %{^conversation_id => %{"trigger" => %{}, "status" => "paused"}}} -> :paused
      {:ok, %{^conversation_id => %{"trigger" => %{}, "status" => "pending"}}} -> :pending
      {:ok, %{^conversation_id => %{"trigger" => %{}, "status" => "failed"}}} -> :failed
      {:ok, _other} -> nil
      {:error, _reason} -> :active
    end
  rescue
    _ -> :active
  catch
    _, _ -> :active
  end

  defp loop_state(_origin, _conversation_id), do: nil

  defp body(detail) do
    case field(detail, :body) do
      body when is_binary(body) and body != "" -> ": " <> String.slice(body, 0, 200)
      _ -> ""
    end
  end

  defp cause(%{} = detail) do
    case detail["message"] || detail[:message] do
      message when is_binary(message) and message != "" -> " (#{String.slice(message, 0, 200)})"
      _ -> ""
    end
  end

  defp cause(_detail), do: ""

  defp field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, nil} -> Map.get(map, to_string(key))
      {:ok, value} -> value
      :error -> Map.get(map, to_string(key))
    end
  end

  defp field(_map, _key), do: nil
end
