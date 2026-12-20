defmodule SalixVerifiedKernel.Session.Query.Compaction do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, TranscriptCore}
  alias SalixVerifiedKernel.Session.Query.Handover, as: HandoverQuery
  alias SalixVerifiedKernel.Session.Query.Materialize
  alias SalixVerifiedKernel.Session.Query.Reply, as: ReplyQuery
  alias SalixVerifiedKernel.Session.Query.State, as: StateQuery

  @max_unread_no_wake_user_count 20
  @max_unread_no_wake_user_bytes 65_536

  @runtime_model_fields [
    "id",
    "role",
    "kind",
    "runtime_message_id",
    "type",
    "source_tool_call_id",
    "result_seq",
    "wait_id",
    "reason",
    "timeout_seconds",
    "deadline_ms",
    "source",
    "tool_call_id",
    "tool_call_ids",
    "failed_tool_calls",
    "pending_external_callback_tool_calls",
    "failed_llm_call",
    "diagnostic_visibility",
    "public_summary",
    "visible_reply_origin",
    "summary",
    "content_kind",
    "content",
    "source_refs"
  ]

  @private_keys [:accepted_input, "accepted_input", :do_not_send_to_llm, "do_not_send_to_llm"]

  @send_suffixes [
    "send_message",
    "send_text",
    "send_dm",
    "reply_message",
    "reply_text",
    "post_message",
    "post_channel_message",
    "say"
  ]

  def both(value, key) when is_map(value) and is_binary(key) do
    Data.default(Data.get_atom_key(value, key), Map.get(value, key))
  end

  def both(_value, _key), do: nil

  def message_role(message), do: Data.string_chars!(both(message, "role"))
  def compaction_message_id(message), do: Data.default(both(message, "id"), 0)
  def tool_call_id(call), do: both(call, "id")

  def tool_result_call_id(message),
    do: Data.default(both(message, "tool_call_id"), both(message, "tool_use_id"))

  def int_value(n) when is_integer(n), do: n
  def int_value(raw) when is_binary(raw), do: Data.integer_value(raw)
  def int_value(_), do: 0

  def list_items(xs) when is_list(xs), do: xs
  def list_items(_), do: []

  # --- Compaction.live_messages/1 ---

  def project_knowledge?(message) do
    message_role(message) === "runtime" and
      StateQuery.pick(message, "type") === "project_knowledge"
  end

  def first_knowledge(messages) do
    {_seen, kept} =
      Enum.reduce(messages, {[], []}, fn message, {seen, acc} ->
        if project_knowledge?(message) do
          content = StateQuery.pick(message, "content")

          if content in seen do
            {seen, acc}
          else
            {[content | seen], [message | acc]}
          end
        else
          {seen, [message | acc]}
        end
      end)

    Enum.reverse(kept)
  end

  def runtime_model_message(message) do
    @runtime_model_fields
    |> Enum.reduce(%{}, fn name, acc ->
      val =
        case name do
          "role" -> "runtime"
          "kind" -> "runtime_message"
          _ -> Data.access!(message, Data.to_existing_atom!(name))
        end

      if val === nil, do: acc, else: Map.put(acc, Data.to_existing_atom!(name), val)
    end)
  end

  def model_message(message) do
    cond do
      is_map(message) and Map.get(message, :role) === "runtime" ->
        runtime_model_message(message)

      is_map(message) ->
        if Enum.any?(@private_keys, &Map.has_key?(message, &1)) do
          Map.drop(message, @private_keys)
        else
          message
        end

      true ->
        message
    end
  end

  def live_messages(state) do
    watermark = Data.default(Data.field(state, :compacted_through), 0)
    stored = Data.as_list(Data.default(Data.field(state, :messages), []))

    stored
    |> Enum.filter(fn message ->
      Data.greater?(
        Data.default(if(is_map(message), do: Map.get(message, :id), else: nil), 0),
        watermark
      )
    end)
    |> Enum.filter(&(message_role(&1) !== "event"))
    |> first_knowledge()
    |> Enum.map(&model_message/1)
  end

  def request_live_messages(state) do
    watermark =
      Data.default(if(is_map(state), do: Map.get(state, :compacted_through), else: nil), 0)

    stored =
      list_items(Data.default(if(is_map(state), do: Map.get(state, :messages), else: nil), []))

    stored
    |> Enum.filter(fn message ->
      Data.greater?(
        Data.default(if(is_map(message), do: Map.get(message, :id), else: nil), 0),
        watermark
      )
    end)
    |> Enum.filter(&(message_role(&1) !== "event"))
    |> first_knowledge()
    |> Enum.map(&model_message/1)
  end

  # --- Compaction.context/1 prefix ---

  def provider_compaction_items(state) do
    compaction = Data.field(state, :provider_compaction)

    if not is_map(compaction) do
      nil
    else
      by_text =
        if Map.get(compaction, "protocol") === "responses",
          do: Map.get(compaction, "items"),
          else: nil

      case by_text do
        [_ | _] = items ->
          items

        _ ->
          by_atom =
            if Map.get(compaction, :protocol) === "responses",
              do: Map.get(compaction, :items),
              else: nil

          case by_atom do
            [_ | _] = items -> items
            _ -> nil
          end
      end
    end
  end

  def context_prefix(state) do
    handover = if is_map(state), do: Map.get(state, :handover), else: nil

    if is_map(handover) do
      [HandoverQuery.message(handover)]
    else
      items = provider_compaction_items(state)

      if Data.truthy?(items) do
        [
          %{
            id: 0,
            role: "provider_context",
            content: "",
            provider_meta: %{"responses_items" => items}
          }
        ]
      else
        summary = Data.field(state, :summary)
        if Data.truthy?(summary), do: [%{id: 0, role: "summary", content: summary}], else: []
      end
    end
  end

  # --- Compaction.unfinished_activation_start_id/2 ---

  def is_paired_pre_delivery?(message, user_source_id) do
    role = message_role(message)

    if role !== "summary" and
         not (role === "user" and StateQuery.pick(message, "no_wake") === true) do
      false
    else
      case {user_source_id, both(message, "source_message_id")} do
        {user_bytes, msg_bytes}
        when is_binary(user_bytes) and user_bytes != "" and is_binary(msg_bytes) ->
          prefix = user_bytes <> ":"
          byte_size(msg_bytes) > byte_size(prefix) and String.starts_with?(msg_bytes, prefix)

        _ ->
          false
      end
    end
  end

  defp paired_pre_delivery_start_id(messages, found, watermark) do
    found_id = compaction_message_id(found)
    user_source_id = both(found, "source_message_id")

    before =
      Enum.take_while(messages, fn message ->
        not Data.numeric_eq?(compaction_message_id(message), found_id)
      end)

    before
    |> Enum.reverse()
    |> Enum.reduce_while(found_id, fn message, start_id ->
      msg_id = compaction_message_id(message)

      cond do
        not Data.greater?(msg_id, watermark) -> {:halt, start_id}
        not is_paired_pre_delivery?(message, user_source_id) -> {:halt, start_id}
        true -> {:cont, msg_id}
      end
    end)
  end

  defp is_no_wake?(message) do
    no_wake_atom = Data.access!(message, :no_wake)
    no_wake_text = Data.access!(message, "no_wake")
    no_wake_atom in [true, "true"] or no_wake_text in [true, "true"]
  end

  defp is_no_wake_in_state?(state, message) do
    if is_no_wake?(message) do
      true
    else
      msg_id = compaction_message_id(message)
      stored = list_items(Data.default(Data.field(state, :messages), []))

      case Enum.find(stored, &Data.numeric_eq?(compaction_message_id(&1), msg_id)) do
        nil -> false
        raw -> is_no_wake?(raw)
      end
    end
  end

  defp observed_input_through(state, messages) do
    last_ack = Data.default(Data.field(state, :last_ack_message_id), 0)

    messages
    |> Enum.filter(&(message_role(&1) === "assistant"))
    |> Enum.reduce(last_ack, fn message, through ->
      boundary = StateQuery.pick(message, "request_input_through")

      if is_integer(boundary) and boundary >= 0 do
        Data.maximum(boundary, through)
      else
        msg_id = Data.integer_value(compaction_message_id(message))
        if msg_id > 1, do: Data.maximum(msg_id - 1, through), else: through
      end
    end)
  end

  def fresh_wakeable_input_start_id(state, messages) do
    observed = observed_input_through(state, messages)

    found =
      Materialize.find_first(
        fn message ->
          Data.greater?(compaction_message_id(message), observed) and
            message_role(message) in ["user", "runtime"] and
            not is_no_wake_in_state?(state, message)
        end,
        messages
      )

    if found === nil, do: nil, else: paired_pre_delivery_start_id(messages, found, observed)
  end

  def fresh_user_input_start_id(state, messages) do
    observed = observed_input_through(state, messages)
    wake_start = fresh_wakeable_input_start_id(state, messages)

    unread_no_wake =
      Enum.filter(messages, fn message ->
        msg_id = compaction_message_id(message)

        Data.greater?(msg_id, observed) and
          (wake_start === nil or Data.greater?(wake_start, msg_id)) and
          message_role(message) === "user" and
          is_no_wake_in_state?(state, message)
      end)

    {kept_start, _count, _bytes} =
      unread_no_wake
      |> Enum.reverse()
      |> Enum.reduce_while({nil, 0, 0}, fn message, {start_id, count, bytes} ->
        msg_bytes = max(Data.integer_value(TranscriptCore.message_bytes(message)), 0)

        cond do
          count >= @max_unread_no_wake_user_count ->
            {:halt, {start_id, count, bytes}}

          bytes + msg_bytes > @max_unread_no_wake_user_bytes ->
            {:halt, {start_id, count, bytes}}

          true ->
            {:cont, {compaction_message_id(message), count + 1, bytes + msg_bytes}}
        end
      end)

    case {kept_start, wake_start} do
      {nil, w} -> w
      {k, nil} -> k
      {k, w} -> Data.minimum(k, w)
    end
  end

  def human_source_activation_start_id(state, messages) do
    last_ack = Data.default(Data.field(state, :last_ack_message_id), 0)

    found =
      Materialize.find_first(
        fn message ->
          message_role(message) === "user" and
            Data.greater?(compaction_message_id(message), last_ack) and
            both(message, "no_wake") !== true and
            StateQuery.human_source_origin?(both(message, "trusted_origin"))
        end,
        messages
      )

    if found === nil, do: nil, else: paired_pre_delivery_start_id(messages, found, last_ack)
  end

  def assistant_tool_call_ids(message) do
    native =
      cond do
        is_map(message) and Map.has_key?(message, :tool_calls) ->
          Data.wrap(Map.get(message, :tool_calls))

        is_map(message) and Map.has_key?(message, "tool_calls") ->
          Data.wrap(Map.get(message, "tool_calls"))

        true ->
          []
      end

    native_ids = Enum.map(native, &tool_call_id/1)
    meta = both(message, "provider_meta")

    items =
      if is_map(meta) do
        list_items(
          Data.default(Map.get(meta, :responses_items), Map.get(meta, "responses_items"))
        )
      else
        []
      end

    provider_ids =
      items
      |> Enum.filter(&(is_map(&1) and both(&1, "type") === "function_call"))
      |> Enum.map(&both(&1, "call_id"))

    Enum.filter(native_ids ++ provider_ids, &(&1 !== nil and &1 !== ""))
  end

  def tool_continuation_start_id(state, messages) do
    if not StateQuery.needs_continuation?(state) do
      nil
    else
      {results, earlier} =
        StateQuery.split_while(&(message_role(&1) === "tool"), Enum.reverse(messages))

      result_ids =
        results
        |> Enum.map(&tool_result_call_id/1)
        |> Enum.filter(&(&1 !== nil and &1 !== ""))

      request =
        Materialize.find_first(
          fn message ->
            message_role(message) === "assistant" and
              Enum.any?(assistant_tool_call_ids(message), &(&1 in result_ids))
          end,
          earlier
        )

      chosen = if request !== nil, do: request, else: List.last(results)
      if chosen === nil, do: nil, else: compaction_message_id(chosen)
    end
  end

  def unfinished_activation_start_id(state, args) do
    messages = Data.wrap(args)

    candidates = [
      fresh_user_input_start_id(state, messages),
      human_source_activation_start_id(state, messages),
      StateQuery.pending_assistant_id(state),
      tool_continuation_start_id(state, messages)
    ]

    case Enum.filter(candidates, &(&1 !== nil)) do
      [] -> nil
      [first | rest] -> Enum.reduce(rest, first, &Data.minimum(&2, &1))
    end
  end

  # --- Async result window ---

  def async_result_record(state, seq) when is_integer(seq) do
    records = Data.default(Data.field(state, :async_results), [])
    Data.enum_find(records, &(Data.access!(&1, "seq") === seq))
  end

  def async_result_record(_state, _args), do: Effect.fail(:function_clause)

  # --- SalixAgent.ContextProviders ---

  def adopted_message?(messages) when is_list(messages) do
    Enum.any?(messages, fn message ->
      is_map(message) and both(message, "role") in ["assistant", "tool"]
    end)
  end

  def adopted_message?(_), do: false

  def adopted_llm_context?(state) do
    cond do
      is_map(state) and is_map(Map.get(state, :handover)) ->
        watermark = Data.default(Data.field(state, :compacted_through), 0)
        stored = Data.as_list(Data.default(Data.field(state, :messages), []))

        live =
          Enum.filter(stored, fn message ->
            Data.greater?(
              Data.default(if(is_map(message), do: Map.get(message, :id), else: nil), 0),
              watermark
            )
          end)

        adopted_message?(live)

      adopted_message?(Data.default(Data.field(state, :messages), [])) ->
        true

      is_map(compaction = Data.field(state, :provider_compaction)) and
          Data.entries(compaction) != [] ->
        true

      true ->
        case Data.field(state, :summary) do
          raw when is_binary(raw) -> Data.trim(raw) != ""
          nil -> false
          _ -> true
        end
    end
  end

  def latest_user_input_message(state) do
    messages = Data.as_list(Data.default(Data.field(state, :messages), []))
    Materialize.find_first(&(both(&1, "role") === "user"), Enum.reverse(messages))
  end

  def admission(state, {explicit, last_id}) do
    cond do
      Data.truthy?(explicit) and StateQuery.repair_required?(state) ->
        :visible_reply_repair_required

      Data.field(state, :status) === :active ->
        :session_active

      Data.at_most?(last_id, Data.field(state, :compacted_through)) ->
        :no_new_live_messages

      true ->
        :ok
    end
  end

  def admission(_state, _args), do: Effect.fail(:function_clause)

  # --- Conversation tail ---

  def conversation_text(bytes) when is_binary(bytes) and byte_size(bytes) > 0, do: bytes

  def conversation_text(blocks) when is_list(blocks) do
    texts =
      Enum.flat_map(blocks, fn block ->
        if both(block, "type") === "text" do
          case both(block, "text") do
            bytes when is_binary(bytes) and byte_size(bytes) > 0 -> [bytes]
            _ -> []
          end
        else
          []
        end
      end)

    case texts do
      [] -> nil
      list -> Enum.join(list, "\n")
    end
  end

  def conversation_text(_), do: nil

  def conversation_send_tool?(raw) when is_binary(raw) do
    if String.valid?(raw) do
      raw == "im_api.internal.task.create" or
        (String.starts_with?(raw, "im_api.") and
           Enum.any?(@send_suffixes, &String.ends_with?(raw, "." <> &1)))
    else
      false
    end
  end

  def conversation_send_tool?(_), do: false

  def conversation_send(call) do
    name = Data.string_chars!(both(call, "name"))
    args = ReplyQuery.decode_args(both(call, "args"))

    {target, params} =
      if name === "end_turn" do
        reply = ReplyQuery.decode_args(both(args, "reply"))
        {Data.string_chars!(both(reply, "tool")), ReplyQuery.decode_args(both(reply, "params"))}
      else
        tool = ReplyQuery.target_tool(call)
        p = if name === "call", do: ReplyQuery.decode_args(both(args, "params")), else: args
        {tool, p}
      end

    if not conversation_send_tool?(target) do
      nil
    else
      text =
        conversation_text(both(params, "text")) ||
          conversation_text(both(params, "content")) ||
          conversation_text(both(params, "message"))

      if text !== nil, do: %{"direction" => "out", "tool" => target, "text" => text}, else: nil
    end
  end

  def request_conversation_tail(state, limit) when is_integer(limit) and limit >= 0 do
    messages = list_items(request_live_messages(state))

    entries =
      Enum.reduce(messages, [], fn message, acc ->
        case message_role(message) do
          "user" ->
            case conversation_text(both(message, "content")) do
              nil ->
                acc

              text ->
                raw_actor = both(both(message, "trusted_origin"), "source_actor_type")
                actor = if is_binary(raw_actor) and raw_actor != "", do: raw_actor, else: "user"
                acc ++ [%{"direction" => "in", "from" => actor, "text" => text}]
            end

          "assistant" ->
            sends =
              message
              |> both("tool_calls")
              |> list_items()
              |> Enum.map(&conversation_send/1)
              |> Enum.reject(&is_nil/1)

            acc ++ sends

          _ ->
            acc
        end
      end)

    drop_count = max(length(entries) - limit, 0)
    Enum.drop(entries, drop_count)
  end

  def request_conversation_tail(_state, _limit), do: Effect.fail(:function_clause)

  # --- Tool-closed boundaries ---

  defp term_key(bytes) when is_binary(bytes) and bytes != "" do
    if String.valid?(bytes), do: bytes, else: nil
  end

  defp term_key(atom) when is_atom(atom) and atom !== nil do
    name = Atom.to_string(atom)
    if name == "", do: nil, else: name
  end

  defp term_key(_), do: nil

  def message_output_call_ids(message) do
    from_tool =
      if message_role(message) === "tool" do
        case term_key(tool_result_call_id(message)) do
          nil -> []
          k -> [k]
        end
      else
        []
      end

    meta = both(message, "provider_meta")

    from_meta =
      if is_map(meta) do
        meta
        |> Map.get("responses_items")
        |> Data.default(Map.get(meta, :responses_items))
        |> list_items()
        |> Enum.flat_map(fn item ->
          if is_map(item) and both(item, "type") === "function_call_output" do
            case term_key(both(item, "call_id")) do
              nil -> []
              k -> [k]
            end
          else
            []
          end
        end)
      else
        []
      end

    from_tool ++ from_meta
  end

  def message_input_call_ids(message) do
    if message_role(message) !== "assistant" do
      []
    else
      message |> assistant_tool_call_ids() |> Enum.map(&term_key/1) |> Enum.reject(&is_nil/1)
    end
  end

  def tool_closed_groups([]), do: []

  def tool_closed_groups(live) do
    arr = List.to_tuple(live)
    size = tuple_size(arr)

    latest_output =
      Enum.reduce(0..(size - 1), %{}, fn idx, acc ->
        Enum.reduce(message_output_call_ids(elem(arr, idx)), acc, fn cid, m ->
          Map.put(m, cid, idx)
        end)
      end)

    {paired_with_next, _} =
      Enum.reduce((size - 1)..0//-1, {%{}, nil}, fn idx, {paired, cur_user_source} ->
        msg = elem(arr, idx)

        if cur_user_source !== nil and is_paired_pre_delivery?(msg, cur_user_source) do
          {Map.put(paired, idx, true), cur_user_source}
        else
          role = message_role(msg)

          next_source =
            if role === "user" and StateQuery.pick(msg, "no_wake") !== true,
              do: both(msg, "source_message_id"),
              else: nil

          {paired, next_source}
        end
      end)

    {groups, current, _max_needed} =
      Enum.reduce(0..(size - 1), {[], [], 0}, fn idx, {groups, current, max_needed} ->
        msg = elem(arr, idx)

        max_needed =
          Enum.reduce(message_input_call_ids(msg), max_needed, fn cid, mx ->
            case Map.get(latest_output, cid) do
              nil -> mx
              out_idx -> max(mx, out_idx)
            end
          end)

        current = [msg | current]

        is_boundary? =
          cond do
            idx + 1 == size ->
              true

            max_needed <= idx and not Map.get(paired_with_next, idx, false) ->
              message_role(elem(arr, idx + 1)) in ["user", "assistant", "summary", "runtime"]

            true ->
              false
          end

        if is_boundary? do
          {[Enum.reverse(current) | groups], [], max_needed}
        else
          {groups, current, max_needed}
        end
      end)

    groups = if current != [], do: [Enum.reverse(current) | groups], else: groups
    Enum.reverse(groups)
  end

  def is_tool_closed_boundary?(live, through) do
    live
    |> tool_closed_groups()
    |> Enum.any?(fn grp ->
      case List.last(grp) do
        nil -> false
        last_msg -> Data.numeric_eq?(compaction_message_id(last_msg), through)
      end
    end)
  end

  def table do
    [
      {"compaction_live_messages", fn state, _ -> live_messages(state) end},
      {"request_live_messages", fn state, _ -> request_live_messages(state) end},
      {"request_conversation_tail", &request_conversation_tail/2},
      {"compaction_admission", &admission/2},
      {"compaction_context_prefix", fn state, _ -> context_prefix(state) end},
      {"provider_compaction_items", fn state, _ -> provider_compaction_items(state) end},
      {"unfinished_activation_start_id", &unfinished_activation_start_id/2},
      {"async_result_record", &async_result_record/2},
      {"adopted_llm_context?", fn state, _ -> adopted_llm_context?(state) end},
      {"latest_user_input_message", fn state, _ -> latest_user_input_message(state) end}
    ]
  end
end
