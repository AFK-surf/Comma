defmodule SalixAgent.ProactiveHandoffGuard do
  @moduledoc """
  Refuses a Router's `end_turn` with `outcome=done` when an automatic
  `proactive_handoff` activation has not recorded its outcome with
  `proactive.act`.

  Ending a proactive handoff turn without `proactive.act` either silently drops
  an approved urgent alert or leaves `MailInteraction` stuck open after sending
  a Home message, bypassing proactive budget accounting.

  The guard engages for a model response when all of these hold on the session:

  - the session is a Router's (engaged across both clean and visible-reply
    repair phases, so a prior refusal or model-only tool failure cannot disarm
    proactive accounting);
  - the response is one standalone `end_turn` with `outcome=done` (with or
    without `no_reply` or `reply`);
  - the open activation includes at least one automatic `proactive_handoff`
    origin (`proactive_handoff: true` and not human-authored);
  - the Router has made no `proactive.act` call in this activation, and has not
    already received `@max_refusals` refusals from this guard in this
    activation.

  It fails open when compaction obscures the open activation, an async call is
  still running, or the transcript cannot be read. `outcome=blocked` is never
  refused.
  """

  require SalixAgent.InternalSession
  alias SalixAgent.{InternalSession, Principal}

  @reason "unrecorded_proactive_handoff"
  @max_refusals 2
  @recording_actions ~w(notify quiet snooze)
  @personal_send_tools ~w(
    im_api.telegram.send_message
    im_api.wechat.reply_text
    im_api.imessage.send_message
    im_api.line.send_message
  )

  def reason, do: @reason

  @doc "The guidance a refused `end_turn` returns."
  def guidance do
    "This activation carries an automatic proactive handoff whose outcome has not been " <>
      "recorded with proactive.act. Ending the turn without proactive.act leaves the matter " <>
      "open and bypasses proactive state and budget tracking. Record the decision now: call " <>
      "proactive.act with action=\"notify\" (if you are notifying or already notified the " <>
      "owner in Home) or action=\"quiet\" (if verified " <>
      "post-screening evidence shows this exact item is already resolved or answered), then " <>
      "call end_turn. Use outcome=\"blocked\" with a reason only when no authorized action " <>
      "can progress."
  end

  defp send_guidance do
    "This activation carries an automatic proactive handoff whose outcome has not been " <>
      "recorded with proactive.act yet. Sending a reminder before proactive.act bypasses " <>
      "proactive notification budget and state tracking. Either call proactive.act with " <>
      "action=\"notify\" first (then send), or for a single automatic handoff going only " <>
      "to Home, use a single-turn end_turn(outcome=\"done\", reply=...) targeting Home."
  end

  @doc """
  The model response the kernel reads: `response` unchanged, or with its
  unrecorded `end_turn` or premature outbound send turned into refused guidance
  when the guard engages.
  """
  def guard(response, session, role, phase \\ :clean)

  def guard(response, session, role, _phase) when InternalSession.is_session(session) do
    with {:ok, calls, put} when calls != [] <- calls(response),
         true <- role in ["router", :router],
         true <- proactive_handoff_active?(session),
         true <- unrecorded_in_activation?(session) do
      {_handoff_keys, has_human?} = activation_handoff_info(session)
      actions = if has_human?, do: ["handled" | @recording_actions], else: @recording_actions
      batch_records_act? = Enum.any?(calls, &(proactive_act_key(&1, actions) != :none))
      handoff_home_ids = activation_handoff_home_ids(session)

      {guarded_calls, changed?} =
        Enum.map_reduce(calls, false, fn call, acc ->
          cond do
            guarded_end_turn?(call) and not batch_records_act? and
                not (length(calls) == 1 and single_handoff_terminal_reply?(call, session, role)) ->
              {refusal(call, guidance()), true}

            not has_human? and not batch_records_act? and
                premature_outbound_send?(call, handoff_home_ids) ->
              {refusal(call, send_guidance()), true}

            true ->
              {call, acc}
          end
        end)

      if changed?, do: put.(guarded_calls), else: response
    else
      _ -> response
    end
  end

  def guard(response, _session, _role, _phase), do: response

  @doc """
  The calls a tool record keeps: a refused `end_turn` is recorded as the model
  made it, so its history shows the call and the guidance answering it.
  """
  def model_calls(calls) when is_list(calls) do
    if Enum.any?(calls, &refusal?/1),
      do: Enum.map(calls, &model_call/1),
      else: nil
  end

  def model_calls(_calls), do: nil

  @doc """
  The single unrecorded automatic internal `proactive_handoff` target of this
  activation, eligible for one-round `end_turn(outcome: "done", reply: ...)`
  Home delivery with atomic pre-send `proactive.act(notify)`.

  Returns `{:ok, %{key, generation, conversation_id}}` only when the session is
  a Router activation with `:proactive_adapter` configured, no `proactive.act`
  recorded yet in this activation, no human-authored or `close_advice` origin,
  and exactly one internal automatic proactive handoff carrying its key and
  generation.
  """
  def single_handoff_notify_target(session, role) when InternalSession.is_session(session) do
    with true <- role in ["router", :router],
         true <- not is_nil(SystemsRuntime.get_env(:salix_agent, :proactive_adapter)),
         true <- unrecorded_in_activation?(session),
         ids when is_list(ids) and ids != [] <- InternalSession.current_source_ids(session),
         all_origins when is_list(all_origins) <-
           InternalSession.current_turn_trusted_origins(session, ids),
         false <- Enum.any?(all_origins, &Principal.human_authored?/1),
         context_only = InternalSession.query(session, :context_only_source_ids, ids) || [],
         waking_ids = ids -- context_only,
         origins when is_list(origins) and origins != [] <-
           InternalSession.current_turn_trusted_origins(session, waking_ids),
         true <- Enum.all?(origins, &proactive_handoff_origin?/1),
         [single] <-
           Enum.uniq_by(
             origins,
             &{field(&1, :proactive_handoff_key), field(&1, :proactive_handoff_generation)}
           ),
         "internal" <- field(single, :provider),
         "system" <- field(single, :source_actor_type),
         home_id when is_binary(home_id) and home_id != "" <- field(single, :conversation_id),
         key when is_binary(key) and key != "" <- field(single, :proactive_handoff_key),
         generation when is_integer(generation) and generation >= 1 <-
           field(single, :proactive_handoff_generation) do
      {:ok, %{key: key, generation: generation, conversation_id: home_id}}
    else
      _ -> :none
    end
  end

  def single_handoff_notify_target(_session, _role), do: :none

  @doc """
  Atomically commits `proactive.act` `notify` immediately before executing a
  single-round `end_turn` Home reply on an unrecorded automatic handoff.

  Raises on failure so the Home message is never sent when the notification
  budget is closed or the matter changed; the failed tool result leaves the
  turn open so the Router can `snooze` or inspect `proactive.state`.
  """
  def commit_before_terminal_reply!("im_api.internal.send_message", args, ctx)
      when is_map(args) and is_map(ctx) do
    with %{key: key, generation: generation, conversation_id: home_id} <-
           ctx[:proactive_implicit_notify],
         outcome when outcome in ["done", "blocked"] <- ctx[:terminal_decision_outcome],
         %{"kind" => "internal_system"} <- ctx[:terminal_reply_binding],
         ^home_id <- field(args, :conversation_id),
         "internal" <- field(args, :connect_id) do
      commit_implicit_notify!(key, generation, ctx)
    else
      _ -> :ok
    end
  end

  def commit_before_terminal_reply!(_name, _args, _ctx), do: :ok

  defp commit_implicit_notify!(key, generation, ctx) do
    module = SystemsRuntime.get_env(:salix_agent, :proactive_adapter)
    if is_nil(module), do: raise("Comma proactive controls are unavailable")

    tool_call_id = ctx[:tool_call_id] || ctx["tool_call_id"]

    if not is_binary(tool_call_id) or tool_call_id == "" do
      raise("proactive implicit notify requires tool_call_id")
    end

    request_id =
      "proactive:" <>
        (:crypto.hash(:sha256, tool_call_id) |> Base.url_encode64(padding: false))

    act_args = %{
      "action" => "notify",
      "key" => key,
      "generation" => generation,
      "request_id" => request_id
    }

    case apply(module, :act, [act_args, ctx]) do
      {:ok, _result} ->
        :ok

      {:error, :proactive_notification_budget_exhausted} ->
        raise(
          "Proactive notify failed before sending to Home (nothing was sent): " <>
            ":proactive_notification_budget_exhausted. The notification pool is closed. " <>
            "Read proactive.state and call proactive.act with action=\"snooze\" using that pool's next_at instead of sending."
        )

      {:error, :mail_source_changed} ->
        raise(
          "Proactive notify failed before sending to Home (nothing was sent): " <>
            ":mail_source_changed. Read proactive.state to inspect the current generation before deciding."
        )

      {:error, reason} ->
        raise(
          "Proactive notify failed before sending to Home (nothing was sent): #{inspect(reason)}. " <>
            "Call proactive.act explicitly or check proactive.state before sending."
        )
    end
  end

  defp single_handoff_terminal_reply?(call, session, role) do
    with {:ok, %{conversation_id: home_id}} <- single_handoff_notify_target(session, role) do
      carried_home_send?(call, home_id)
    else
      _ -> false
    end
  end

  defp premature_outbound_send?(call, handoff_home_ids) when is_map(call) do
    {tool_name, params} = unwrapped_tool_call(call)

    cond do
      tool_name in @personal_send_tools ->
        true

      tool_name == "im_api.internal.send_message" and is_map(params) ->
        connect = field(params, :connect_id)
        conv = field(params, :conversation_id)

        (is_nil(connect) or connect == "internal") and
          (MapSet.size(handoff_home_ids) == 0 or MapSet.member?(handoff_home_ids, conv))

      true ->
        false
    end
  end

  defp premature_outbound_send?(_call, _handoff_home_ids), do: false

  defp unwrapped_tool_call(call) do
    args = field(call, :args)
    args = if is_map(args), do: args, else: %{}

    case field(call, :name) do
      "call" -> {field(args, :tool), field(args, :params)}
      other -> {other, args}
    end
  end

  defp activation_handoff_home_ids(session) do
    case InternalSession.current_source_ids(session) do
      ids when is_list(ids) and ids != [] ->
        session
        |> InternalSession.current_turn_trusted_origins(ids)
        |> Enum.filter(&proactive_handoff_origin?/1)
        |> Enum.map(&field(&1, :conversation_id))
        |> Enum.filter(&(is_binary(&1) and &1 != ""))
        |> MapSet.new()

      _ ->
        MapSet.new()
    end
  end

  defp carried_home_send?(call, home_id) do
    args = field(call, :args)
    reply = if is_map(args), do: field(args, :reply), else: nil
    params = if is_map(reply), do: field(reply, :params), else: nil
    filter = if is_map(params), do: field(params, :delivery_filter), else: nil

    is_map(args) and field(args, :no_reply) != true and is_map(reply) and
      field(reply, :tool) == "im_api.internal.send_message" and is_map(params) and
      field(params, :connect_id) == "internal" and
      field(params, :conversation_id) == home_id and
      (is_nil(filter) or filter == %{})
  end

  defp guarded_end_turn?(call) do
    args = field(call, :args)

    field(call, :name) == "end_turn" and is_map(args) and
      (field(args, :outcome) == "done" or
         (field(args, :outcome) == "blocked" and is_map(field(args, :reply))))
  end

  defp proactive_handoff_active?(session) do
    case InternalSession.current_source_ids(session) do
      ids when is_list(ids) and ids != [] ->
        session
        |> InternalSession.current_turn_trusted_origins(ids)
        |> Enum.any?(&proactive_handoff_origin?/1)

      _ ->
        false
    end
  end

  defp proactive_handoff_origin?(origin) when is_map(origin),
    do:
      field(origin, :proactive_handoff) == true and
        field(origin, :proactive_handoff_kind) != "close_advice" and
        not Principal.human_authored?(origin)

  defp proactive_handoff_origin?(_origin), do: false

  defp unrecorded_in_activation?(session) do
    ack = InternalSession.last_ack_message_id(session) || 0
    compacted = InternalSession.compacted_through(session) || 0

    with false <- running_async?(session),
         messages when is_list(messages) <- InternalSession.get(session, :messages),
         source_ids <- InternalSession.current_source_ids(session) || [],
         true <- activation_uncompacted?(ack, compacted, messages, source_ids) do
      scan_after = max(ack, compacted)
      rejected_ids = rejected_tool_call_ids(messages, scan_after)

      if prior_refusals(messages, scan_after) >= @max_refusals do
        false
      else
        {handoff_keys, has_human?} = activation_handoff_info(session)
        actions = if has_human?, do: ["handled" | @recording_actions], else: @recording_actions
        recorded = recorded_proactive_acts(messages, scan_after, rejected_ids, actions)

        case handoff_keys do
          [] -> recorded == []
          keys -> Enum.any?(keys, fn k -> not Enum.any?(recorded, &(&1 == k)) end)
        end
      end
    else
      _unseen -> false
    end
  end

  # Compaction obscures the active handoff only when it reaches or passes the
  # current activation's proactive handoff message itself. When a previous
  # turn's trailing `no_wake` runtime message was compacted past `last_ack_message_id`,
  # `compacted > ack` still sits strictly before the new handoff (`compacted < min_handoff_id`),
  # so every assistant response to this handoff remains intact and guarded.
  defp activation_uncompacted?(ack, compacted, messages, source_ids)
       when is_integer(ack) and is_integer(compacted) do
    cond do
      compacted <= ack ->
        true

      is_list(source_ids) and source_ids != [] ->
        source_set = MapSet.new(source_ids)

        min_handoff_id =
          messages
          |> Enum.filter(fn msg ->
            id = field(msg, :id)
            sid = field(msg, :source_message_id)

            is_integer(id) and is_binary(sid) and MapSet.member?(source_set, sid) and
              proactive_handoff_origin?(field(msg, :trusted_origin))
          end)
          |> Enum.map(&field(&1, :id))
          |> Enum.min(fn -> nil end)

        is_integer(min_handoff_id) and compacted < min_handoff_id

      true ->
        false
    end
  end

  defp activation_uncompacted?(_ack, _compacted, _messages, _source_ids), do: false

  defp activation_handoff_info(session) do
    case InternalSession.current_source_ids(session) do
      ids when is_list(ids) and ids != [] ->
        origins = InternalSession.current_turn_trusted_origins(session, ids)
        has_human? = Enum.any?(origins, &Principal.human_authored?/1)

        keys =
          origins
          |> Enum.filter(&proactive_handoff_origin?/1)
          |> Enum.map(&field(&1, :proactive_handoff_key))
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()

        {keys, has_human?}

      _ ->
        {[], false}
    end
  end

  defp recorded_proactive_acts(messages, ack, rejected_ids, actions) do
    for message <- messages,
        id = field(message, :id),
        is_integer(id) and id > ack and field(message, :role) == "assistant",
        call <- List.wrap(field(message, :tool_calls)),
        not MapSet.member?(rejected_ids, field(call, :id)),
        {:ok, key} <- [proactive_act_key(call, actions)],
        do: key
  end

  defp proactive_act_key(call, actions) when is_map(call) do
    args = field(call, :args)
    args = if is_map(args), do: args, else: %{}

    params =
      case field(call, :name) do
        "call" -> if field(args, :tool) == "proactive.act", do: field(args, :params), else: nil
        "proactive.act" -> args
        _ -> nil
      end

    if is_map(params) and field(params, :action) in actions do
      {:ok, field(params, :key) || :unkeyed}
    else
      :none
    end
  end

  defp proactive_act_key(_call, _actions), do: :none

  defp prior_refusals(messages, ack) do
    Enum.count(messages, fn message ->
      id = field(message, :id)

      is_integer(id) and id > ack and field(message, :role) == "tool" and
        field(message, :guidance_reason) == @reason
    end)
  end

  defp rejected_tool_call_ids(messages, ack) do
    for message <- messages,
        id = field(message, :id),
        is_integer(id) and id > ack,
        field(message, :role) == "tool",
        tool_call_failed?(message),
        call_id = field(message, :tool_call_id),
        is_binary(call_id),
        into: MapSet.new(),
        do: call_id
  end

  defp tool_call_failed?(message) do
    field(message, :error) == true or field(message, :is_error) == true or
      not is_nil(field(message, :guidance_reason))
  end

  defp running_async?(session) do
    case InternalSession.get(session, :async_tool_calls) do
      calls when is_map(calls) ->
        Enum.any?(calls, fn {_id, record} -> field(record, :status) in ["running", :running] end)

      _none ->
        false
    end
  end

  defp refusal(call, message) do
    original_name = field(call, :name) || "end_turn"

    call
    |> Map.drop([:reply_intent, "reply_intent"])
    |> Map.put(:name, "call")
    |> Map.delete("name")
    |> Map.put(:guidance_error, message)
    |> Map.put(:guidance_tool, original_name)
    |> Map.put(:guidance_reason, @reason)
  end

  defp refusal?(call), do: is_map(call) and field(call, :guidance_reason) == @reason

  defp model_call(call) do
    if refusal?(call),
      do: %{
        id: field(call, :id),
        name: field(call, :guidance_tool) || "end_turn",
        args: field(call, :args)
      },
      else: call
  end

  defp calls({:assistant, content, calls}) when is_list(calls),
    do: {:ok, calls, &{:assistant, content, &1}}

  defp calls({:assistant, content, calls, provider_meta}) when is_list(calls),
    do: {:ok, calls, &{:assistant, content, &1, provider_meta}}

  defp calls({:assistant, content, calls, provider_meta, trace_meta}) when is_list(calls),
    do: {:ok, calls, &{:assistant, content, &1, provider_meta, trace_meta}}

  defp calls(_response), do: :none

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(_map, _key), do: nil
end
