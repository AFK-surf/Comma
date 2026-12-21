defmodule SalixAgent.FollowupReplyGuard do
  @moduledoc """
  Holds a Router's outbound reply to a person when a follow-up from that
  person's conversation or thread arrived while the model was generating it.

  `VerifiedKernel.Session.Query.Materialize.materializeBatch` merges every
  queued message into the current activation at the next round boundary. A
  message that arrives while the model call itself is in flight is not yet in
  the prompt the model answered, so executing its send or `end_turn`
  immediately would emit a partial first reply before the model reads the
  follow-up.

  The guard works per entry of the activation source ledger: an entry is held
  while it is open and an unacked wakeable human message in `input_queue` comes
  from the same thread. A send the kernel would let answer a held entry (query
  `send_resolves`, the match that resolves the entry), a Task that names a held
  entry's source (or names none), and an `end_turn` that would settle (except a
  standalone `blocked` without `reply`) become `queued_followup` guidance. Sends
  to other people of the activation still run, nothing reaches a held person,
  and the next round materializes the follow-up so the model sends that person
  one combined answer.
  """

  require SalixAgent.InternalSession
  alias SalixAgent.InternalSession

  @reason "queued_followup"

  def reason, do: @reason

  @doc "The guidance returned for a held send or `end_turn`."
  def guidance do
    "A follow-up message arrived in this conversation while you were preparing this reply, " <>
      "and nothing was sent yet. That message joins this activation on the next round. " <>
      "Read all messages of this activation together and send one combined reply."
  end

  @doc """
  The model response the kernel reads: `response` unchanged, or with premature
  outbound sends / `end_turn` turned into `queued_followup` guidance.
  """
  def guard(response, session, role, phase \\ :clean)

  def guard(response, session, role, phase) when InternalSession.is_session(session) do
    with true <- role in ["router", :router] and phase == :clean,
         {:ok, calls, put} when calls != [] <- calls(response),
         held when held != [] <- held_entries(session),
         {guarded, true} <- guard_calls(calls, {session, held}) do
      put.(guarded)
    else
      _ -> response
    end
  end

  def guard(response, _session, _role, _phase), do: response

  @doc """
  The calls a tool record keeps: a refused call is recorded as the model made it.
  """
  def model_calls(calls) when is_list(calls) do
    if Enum.any?(calls, &refusal?/1),
      do: Enum.map(calls, &model_call/1),
      else: nil
  end

  def model_calls(_calls), do: nil

  # The open person entries a queued, not yet materialized follow-up from the
  # same thread (or a standalone main-chat message from the same sender in the
  # same Comma `user_chat`) waits behind.
  defp held_entries(session) do
    keys =
      session
      |> InternalSession.unacked_queue_items()
      |> List.wrap()
      |> Enum.filter(&wakeable_human_item?/1)
      |> Enum.flat_map(&followup_keys(origin_of(&1)))
      |> MapSet.new()

    if MapSet.size(keys) == 0 do
      []
    else
      session
      |> SalixAgent.ProviderReplyObligation.pending()
      |> Enum.flat_map(&held_entry(session, &1, keys))
    end
  end

  defp held_entry(_session, %{"kind" => "task_card"}, _keys), do: []

  defp held_entry(session, %{} = entry, keys) do
    origins = entry_origins(session, entry)

    {matched, unmatched} =
      Enum.split_with(origins, fn origin ->
        Enum.any?(followup_keys(origin), &MapSet.member?(keys, &1))
      end)

    case matched do
      [] ->
        []

      _ ->
        [
          %{
            key: entry["key"],
            held_source_ids: origin_source_ids(matched, entry),
            held_reply_targets: origin_reply_targets(matched),
            unheld_reply_targets: origin_reply_targets(unmatched)
          }
        ]
    end
  end

  defp held_entry(_session, _entry, _keys), do: []

  defp entry_origins(session, entry) do
    sources = List.wrap(entry["source_message_ids"])

    case InternalSession.current_turn_trusted_origins(session, sources) do
      [_ | _] = origins ->
        Enum.filter(origins, &is_map/1)

      _ ->
        if is_map(entry["trusted_origin"]), do: [entry["trusted_origin"]], else: []
    end
  end

  defp origin_source_ids(origins, entry) do
    ids =
      origins
      |> Enum.map(&present_string(field(&1, :source_message_id)))
      |> Enum.reject(&is_nil/1)

    case ids do
      [_ | _] -> MapSet.new(ids)
      [] -> MapSet.new(List.wrap(entry["source_message_ids"]))
    end
  end

  defp origin_reply_targets(origins) do
    origins
    |> Enum.flat_map(fn origin ->
      [
        present_string(field(origin, :message_id)),
        present_string(field(origin, :thread_root_message_id)),
        present_string(field(origin, :source_message_id))
      ]
    end)
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  defp followup_keys(origin) when is_map(origin) do
    [InternalSession.origin_thread(origin), internal_user_chat_sender_key(origin)]
    |> Enum.reject(&is_nil/1)
  end

  defp followup_keys(_origin), do: []

  defp internal_user_chat_sender_key(origin) do
    if field(origin, :provider) == "internal" and
         field(origin, :conversation_kind) == "user_chat" and
         standalone_user_chat_root?(origin) do
      conversation = present_string(field(origin, :conversation_id))
      sender = present_string(field(origin, :source_participant_id))

      if is_binary(conversation) and is_binary(sender) do
        ["internal", "user_chat_sender", conversation, sender]
      end
    end
  end

  defp standalone_user_chat_root?(origin) do
    root = present_string(field(origin, :thread_root_message_id))

    message_id =
      present_string(field(origin, :message_id)) ||
        present_string(field(origin, :source_message_id))

    is_nil(root) or (is_binary(message_id) and root == message_id)
  end

  defp present_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp present_string(_value), do: nil

  defp guard_calls([call], held) do
    if intercept_end_turn?(call) or intercept_reaching?(call, held) do
      {[refusal(call)], true}
    else
      {[call], false}
    end
  end

  defp guard_calls(calls, held) do
    Enum.map_reduce(calls, false, fn call, changed? ->
      if intercept_reaching?(call, held) do
        {refusal(call), true}
      else
        {call, changed?}
      end
    end)
  end

  defp intercept_end_turn?(call) when is_map(call) do
    args = decode_args(field(call, :args))

    is_nil(field(call, :guidance_reason)) and field(call, :name) == "end_turn" and
      (not is_nil(field(args, :reply)) or
         (field(args, :outcome) == "done" and field(args, :no_reply) != true))
  end

  defp intercept_end_turn?(_call), do: false

  defp intercept_reaching?(call, held) when is_map(call) do
    if is_nil(field(call, :guidance_reason)) do
      name = field(call, :name)
      args = decode_args(field(call, :args))

      {target, params} =
        if name == "call",
          do: {field(args, :tool), decode_args(field(args, :params))},
          else: {name, args}

      reaching_tool?(target) and reaches_held?(target, params, held)
    else
      false
    end
  end

  defp intercept_reaching?(_call, _held), do: false

  # A Task holds when it names a held person's source, or names none.
  defp reaches_held?("im_api.internal.task.create", params, {_session, held}) do
    case present_string(field(params, :source_message_id)) do
      source when is_binary(source) ->
        Enum.any?(held, &MapSet.member?(&1.held_source_ids, source))

      nil ->
        true
    end
  end

  # A send holds when the kernel would let it answer a held person's entry:
  # the same match that resolves the entry once the send succeeds. When a
  # `user_chat` send explicitly targets an unheld materialized message/thread
  # via `reply_to_message_id`, allow it through.
  defp reaches_held?(target, params, {session, held}) do
    case InternalSession.query(session, :send_resolves, {target, params}) do
      key when is_binary(key) ->
        case Enum.find(held, &(&1.key == key)) do
          nil -> false
          entry -> send_targets_held?(target, params, entry)
        end

      _ ->
        false
    end
  end

  defp send_targets_held?("im_api.internal.send_message", params, entry) do
    case present_string(field(params, :reply_to_message_id)) do
      reply_to when is_binary(reply_to) ->
        not (MapSet.member?(entry.unheld_reply_targets, reply_to) and
               not MapSet.member?(entry.held_reply_targets, reply_to))

      nil ->
        true
    end
  end

  defp send_targets_held?(_target, _params, _entry), do: true

  defp reaching_tool?("im_api.internal.task.create"), do: true

  defp reaching_tool?(name) when is_binary(name),
    do: String.starts_with?(String.trim(name), "im_api.")

  defp reaching_tool?(_name), do: false

  defp refusal(call) do
    original_name = field(call, :name) || "call"
    args = decode_args(field(call, :args))

    target =
      cond do
        original_name == "end_turn" -> "end_turn"
        original_name == "call" and is_binary(field(args, :tool)) -> field(args, :tool)
        true -> original_name
      end

    call
    |> Map.drop([:reply_intent, "reply_intent", :terminal_reply, "terminal_reply"])
    |> Map.put(:name, "call")
    |> Map.delete("name")
    |> Map.put(:guidance_error, guidance())
    |> Map.put(:guidance_tool, target)
    |> Map.put(:guidance_reason, @reason)
  end

  defp refusal?(call), do: is_map(call) and field(call, :guidance_reason) == @reason

  defp model_call(call) do
    if refusal?(call) do
      guidance_tool = field(call, :guidance_tool)
      args = decode_args(field(call, :args))

      name =
        cond do
          guidance_tool == "end_turn" -> "end_turn"
          Map.has_key?(args, "tool") or Map.has_key?(args, :tool) -> "call"
          is_binary(guidance_tool) and guidance_tool != "" -> guidance_tool
          true -> "call"
        end

      %{id: field(call, :id), name: name, args: field(call, :args)}
    else
      call
    end
  end

  defp wakeable_human_item?(item) when is_map(item) do
    wake = field(item, :wake)
    payload = payload_of(item)
    origin = origin_of(item)
    obligation = field(payload, :provider_reply_obligation)

    wake != false and field(item, :kind) == "user_message" and
      (InternalSession.human_source_origin?(origin) or
         (is_map(obligation) and external_provider?(field(obligation, :provider))))
  end

  defp wakeable_human_item?(_item), do: false

  defp external_provider?(provider) when is_binary(provider) do
    trimmed = String.trim(provider)
    trimmed != "" and trimmed != "internal"
  end

  defp external_provider?(_provider), do: false

  defp origin_of(item) do
    case field(payload_of(item), :trusted_origin) do
      origin when is_map(origin) -> origin
      _ -> %{}
    end
  end

  defp payload_of(item) do
    case field(item, :payload) do
      payload when is_map(payload) -> payload
      _ -> %{}
    end
  end

  defp decode_args(args) when is_map(args), do: args

  defp decode_args(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp decode_args(_args), do: %{}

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
