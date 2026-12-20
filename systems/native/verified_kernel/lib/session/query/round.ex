defmodule SalixVerifiedKernel.Session.Query.Round do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    Activity,
    Async,
    Data,
    Effect,
    ProviderReplies,
    Replies
  }

  alias SalixVerifiedKernel.Session.Query.Reply, as: ReplyQuery
  alias SalixVerifiedKernel.Session.Query.State, as: StateQuery

  @onboarding_send_tools [
    "im_api.slack.post_message",
    "im_api.slack.post_channel_message",
    "im_api.feishu.send_message",
    "im_api.lark.send_message"
  ]

  def onboarding_send_tools, do: @onboarding_send_tools

  # --- Field readers ---

  def value_of(value, key) when is_map(value) and is_binary(key) do
    case Data.fetch_existing_atom(key) do
      {:ok, atom} ->
        if Map.has_key?(value, atom), do: Map.get(value, atom), else: Map.get(value, key)

      :error ->
        Map.get(value, key)
    end
  end

  def value_of(_value, _key), do: nil

  def atom_first(value, key) when is_map(value) and is_binary(key) do
    Data.default(Data.get_atom_key(value, key), Map.get(value, key))
  end

  def atom_first(_value, _key), do: nil

  def text_key(value, key) when is_map(value), do: Map.get(value, key)
  def text_key(_value, _key), do: nil

  def atom_key(value, key) when is_map(value), do: Data.get_atom_key(value, key)
  def atom_key(_value, _key), do: nil

  def present_id?(raw) when is_binary(raw), do: Data.trim(raw) != ""
  def present_id?(_), do: false

  def normalize_ids(value), do: value |> Data.wrap() |> Enum.filter(&present_id?/1) |> Data.uniq()

  defp last_ack_of(state), do: Data.default(Data.field(state, :last_ack_message_id), 0)

  # --- SalixAgent.Round ---

  def fresh_wakeable_input?(state, snapshot) do
    messages = Data.field(state, :messages)

    StateQuery.enum_any(messages, fn message ->
      id = Data.default(Data.access!(message, :id), 0)

      if not Data.at_most?(snapshot, id) do
        false
      else
        role = Data.access!(message, :role)
        (role === "user" or role === "runtime") and Data.access!(message, :no_wake) !== true
      end
    end)
  end

  def message_origin_list(message) do
    case value_of(message, "trusted_origins") do
      [_ | _] = list -> Enum.filter(list, &is_map/1)
      _ -> message |> value_of("trusted_origin") |> Data.wrap() |> Enum.filter(&is_map/1)
    end
  end

  def message_origins(message, sources) do
    member? = fn value -> value in sources end

    case value_of(message, "role") do
      "user" ->
        if member?.(value_of(message, "source_message_id")) do
          message |> value_of("trusted_origin") |> Data.wrap() |> Enum.filter(&is_map/1)
        else
          []
        end

      "runtime" ->
        inherited = normalize_ids(value_of(message, "trusted_origin_source_message_ids"))

        if Enum.any?(inherited, member?) do
          message
          |> message_origin_list()
          |> Enum.filter(fn origin ->
            source_id = text_key(origin, "source_message_id")

            if present_id?(source_id),
              do: source_id in inherited and member?.(source_id),
              else: true
          end)
        else
          []
        end

      _ ->
        []
    end
  end

  def current_turn_trusted_origins(state, [_ | _] = sources) do
    messages = Data.wrap(atom_first(state, "messages"))
    last_ack = Data.default(atom_first(state, "last_ack_message_id"), 0)

    messages
    |> Enum.reduce([], fn message, acc ->
      id = Data.default(atom_first(message, "id"), 0)

      if is_integer(id) and Data.greater?(id, last_ack),
        do: acc ++ message_origins(message, sources),
        else: acc
    end)
    |> Data.uniq()
  end

  def current_turn_trusted_origins(_state, _args), do: []

  def context_only_source_ids(state, sources) when is_list(sources) do
    messages = Data.wrap(atom_first(state, "messages"))
    last_ack = Data.default(atom_first(state, "last_ack_message_id"), 0)

    unacked =
      Enum.filter(messages, fn message ->
        id = Data.default(atom_first(message, "id"), 0)
        atom_first(message, "role") === "user" and is_integer(id) and Data.greater?(id, last_ack)
      end)

    quiet = Enum.filter(unacked, &(atom_first(&1, "no_wake") === true))
    wakeable = Enum.filter(unacked, &(atom_first(&1, "no_wake") !== true))

    sources
    |> Enum.filter(fn id ->
      Enum.any?(quiet, &(atom_first(&1, "source_message_id") === id)) and
        not Enum.any?(wakeable, &(atom_first(&1, "source_message_id") === id))
    end)
    |> Data.uniq()
  end

  def context_only_source_ids(_state, _args), do: []

  def current_turn_source(state, [_ | _] = sources) do
    messages =
      state
      |> atom_key("messages")
      |> Data.default(Data.default(text_key(state, "messages"), []))
      |> Data.wrap()

    last_ack = Data.default(atom_first(state, "last_ack_message_id"), 0)

    wakeable =
      Enum.filter(messages, fn message ->
        id = Data.default(atom_first(message, "id"), 0)

        atom_first(message, "role") === "user" and
          is_integer(id) and
          Data.greater?(id, last_ack) and
          atom_first(message, "no_wake") !== true and
          atom_first(message, "source_message_id") in sources and
          StateQuery.human_source_origin?(atom_first(message, "trusted_origin"))
      end)

    people =
      Enum.filter(wakeable, fn message ->
        text_key(atom_first(message, "trusted_origin"), "source_actor_type") in [
          "provider_user",
          "user"
        ]
      end)

    chosen =
      case List.last(people) || List.last(wakeable) do
        nil -> nil
        message -> atom_first(message, "source_message_id")
      end

    source_id = Data.default(chosen, List.last(sources))
    origins = current_turn_trusted_origins(state, [source_id])
    {source_id, List.first(Data.as_list(origins))}
  end

  def current_turn_source(_state, _args), do: {nil, nil}

  def current_source_ids(state) do
    last_ack = Data.default(value_of(state, "last_ack_message_id"), 0)
    messages = Data.wrap(value_of(state, "messages"))

    continuation =
      Enum.reduce(messages, [], fn message, acc ->
        id = value_of(message, "id")

        if is_integer(id) and Data.greater?(id, last_ack) and
             value_of(message, "role") === "runtime" and message_origin_list(message) != [] do
          acc ++ normalize_ids(value_of(message, "trusted_origin_source_message_ids"))
        else
          acc
        end
      end)

    declared = Data.as_list(ReplyQuery.current_source_message_ids(state))
    Data.uniq(declared ++ continuation)
  end

  def async_result_by_seq(state, seq) when is_integer(seq) do
    Data.enum_find(Data.default(Data.field(state, :async_results), []), fn record ->
      text_key(record, "seq") === seq
    end)
  end

  def async_result_by_seq(_state, _args), do: Effect.fail(:function_clause)

  # --- SalixAgent.PhaseTelemetry ---

  def earliest_delivered_at(state, sources) when is_list(sources) do
    messages = Data.wrap(atom_first(state, "messages"))

    assistant_ids =
      messages
      |> Enum.filter(&(atom_first(&1, "role") === "assistant"))
      |> Enum.map(&Data.default(atom_first(&1, "id"), 0))

    stamps =
      Enum.flat_map(messages, fn message ->
        id = Data.default(atom_first(message, "id"), 0)
        delivered = atom_first(message, "delivered_at_ms")

        if atom_first(message, "source_message_id") in sources and
             atom_first(message, "no_wake") !== true and
             is_integer(delivered) and
             not Enum.any?(assistant_ids, &Data.greater?(&1, id)) do
          [delivered]
        else
          []
        end
      end)

    case stamps do
      [] -> nil
      [first | rest] -> Enum.reduce(rest, first, &Data.minimum(&2, &1))
    end
  end

  def earliest_delivered_at(_state, _args), do: nil

  # --- SalixAgent.InternalSessionActor ---

  def input_queue_length(state) do
    length(StateQuery.proper_list(Data.default(Data.field(state, :input_queue), [])))
  end

  def duplicate_delivery?(_state, nil), do: false

  def duplicate_delivery?(state, source) do
    Data.set_member?(Data.field(state, :input_dedupe), source)
  end

  def delivery_admission(state, {source, payload, limit}) do
    normalized_duplicate? =
      if is_map(source) or is_list(source) do
        normalized = Data.stringify(source)
        normalized !== source and duplicate_delivery?(state, normalized)
      else
        false
      end

    cond do
      duplicate_delivery?(state, source) ->
        :duplicate

      normalized_duplicate? ->
        :duplicate

      true ->
        pre =
          payload
          |> atom_first("pre_deliveries")
          |> Data.default([])
          |> Data.wrap()

        events =
          if is_map(payload) and Map.has_key?(payload, :events) do
            Map.get(payload, :events)
          else
            Data.default(text_key(payload, "events"), [])
          end
          |> Data.wrap()

        appended =
          Enum.count(events, fn event ->
            is_map(event) and atom_first(event, "type") === "queue_append"
          end)

        incoming = 1 + length(pre) + appended

        cond do
          Data.greater?(Data.add(input_queue_length(state), incoming), limit) -> :saturated
          ReplyQuery.admission_full?(state, {payload, limit}) -> :saturated
          true -> :accept
        end
    end
  end

  def delivery_admission(_state, _args), do: Effect.fail(:function_clause)

  def wait_expired?(state) do
    wait = Data.field(state, :wait)

    if not is_map(wait) do
      false
    else
      deadline =
        Data.integer_value(
          Data.default(text_key(wait, "deadline_ms"), atom_key(wait, "deadline_ms"))
        )

      if deadline <= 0 do
        false
      else
        now = Effect.observe(:time)
        deadline <= Data.integer_value(now)
      end
    end
  end

  def terminal_async_status?(status), do: status in ["completed", "failed", "cancelled"]

  def completion_target(state, call_id) do
    raw_calls = Data.field(state, :async_tool_calls)
    calls = if is_map(raw_calls), do: raw_calls, else: %{}
    call = Map.get(calls, call_id)

    cond do
      is_map(call) ->
        if Map.has_key?(call, "status") do
          if terminal_async_status?(Map.get(call, "status")),
            do: :already_resolved,
            else: {:running, call}
        else
          {:running, call}
        end

      call !== nil ->
        :unknown

      true ->
        case Async.resolve_result(state, call_id) do
          {:ok, _} -> :already_resolved
          {:archived, _} -> :already_resolved
          _ -> :unknown
        end
    end
  end

  # --- SalixAgent.TerminalReply and the activation source ledger ---

  def channel_onboarding_origin?(origin) do
    provider = text_key(origin, "provider")

    {event_type, place} =
      cond do
        provider === "slack" -> {"member_joined_channel", "channel_id"}
        provider in ["feishu", "lark"] -> {"im.chat.member.bot.added_v1", "chat_id"}
        true -> {"", ""}
      end

    context = text_key(origin, "provider_context")

    if event_type == "" or not is_map(context) or
         text_key(context, "event_type") !== event_type do
      false
    else
      connect = text_key(context, "connect_id")
      channel = text_key(context, place)
      event = text_key(context, "event_id")

      if is_binary(connect) and connect != "" and is_binary(channel) and channel != "" and
           is_binary(event) and event != "" do
        expected =
          "im_provider:" <>
            provider <> ":" <> connect <> ":channel_joined:" <> channel <> ":" <> event

        text_key(origin, "source_message_id") === expected
      else
        false
      end
    end
  end

  def reply_targets(origin) do
    provider = text_key(origin, "provider")
    destination = text_key(origin, "provider_context")
    actor = text_key(origin, "source_actor_type")

    cond do
      provider === "internal" ->
        conversation = text_key(origin, "conversation_id")

        if actor === "user" and text_key(origin, "conversation_kind") === "user_chat" and
             is_binary(conversation) and conversation != "" do
          [
            %{
              "tool" => "im_api.internal.send_message",
              "params" => %{"connect_id" => "internal", "conversation_id" => conversation}
            }
          ]
        else
          []
        end

      actor !== "provider_user" or not is_map(destination) ->
        []

      true ->
        connect = text_key(destination, "connect_id")
        route = ProviderReplies.route_for(provider)

        cond do
          not (is_binary(connect) and connect != "") ->
            []

          route === nil ->
            []

          route.exclude_onboarding and channel_onboarding_origin?(origin) ->
            []

          true ->
            params_result =
              Enum.reduce_while(route.params, %{"connect_id" => connect}, fn param, acc ->
                val = text_key(destination, param.context_key)

                val =
                  case param.fallback_key do
                    nil -> val
                    key -> Data.default(val, text_key(destination, key))
                  end

                if is_binary(val) and val != "" do
                  {:cont, Map.put(acc, param.name, val)}
                else
                  {:halt, :missing}
                end
              end)

            case params_result do
              :missing ->
                []

              params ->
                Enum.map(route.operations, fn op ->
                  %{
                    "tool" => "im_api." <> route.provider <> "." <> op,
                    "params" => params
                  }
                end)
            end
        end
    end
  end

  def task_reply_targets(origin) do
    conversation = text_key(origin, "conversation_id")

    if text_key(origin, "provider") === "internal" and
         text_key(origin, "conversation_kind") === "agent_task" and
         is_binary(conversation) and conversation != "" do
      [
        %{
          "tool" => "im_api.internal.send_message",
          "params" => %{"connect_id" => "internal", "conversation_id" => conversation}
        }
      ]
    else
      []
    end
  end

  def internal_system_reply_targets(origin) do
    conversation = text_key(origin, "conversation_id")

    if text_key(origin, "provider") === "internal" and
         text_key(origin, "source_actor_type") === "system" and
         text_key(origin, "conversation_kind") !== "agent_task" and
         is_binary(conversation) and conversation != "" do
      [
        %{
          "tool" => "im_api.internal.send_message",
          "params" => %{"connect_id" => "internal", "conversation_id" => conversation}
        }
      ]
    else
      []
    end
  end

  def ledger_people(state) do
    state
    |> Replies.ledger_open()
    |> Enum.reject(&(is_map(&1) and Map.get(&1, "kind") === "task_card"))
  end

  def onboarding_scope(state) do
    last_ack = last_ack_of(state)
    messages = StateQuery.proper_list(Data.default(Data.field(state, :messages), []))

    found =
      Enum.filter(messages, fn message ->
        value_of(message, "role") === "user" and
          Data.greater?(value_of(message, "id"), last_ack) and
          channel_onboarding_origin?(value_of(message, "trusted_origin"))
      end)

    case found do
      [welcome] ->
        origin = value_of(welcome, "trusted_origin")
        source = value_of(welcome, "source_message_id")

        if is_binary(source) and source != "" and text_key(origin, "source_message_id") === source do
          %{
            "source_message_id" => source,
            "context_source_message_ids" => current_source_ids(state),
            "trusted_origin" => origin
          }
        else
          nil
        end

      _ ->
        nil
    end
  end

  def binding_matches?(state, args) when is_map(args) do
    cond do
      Data.field(state, :agent_id) !== text_key(args, "agent_id") ->
        false

      Data.field(state, :session_id) !== text_key(args, "session_id") ->
        false

      Data.field(state, :last_ack_message_id) !== text_key(args, "last_ack_message_id") ->
        false

      true ->
        assistant_id = text_key(args, "assistant_id")
        tool_call_id = text_key(args, "tool_call_id")
        messages = StateQuery.proper_list(Data.default(Data.field(state, :messages), []))

        Enum.all?(messages, fn message ->
          if Data.at_most?(value_of(message, "id"), assistant_id) do
            true
          else
            (value_of(message, "role") === "tool" and
               value_of(message, "tool_call_id") === tool_call_id) or
              (value_of(message, "role") === "runtime" and
                 value_of(message, "source_tool_call_id") === tool_call_id and
                 value_of(message, "no_wake") === true)
          end
        end)
    end
  end

  def binding_matches?(_state, _args), do: false

  def reply_running?(state) do
    raw = Data.field(state, :async_tool_calls)
    calls = if is_map(raw), do: raw, else: %{}

    calls
    |> Data.entries()
    |> Enum.any?(fn {_k, v} -> is_map(v) and Map.get(v, "status") === "running" end)
  end

  def onboarding_source_message_id(state, source_id) do
    found =
      Data.enum_find(Data.default(Data.field(state, :messages), []), fn message ->
        value_of(message, "source_message_id") === source_id
      end)

    if is_map(found), do: value_of(found, "id"), else: nil
  end

  def onboarding_send_completed?(state, hwm) do
    StateQuery.enum_any(Data.default(Data.field(state, :messages), []), fn message ->
      Data.greater?(value_of(message, "id"), hwm) and
        value_of(message, "role") === "tool" and
        value_of(message, "tool_name") in @onboarding_send_tools and
        value_of(message, "status") not in ["running", "async_running"]
    end)
  end

  def guard_cleanup_targets(state) do
    context = Data.wrap(current_source_ids(state))
    raw_calls = Data.default(Data.field(state, :async_tool_calls), %{})
    calls = if is_map(raw_calls), do: raw_calls, else: %{}

    calls
    |> Data.entries()
    |> Enum.filter(fn {_k, v} -> is_map(v) and Map.get(v, "status") === "running" end)
    |> Enum.filter(fn {_k, v} ->
      ids = normalize_ids(Map.get(v, "trusted_origin_source_message_ids"))
      ids != [] and Enum.all?(ids, &(&1 in context))
    end)
    |> Enum.map(&elem(&1, 0))
  end

  def turn_blocked?(state) do
    last_ack = last_ack_of(state)
    facts = StateQuery.proper_list(Data.default(Data.field(state, :events), []))

    case Enum.find(Enum.reverse(facts), &(is_map(&1) and Map.get(&1, "kind") === "turn_blocked")) do
      nil ->
        false

      fact ->
        event = Map.get(fact, "event")
        Data.greater?(if(is_map(event), do: Map.get(event, "assistant_id"), else: nil), last_ack)
    end
  end

  defp unacked_transcript?(state) do
    Data.integer_value(Data.field(state, :next_message_id)) - 1 >
      Data.integer_value(Data.field(state, :last_ack_message_id))
  end

  def failure_reason(state) do
    cond do
      Activity.terminal_failure?(state) or StateQuery.failures_exhausted?(state) ->
        "model"

      StateQuery.runaway_exhausted?(state) and unacked_transcript?(state) ->
        "runaway"

      StateQuery.model_guard_exhausted?(state) ->
        "guard"

      Activity.repair_exhausted?(state) and ledger_people(state) != [] ->
        "repair"

      turn_blocked?(state) ->
        "blocked"

      true ->
        nil
    end
  end

  def guard_disposition_pending?(state) do
    not is_map(Data.field(state, :runtime_failure_reply)) and
      failure_reason(state) !== nil and
      unacked_transcript?(state)
  end

  def llm_failure_ack?(state) do
    attempt = Data.field(state, :runtime_failure_reply)

    cond do
      is_map(attempt) and is_binary(Map.get(attempt, "notification_outcome")) ->
        not reply_running?(state) and
          ReplyQuery.blocking_obligation_count(state) == 0 and
          not StateQuery.pending_visible_reply?(state)

      ledger_people(state) != [] ->
        false

      failure_reason(state) === nil ->
        false

      true ->
        ReplyQuery.blocking_obligation_count(state) == 0 and
          not StateQuery.pending_visible_reply?(state)
    end
  end

  # --- Miniskill inputs ---

  defp norm_opt_text(raw) when is_binary(raw) and raw != "", do: raw
  defp norm_opt_text(_), do: nil

  defp first_present([]), do: nil

  defp first_present([v | rest]) do
    case norm_opt_text(v) do
      nil -> first_present(rest)
      n -> n
    end
  end

  defp miniskill_audience_key(origin) when is_map(origin) do
    case norm_opt_text(text_key(origin, "provider")) do
      nil ->
        nil

      provider ->
        raw_pc = text_key(origin, "provider_context")
        pc = if is_map(raw_pc), do: raw_pc, else: %{}

        connect_scope =
          first_present([
            text_key(pc, "connect_id"),
            text_key(origin, "connect_id"),
            text_key(pc, "workspace_id"),
            text_key(pc, "tenant_key"),
            text_key(pc, "api_key_id")
          ])

        place_scope =
          first_present([
            text_key(pc, "channel_id"),
            text_key(pc, "chat_id"),
            text_key(pc, "conversation_id"),
            text_key(pc, "wechat_id"),
            text_key(pc, "meeting_id"),
            text_key(origin, "channel_id"),
            text_key(origin, "chat_id"),
            text_key(origin, "conversation_id")
          ])

        if place_scope === nil, do: nil, else: {provider, connect_scope, place_scope}
    end
  end

  defp miniskill_audience_key(_origin), do: nil

  defp lookup_audience(_buckets, nil), do: []
  defp lookup_audience(buckets, key), do: Map.get(buckets, key, [])

  defp push_audience(buckets, key, entry) do
    existing = Map.get(buckets, key, [])
    Map.put(buckets, key, Enum.take([entry | existing], 6))
  end

  defp record_activation_audience(false, _cur_aud, _cur_orig, _ambig, aud, orig) do
    {true, aud, if(aud !== nil, do: orig, else: nil), aud === nil}
  end

  defp record_activation_audience(true, cur_aud, cur_orig, ambig, aud, _orig) do
    if not ambig and (aud === nil or cur_aud !== aud) do
      {true, nil, nil, true}
    else
      {true, cur_aud, cur_orig, ambig}
    end
  end

  defp runtime_origins(message) do
    single = value_of(message, "trusted_origin")
    from_single = if is_map(single), do: [single], else: []
    from_list = message |> value_of("trusted_origins") |> Data.wrap() |> Enum.filter(&is_map/1)
    from_single ++ from_list
  end

  def miniskill_inputs(state) do
    saved = value_of(state, "miniskills")
    through = Data.default(if(is_map(saved), do: Map.get(saved, "through"), else: nil), 0)
    ack = Data.default(value_of(state, "last_ack_message_id"), 0)
    clear_floor = Data.default(value_of(state, "clear_floor"), 0)
    clear_floor_int = if is_integer(clear_floor), do: clear_floor, else: 0
    archived_through = Data.default(value_of(state, "archived_through"), 0)
    archived_through_int = if is_integer(archived_through), do: archived_through, else: 0
    compacted_seq = Data.default(value_of(state, "compacted_seq"), 0)
    compacted_seq_int = if is_integer(compacted_seq), do: compacted_seq, else: 0
    clear_seq = Data.default(value_of(state, "clear_seq"), 0)
    clear_seq_int = if is_integer(clear_seq), do: clear_seq, else: 0
    prefix_truncated = min(archived_through_int, compacted_seq_int) > clear_seq_int
    messages = Data.wrap(value_of(state, "messages"))

    init = {
      %{},
      prefix_truncated,
      nil,
      nil,
      prefix_truncated,
      []
    }

    {_recent, _open, _aud, _orig, _ambig, inputs} =
      Enum.reduce(messages, init, fn message,
                                     {recent_by_aud, act_open, act_aud, act_orig, act_ambig,
                                      inputs} ->
        id = value_of(message, "id")

        if clear_floor_int > 0 and (not is_integer(id) or id <= clear_floor_int) do
          {recent_by_aud, act_open, act_aud, act_orig, act_ambig, inputs}
        else
          role = value_of(message, "role")
          origin = value_of(message, "trusted_origin")

          cond do
            role === "user" ->
              aud = miniskill_audience_key(origin)

              inputs =
                if is_integer(id) and Data.greater?(id, through) and Data.greater?(id, ack) and
                     value_of(message, "no_wake") !== true and
                     is_map(origin) and
                     Map.get(origin, "source_actor_type") in ["user", "provider_user"] and
                     StateQuery.human_source_origin?(origin) do
                  input = %{
                    "id" => value_of(message, "id"),
                    "source_message_id" => value_of(message, "source_message_id"),
                    "content" => value_of(message, "content"),
                    "trusted_origin" => origin,
                    "recent_messages" => Enum.reverse(lookup_audience(recent_by_aud, aud))
                  }

                  [input | inputs]
                else
                  inputs
                end

              recent_by_aud =
                if aud !== nil do
                  entry = %{
                    "role" => role,
                    "content" => value_of(message, "content"),
                    "trusted_origin" => origin
                  }

                  push_audience(recent_by_aud, aud, entry)
                else
                  recent_by_aud
                end

              {next_open, next_aud, next_orig, next_ambig} =
                record_activation_audience(act_open, act_aud, act_orig, act_ambig, aud, origin)

              {recent_by_aud, next_open, next_aud, next_orig, next_ambig, inputs}

            role === "runtime" and value_of(message, "no_wake") !== true ->
              origins = runtime_origins(message)

              {next_open, next_aud, next_orig, next_ambig} =
                if origins == [] do
                  record_activation_audience(act_open, act_aud, act_orig, act_ambig, nil, nil)
                else
                  Enum.reduce(origins, {act_open, act_aud, act_orig, act_ambig}, fn o,
                                                                                    {op, au, ori,
                                                                                     am} ->
                    record_activation_audience(op, au, ori, am, miniskill_audience_key(o), o)
                  end)
                end

              {recent_by_aud, next_open, next_aud, next_orig, next_ambig, inputs}

            role === "tool" ->
              if not act_open do
                {recent_by_aud, true, nil, nil, true, inputs}
              else
                {recent_by_aud, act_open, act_aud, act_orig, act_ambig, inputs}
              end

            role === "assistant" ->
              {assistant_aud, assistant_orig} =
                case miniskill_audience_key(origin) do
                  nil ->
                    if act_open and not act_ambig and act_aud !== nil and act_orig !== nil do
                      {act_aud, act_orig}
                    else
                      {nil, nil}
                    end

                  key ->
                    {key, origin}
                end

              recent_by_aud =
                if assistant_aud !== nil do
                  base = %{"role" => role, "content" => value_of(message, "content")}

                  entry =
                    if is_map(assistant_orig),
                      do: Map.put(base, "trusted_origin", assistant_orig),
                      else: base

                  push_audience(recent_by_aud, assistant_aud, entry)
                else
                  recent_by_aud
                end

              cond do
                Data.wrap(value_of(message, "tool_calls")) == [] ->
                  {recent_by_aud, false, nil, nil, false, inputs}

                not act_open ->
                  {next_open, next_aud, next_orig, next_ambig} =
                    record_activation_audience(
                      false,
                      nil,
                      nil,
                      false,
                      miniskill_audience_key(origin),
                      origin
                    )

                  {recent_by_aud, next_open, next_aud, next_orig, next_ambig, inputs}

                true ->
                  {recent_by_aud, act_open, act_aud, act_orig, act_ambig, inputs}
              end

            true ->
              {recent_by_aud, act_open, act_aud, act_orig, act_ambig, inputs}
          end
        end
      end)

    Enum.reverse(inputs)
  end

  def table do
    [
      {"miniskill_inputs", fn state, _ -> miniskill_inputs(state) end},
      {"runtime_failure_reason", fn state, _ -> failure_reason(state) end},
      {"llm_failure_ack?", fn state, _ -> llm_failure_ack?(state) end},
      {"guard_disposition_pending?", fn state, _ -> guard_disposition_pending?(state) end},
      {"fresh_wakeable_input?", &fresh_wakeable_input?/2},
      {"current_source_ids", fn state, _ -> current_source_ids(state) end},
      {"current_turn_trusted_origins", &current_turn_trusted_origins/2},
      {"current_turn_source", &current_turn_source/2},
      {"context_only_source_ids", &context_only_source_ids/2},
      {"async_result_by_seq", &async_result_by_seq/2},
      {"earliest_delivered_at_ms", &earliest_delivered_at/2},
      {"input_queue_length", fn state, _ -> input_queue_length(state) end},
      {"duplicate_delivery?", &duplicate_delivery?/2},
      {"wait_expired?", fn state, _ -> wait_expired?(state) end},
      {"completion_target", &completion_target/2},
      {"ledger_people", fn state, _ -> ledger_people(state) end},
      {"onboarding_scope", fn state, _ -> onboarding_scope(state) end},
      {"terminal_reply_matches?", &binding_matches?/2},
      {"terminal_reply_running?", fn state, _ -> reply_running?(state) end},
      {"onboarding_source_message_id", &onboarding_source_message_id/2},
      {"onboarding_send_completed?", &onboarding_send_completed?/2}
    ]
  end
end
