defmodule SalixAgent.ProactiveHandoffGuard do
  @moduledoc """
  Refuses a Router's `end_turn` with `outcome=done` when an automatic
  `proactive_handoff` activation has not recorded its outcome with
  `proactive.act`.

  Ending a proactive handoff turn without `proactive.act` either silently drops
  an approved urgent alert or leaves `MailInteraction` stuck open after sending
  a Home message, bypassing proactive budget accounting.

  The guard engages for a model response when all of these hold on the session:

  - the session is a Router's, and its visible-reply phase is clean;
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

  @doc """
  The model response the kernel reads: `response` unchanged, or with its
  `end_turn` turned into refused guidance when the guard engages.
  """
  def guard(response, session, role, phase \\ :clean)

  def guard(response, session, role, phase) when InternalSession.is_session(session) do
    with {:ok, [call], put} <- calls(response),
         true <- refuse?(call, session, role, phase) do
      put.([refusal(call)])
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

  defp refuse?(call, session, role, phase) do
    role in ["router", :router] and phase == :clean and done_end_turn?(call) and
      proactive_handoff_active?(session) and unrecorded_in_activation?(session)
  end

  defp done_end_turn?(call) do
    args = field(call, :args)
    field(call, :name) == "end_turn" and is_map(args) and field(args, :outcome) == "done"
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
    do: field(origin, :proactive_handoff) == true and not Principal.human_authored?(origin)

  defp proactive_handoff_origin?(_origin), do: false

  defp unrecorded_in_activation?(session) do
    ack = InternalSession.last_ack_message_id(session) || 0
    compacted = InternalSession.compacted_through(session) || 0

    with true <- is_integer(ack) and is_integer(compacted) and compacted <= ack,
         false <- running_async?(session),
         messages when is_list(messages) <- InternalSession.get(session, :messages) do
      rejected_ids = rejected_tool_call_ids(messages, ack)

      prior_refusals(messages, ack) < @max_refusals and
        not Enum.any?(messages, &proactive_act_attempt?(&1, ack, rejected_ids))
    else
      _unseen -> false
    end
  end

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

  defp proactive_act_attempt?(message, ack, rejected_ids) do
    id = field(message, :id)

    is_integer(id) and id > ack and field(message, :role) == "assistant" and
      message
      |> field(:tool_calls)
      |> List.wrap()
      |> Enum.any?(fn call ->
        not MapSet.member?(rejected_ids, field(call, :id)) and proactive_act_call?(call)
      end)
  end

  defp proactive_act_call?(call) when is_map(call) do
    args = field(call, :args)
    args = if is_map(args), do: args, else: %{}

    case field(call, :name) do
      "call" ->
        field(args, :tool) == "proactive.act" and recording_action?(field(args, :params))

      "proactive.act" ->
        recording_action?(args)

      _ ->
        false
    end
  end

  defp proactive_act_call?(_call), do: false

  defp recording_action?(params) when is_map(params),
    do: field(params, :action) in @recording_actions

  defp recording_action?(_params), do: false

  defp refusal(call) do
    call
    |> Map.drop([:reply_intent, "reply_intent"])
    |> Map.put(:name, "call")
    |> Map.delete("name")
    |> Map.put(:guidance_error, guidance())
    |> Map.put(:guidance_tool, "end_turn")
    |> Map.put(:guidance_reason, @reason)
  end

  defp refusal?(call), do: is_map(call) and field(call, :guidance_reason) == @reason

  defp model_call(call) do
    if refusal?(call),
      do: %{id: field(call, :id), name: "end_turn", args: field(call, :args)},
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
