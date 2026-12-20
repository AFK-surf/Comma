defmodule SalixVerifiedKernel.Session.Replies do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, Json, Ops, ProviderReplies}

  @send_operations [
    "send_message",
    "send_text",
    "send_dm",
    "reply_message",
    "reply_text",
    "reply_image",
    "reply_file",
    "reply_video",
    "post_message",
    "post_channel_message",
    "say",
    "send_photo",
    "send_document",
    "send_image",
    "send_file",
    "upload_file"
  ]

  @chat_keys [
    "channel",
    "channel_id",
    "chat_id",
    "conversation_id",
    "open_chat_id",
    "receive_id",
    "wechat_id"
  ]
  @thread_keys ["thread_ts", "message_thread_id", "root_id"]
  @reply_keys ["reply_to_message_id", "reply_to", "message_id"]
  @place_keys @chat_keys ++ ["user_id", "open_id"]

  @spec bounded(term(), non_neg_integer()) :: binary()
  def bounded(value, limit) when is_binary(value) do
    if not String.valid?(value) do
      ""
    else
      bytes = Data.trim(value)
      if byte_size(bytes) <= limit, do: bytes, else: ""
    end
  end

  def bounded(_value, _limit), do: ""

  @spec put_bounded(map(), term(), term(), non_neg_integer()) :: map()
  def put_bounded(target, key, value, limit) do
    trimmed = bounded(value, limit)
    if trimmed == "", do: target, else: Map.put(target, key, trimmed)
  end

  @spec obligation_key(map()) :: binary()
  def obligation_key(target) do
    parts =
      if Map.get(target, "kind") === "task_card" do
        [Map.get(target, "provider"), "task_card", Map.get(target, "conversation_id")]
      else
        base = [
          Map.get(target, "provider"),
          Map.get(target, "connect_id"),
          Map.get(target, "channel"),
          Map.get(target, "thread_ts")
        ]

        if is_integer(Map.get(target, "epoch")),
          do: base ++ [Map.get(target, "epoch")],
          else: base
      end

    case Json.encode(parts) do
      nil -> Effect.fail(:invalid_term, [])
      bytes -> bytes |> Data.sha256() |> Data.hex()
    end
  end

  @spec entry_sources(term()) :: [binary()]
  def entry_sources(value) do
    value
    |> Data.wrap()
    |> Enum.filter(fn
      raw when is_binary(raw) -> byte_size(raw) > 0 and byte_size(raw) <= 256
      _ -> false
    end)
    |> Data.uniq()
  end

  @spec normalize_obligation(term()) :: map() | nil
  def normalize_obligation(value) do
    if not is_map(value) do
      nil
    else
      raw = Data.stringify(value)
      kind = bounded(Data.event(raw, "kind"), 32)
      provider = bounded(Data.event(raw, "provider"), 32)

      cond do
        kind != "" and kind != "task_card" ->
          nil

        provider == "" ->
          nil

        kind == "task_card" ->
          normalize_task_card(raw, provider)

        true ->
          normalize_person_obligation(raw, provider)
      end
    end
  end

  defp normalize_task_card(raw, provider) do
    if provider != "slack" do
      nil
    else
      conversation = bounded(Data.event(raw, "conversation_id"), 128)

      if conversation == "" do
        nil
      else
        target =
          %{"provider" => "slack", "kind" => "task_card", "conversation_id" => conversation}
          |> put_bounded("connect_id", Data.event(raw, "connect_id"), 256)
          |> put_bounded("channel", Data.event(raw, "channel"), 128)
          |> put_bounded("thread_ts", Data.event(raw, "thread_ts"), 64)

        Map.put(target, "key", obligation_key(target))
      end
    end
  end

  defp normalize_person_obligation(raw, provider) do
    connect = bounded(Data.event(raw, "connect_id"), 256)
    channel = bounded(Data.event(raw, "channel"), 128)

    if channel == "" do
      nil
    else
      thread = bounded(Data.event(raw, "thread_ts"), 64)

      target = %{
        "provider" => provider,
        "connect_id" => connect,
        "channel" => channel,
        "thread_ts" => thread
      }

      epoch = Data.event(raw, "epoch")
      target = if is_integer(epoch), do: Map.put(target, "epoch", epoch), else: target
      target = Map.put(target, "key", obligation_key(target))
      sources = entry_sources(Data.event(raw, "source_message_ids"))
      target = if sources == [], do: target, else: Map.put(target, "source_message_ids", sources)
      origin = Data.event(raw, "trusted_origin")
      target = if is_map(origin), do: Map.put(target, "trusted_origin", origin), else: target
      targets = raw |> Data.event("targets") |> Data.wrap() |> Enum.filter(&is_map/1)
      target = if targets == [], do: target, else: Map.put(target, "targets", targets)
      opened = Data.event(raw, "message_id")
      target = if is_integer(opened), do: Map.put(target, "message_id", opened), else: target
      answers = Data.event(raw, "answers_prompt")
      if is_binary(answers), do: Map.put(target, "answers_prompt", answers), else: target
    end
  end

  @spec obligation_value(term(), binary()) :: term()
  def obligation_value(value, key) when is_map(value) do
    Data.default(Map.get(value, key), Data.get_atom_key(value, key))
  end

  def obligation_value(_value, _key), do: nil

  @spec obligation_map(map()) :: map()
  def obligation_map(state) do
    value = obligation_value(state, "activation_sources")
    if is_map(value), do: value, else: %{}
  end

  @spec add_obligation(map(), term()) :: map()
  def add_obligation(state, raw) do
    target = normalize_obligation(raw)

    if is_map(target) and Map.has_key?(target, "key") do
      Data.write!(state,
        activation_sources: Map.put(obligation_map(state), Map.get(target, "key"), target)
      )
    else
      state
    end
  end

  defp origin_text(value, key) do
    v = obligation_value(value, key)

    cond do
      v === nil -> ""
      is_binary(v) or is_integer(v) or is_atom(v) -> Data.string_chars!(v)
      true -> ""
    end
  end

  @spec person_origin?(term()) :: boolean()
  def person_origin?(origin) do
    if not is_map(origin) do
      false
    else
      actor = origin_text(origin, "source_actor_type")
      actor in ["provider_user", "user"] and origin_text(origin, "provider") != ""
    end
  end

  defp first_text(_context, []), do: ""

  defp first_text(context, [key | rest]) do
    v = origin_text(context, key)
    if v != "", do: v, else: first_text(context, rest)
  end

  @spec destination_of(map(), term()) :: map()
  def destination_of(origin, source) do
    provider = origin_text(origin, "provider")

    if provider === "internal" do
      %{
        "provider" => provider,
        "connect_id" => "",
        "channel" => origin_text(origin, "conversation_id"),
        "thread_ts" => ""
      }
    else
      raw_ctx = obligation_value(origin, "provider_context")
      context = if is_map(raw_ctx), do: raw_ctx, else: %{}

      channel =
        first_text(context, [
          "channel_id",
          "chat_id",
          "wechat_id",
          "open_chat_id",
          "conversation_id"
        ])

      thread_keys =
        if provider === "slack",
          do: ["thread_ts", "message_ts"],
          else: ["thread_ts", "message_thread_id", "root_message_id"]

      thread = first_text(context, thread_keys)

      channel =
        if channel == "" do
          if is_binary(source), do: "source:" <> source, else: ""
        else
          channel
        end

      %{
        "provider" => provider,
        "connect_id" => first_text(context, ["connect_id"]),
        "channel" => channel,
        "thread_ts" => thread
      }
    end
  end

  @spec origin_targets(map()) :: [map()]
  def origin_targets(origin) do
    provider = origin_text(origin, "provider")
    actor = origin_text(origin, "source_actor_type")

    if provider === "internal" do
      conversation = origin_text(origin, "conversation_id")

      if actor !== "user" or origin_text(origin, "conversation_kind") !== "user_chat" or
           conversation == "" do
        []
      else
        [
          %{
            "tool" => "im_api.internal.send_message",
            "params" => %{"connect_id" => "internal", "conversation_id" => conversation}
          }
        ]
      end
    else
      context = obligation_value(origin, "provider_context")

      if actor !== "provider_user" or not is_map(context) do
        []
      else
        connect = origin_text(context, "connect_id")

        cond do
          connect == "" ->
            []

          provider === "telegram" ->
            chat = first_text(context, ["chat_id", "channel_id"])

            if chat == "" do
              []
            else
              [
                %{
                  "tool" => "im_api.telegram.send_message",
                  "params" => %{
                    "connect_id" => connect,
                    "chat_id" => chat,
                    "message_thread_id" => origin_text(context, "message_thread_id")
                  }
                }
              ]
            end

          true ->
            build_route_targets(ProviderReplies.route_for(provider), context, connect)
        end
      end
    end
  end

  defp build_route_targets(nil, _context, _connect), do: []

  defp build_route_targets(route, context, connect) do
    params =
      Enum.reduce_while(route.params, %{"connect_id" => connect}, fn param, acc ->
        value = origin_text(context, param.context_key)

        value =
          if value == "" and param.fallback_key !== nil do
            origin_text(context, param.fallback_key)
          else
            value
          end

        if value == "" do
          {:halt, nil}
        else
          {:cont, Map.put(acc, param.name, value)}
        end
      end)

    if params === nil do
      []
    else
      Enum.map(route.operations, fn op ->
        %{"tool" => "im_api." <> route.provider <> "." <> op, "params" => params}
      end)
    end
  end

  @spec send_operations() :: [binary()]
  def send_operations, do: @send_operations

  @spec send_operation(term()) :: {:ok, {binary(), binary()}} | :error
  def send_operation(operation) when is_binary(operation) do
    if String.valid?(operation) do
      case String.split(operation, ".") do
        ["im_api", provider, op] ->
          if op in @send_operations, do: {:ok, {provider, op}}, else: :error

        _ ->
          :error
      end
    else
      :error
    end
  end

  def send_operation(_operation), do: :error

  @spec egress_of(binary(), term(), term()) :: map()
  def egress_of(provider, params, result) do
    params = if is_map(params), do: params, else: %{}
    result = if is_map(result), do: result, else: %{}
    confirmed = first_text(result, @chat_keys)
    chat = if confirmed != "", do: confirmed, else: first_text(params, @chat_keys)
    confirmed_thread = first_text(result, ["thread_ts", "message_thread_id"])

    thread =
      if confirmed_thread != "", do: confirmed_thread, else: first_text(params, @thread_keys)

    places =
      Enum.flat_map(@place_keys, fn key ->
        v = origin_text(params, key)
        if v == "", do: [], else: [v]
      end)

    places = Data.uniq(if chat == "", do: places, else: [chat | places])
    reached = obligation_value(obligation_value(result, "delivered_to"), "participant_ids")

    base = %{
      "provider" => provider,
      "connect_id" => origin_text(params, "connect_id"),
      "chat" => chat,
      "places" => places,
      "thread" => thread,
      "reply_to" => first_text(params, @reply_keys)
    }

    if is_list(reached), do: Map.put(base, "participant_ids", reached), else: base
  end

  defp provider_of(operation) when is_binary(operation) do
    if String.valid?(operation) do
      case String.split(operation, ".") do
        ["im_api", provider, _op] -> provider
        _ -> ""
      end
    else
      ""
    end
  end

  defp provider_of(_operation), do: ""

  @spec egress_exact?(map(), map()) :: boolean()
  def egress_exact?(entry, egress) do
    entry
    |> obligation_value("targets")
    |> Data.wrap()
    |> Enum.any?(fn target ->
      tool = obligation_value(target, "tool")
      tool_provider = provider_of(tool)

      if tool_provider !== obligation_value(egress, "provider") do
        false
      else
        expected = egress_of(tool_provider, obligation_value(target, "params"), nil)
        connect = obligation_value(expected, "connect_id")
        sent = obligation_value(egress, "connect_id")
        quoted = obligation_value(expected, "reply_to")
        chat = obligation_value(expected, "chat")

        cond do
          connect != "" and sent != "" and connect != sent ->
            false

          quoted != "" ->
            quoted === obligation_value(egress, "reply_to")

          chat == "" ->
            tool === obligation_value(egress, "operation")

          true ->
            chat === obligation_value(egress, "chat") and
              obligation_value(expected, "thread") === obligation_value(egress, "thread")
        end
      end
    end)
  end

  @spec alone_entry?(map()) :: boolean()
  def alone_entry?(entry) do
    case obligation_value(entry, "channel") do
      <<"source:", _::binary>> -> true
      _ -> false
    end
  end

  @spec reached_sources(map(), map()) :: [term()]
  def reached_sources(entry, egress) do
    reached = Data.wrap(obligation_value(egress, "participant_ids"))

    entry
    |> obligation_value("targets")
    |> Data.wrap()
    |> Enum.flat_map(fn target ->
      sender = obligation_value(target, "participant")

      if is_binary(sender) and Enum.any?(reached, &(&1 === sender)) do
        [obligation_value(target, "source")]
      else
        []
      end
    end)
    |> Data.uniq()
  end

  @spec egress_answers?(map(), map()) :: boolean()
  def egress_answers?(entry, egress) do
    cond do
      obligation_value(entry, "kind") === "task_card" ->
        false

      obligation_value(entry, "provider") !== obligation_value(egress, "provider") ->
        false

      is_list(obligation_value(egress, "participant_ids")) and
          reached_sources(entry, egress) == [] ->
        false

      egress_exact?(entry, egress) ->
        true

      true ->
        channel = obligation_value(entry, "channel")
        places = Data.wrap(obligation_value(egress, "places"))
        connect = obligation_value(egress, "connect_id")
        entry_connect = obligation_value(entry, "connect_id")
        thread = obligation_value(egress, "thread")

        cond do
          not alone_entry?(entry) and not Enum.any?(places, &(&1 === channel)) ->
            false

          connect != "" and is_binary(entry_connect) and entry_connect != "" and
              connect != entry_connect ->
            false

          thread != "" ->
            thread === obligation_value(entry, "thread_ts")

          true ->
            raw_ctx =
              obligation_value(obligation_value(entry, "trusted_origin"), "provider_context")

            context = if is_map(raw_ctx), do: raw_ctx, else: %{}
            first_text(context, ["thread_ts", "message_thread_id", "root_message_id"]) == ""
        end
    end
  end

  @spec egress_event(term(), term(), term(), term(), term(), term()) :: map() | nil
  def egress_event(session_id, operation, params, result, call_id, round \\ nil) do
    case send_operation(operation) do
      :error ->
        nil

      {:ok, _} ->
        egress =
          operation
          |> provider_of()
          |> egress_of(params, result)
          |> Map.put("operation", operation)

        event = %{
          "type" => "provider_reply_obligation_resolved",
          "session_id" => session_id,
          "egress" => egress,
          "outcome" => "answered"
        }

        event = if is_binary(call_id), do: Map.put(event, "tool_call_id", call_id), else: event
        if is_integer(round), do: Map.put(event, "round", round), else: event
    end
  end

  @spec call_round(map(), term()) :: term()
  def call_round(state, id) do
    if not is_binary(id) do
      nil
    else
      messages = Data.wrap(Data.default(obligation_value(state, "messages"), []))

      found =
        Enum.find(messages, fn message ->
          obligation_value(message, "role") === "assistant" and
            message
            |> obligation_value("tool_calls")
            |> Data.wrap()
            |> Enum.any?(fn tool -> obligation_value(tool, "id") === id end)
        end)

      if found === nil, do: nil, else: obligation_value(found, "id")
    end
  end

  @spec event_round(map(), map()) :: term()
  def event_round(state, event) do
    round = Data.event(event, "round")
    if is_integer(round), do: round, else: call_round(state, Data.event(event, "tool_call_id"))
  end

  @spec resolved_key(map(), map()) :: term()
  def resolved_key(state, event) do
    key = Data.event(event, "obligation_key")

    if is_binary(key) do
      key
    else
      people =
        state
        |> obligation_map()
        |> Data.entries()
        |> Enum.map(&elem(&1, 1))
        |> Enum.filter(&(obligation_value(&1, "kind") !== "task_card"))

      egress = Data.event(event, "egress")

      cond do
        is_map(egress) ->
          resolve_by_egress(state, event, people, egress)

        Data.event(event, "handed_off") === true ->
          source = Data.event(event, "source_message_id")

          carried =
            cond do
              is_binary(source) and source != "" ->
                Enum.filter(people, fn entry ->
                  entry
                  |> obligation_value("source_message_ids")
                  |> Data.wrap()
                  |> Enum.any?(&(&1 === source))
                end)

              length(people) == 1 ->
                people

              true ->
                []
            end

          case carried do
            [entry | _] -> Map.get(entry, "key")
            [] -> nil
          end

        true ->
          nil
      end
    end
  end

  defp resolve_by_egress(state, event, people, egress) do
    call = Data.event(event, "tool_call_id")

    notices =
      state
      |> obligation_value("runtime_failure_reply")
      |> obligation_value("notices")
      |> Data.default([])
      |> Data.wrap()

    reserved =
      Enum.find(notices, fn notice ->
        is_binary(call) and obligation_value(notice, "tool_call_id") === call
      end)

    reserved_key =
      if reserved !== nil do
        k = obligation_value(reserved, "key")
        if is_map(Map.get(obligation_map(state), k)), do: k, else: nil
      else
        nil
      end

    if reserved_key !== nil do
      reserved_key
    else
      reached = Enum.filter(people, &egress_answers?(&1, egress))
      loose = Enum.filter(reached, &(not egress_exact?(&1, egress)))

      reached =
        if length(loose) > 1 do
          Enum.reject(reached, fn entry -> Enum.any?(loose, &(&1 === entry)) end)
        else
          reached
        end

      sent = event_round(state, event)

      seen =
        Enum.filter(reached, fn entry ->
          case {obligation_value(entry, "message_id"), sent} do
            {opened, round} when is_integer(opened) and is_integer(round) -> opened <= round
            _ -> false
          end
        end)

      case seen ++ reached do
        [entry | _] -> Map.get(entry, "key")
        [] -> nil
      end
    end
  end

  @spec ledger_open(map()) :: [map()]
  def ledger_open(state) do
    state
    |> obligation_map()
    |> Data.entries()
    |> Enum.map(&elem(&1, 1))
    |> Enum.sort_by(&Data.event(&1, "key"), &Data.at_most?/2)
  end

  @spec ledger_waiting(map()) :: [map()]
  def ledger_waiting(state) do
    state
    |> ledger_open()
    |> Enum.map(fn entry ->
      if obligation_value(entry, "kind") === "task_card" do
        %{"owed" => "task_card", "conversation_id" => obligation_value(entry, "conversation_id")}
      else
        base = %{
          "provider" => obligation_value(entry, "provider"),
          "place" => obligation_value(entry, "channel"),
          "thread" => obligation_value(entry, "thread_ts"),
          "source_message_ids" => Data.default(obligation_value(entry, "source_message_ids"), [])
        }

        case Data.wrap(obligation_value(entry, "targets")) do
          [primary | _] ->
            tool = obligation_value(primary, "tool")
            params = obligation_value(primary, "params")

            if is_binary(tool) and is_map(params) do
              Map.put(base, "reply_target", %{"tool" => tool, "params" => params})
            else
              base
            end

          [] ->
            base
        end
      end
    end)
  end

  @spec card_count(map()) :: non_neg_integer()
  def card_count(state) do
    state
    |> obligation_map()
    |> Data.entries()
    |> Enum.count(fn {_k, v} -> obligation_value(v, "kind") === "task_card" end)
  end

  defp awaited_prompt(state, key) do
    facts = state |> Map.get(:events) |> Data.default([]) |> Data.wrap()

    found =
      facts
      |> Enum.reverse()
      |> Enum.find(fn fact ->
        obligation_value(fact, "kind") === "activation_source_awaiting" and
          obligation_value(obligation_value(fact, "event"), "obligation_key") === key
      end)

    case found do
      nil -> nil
      fact -> obligation_value(obligation_value(fact, "event"), "tool_call_id")
    end
  end

  @spec source_entry(map(), map()) :: map() | nil
  def source_entry(state, message) do
    origin = obligation_value(message, "trusted_origin")
    source = obligation_value(message, "source_message_id")

    if obligation_value(message, "role") !== "user" or
         obligation_value(message, "no_wake") === true or
         not person_origin?(origin) or
         not is_binary(source) or source == "" do
      nil
    else
      sender = obligation_value(origin, "source_participant_id")

      targets =
        origin
        |> origin_targets()
        |> Enum.map(fn target ->
          target = Map.put(target, "source", source)
          if is_binary(sender), do: Map.put(target, "participant", sender), else: target
        end)

      place = destination_of(origin, source)
      attempt = Map.get(state, :runtime_failure_reply)
      stopped? = is_map(attempt) and is_integer(Map.get(attempt, "assistant_id"))

      place =
        if stopped?, do: Map.put(place, "epoch", Map.get(attempt, "assistant_id")), else: place

      raw =
        place
        |> Map.put("source_message_ids", [source])
        |> Map.put("trusted_origin", origin)
        |> Map.put("targets", targets)

      target = normalize_obligation(raw)

      if not (is_map(target) and Map.has_key?(target, "key")) do
        nil
      else
        obligations = obligation_map(state)

        same_place? = fn entry ->
          Enum.all?(["provider", "connect_id", "channel", "thread_ts"], fn name ->
            obligation_value(entry, name) === obligation_value(target, name)
          end)
        end

        joined =
          if stopped? or is_map(Map.get(obligations, Map.get(target, "key"))) do
            nil
          else
            obligations
            |> Data.entries()
            |> Enum.map(&elem(&1, 1))
            |> Enum.find(fn entry ->
              obligation_value(entry, "kind") !== "task_card" and
                is_integer(obligation_value(entry, "epoch")) and
                same_place?.(entry)
            end)
          end

        target =
          case joined do
            nil ->
              target

            entry ->
              target
              |> Map.put("key", Map.get(entry, "key"))
              |> Map.put("epoch", Map.get(entry, "epoch"))
          end

        key = Map.get(target, "key")
        previous = Map.get(obligations, key)

        prev_sources =
          if is_map(previous), do: Data.wrap(Map.get(previous, "source_message_ids")), else: []

        sources = entry_sources(prev_sources ++ [source])

        prev_targets = if is_map(previous), do: Data.wrap(Map.get(previous, "targets")), else: []

        earlier =
          Enum.filter(prev_targets, fn old ->
            is_map(old) and obligation_value(old, "source") !== source
          end)

        prev_opened = if is_map(previous), do: Map.get(previous, "message_id"), else: nil
        opened = Data.default(prev_opened, obligation_value(message, "id"))
        prompt = if is_map(previous), do: nil, else: awaited_prompt(state, key)

        target =
          target
          |> Map.put("targets", targets ++ earlier)
          |> Map.put("source_message_ids", sources)

        target = if is_integer(opened), do: Map.put(target, "message_id", opened), else: target
        if is_binary(prompt), do: Map.put(target, "answers_prompt", prompt), else: target
      end
    end
  end

  @spec queued_obligations(map()) :: [binary()]
  def queued_obligations(state) do
    state
    |> obligation_value("input_queue")
    |> Data.wrap()
    |> Enum.reduce([], fn item, acc ->
      payload = obligation_value(item, "payload")
      target = normalize_obligation(obligation_value(payload, "provider_reply_obligation"))

      if is_map(target) and Map.has_key?(target, "key"),
        do: acc ++ [Map.get(target, "key")],
        else: acc
    end)
  end

  @spec obligation_blocking?(map()) :: boolean()
  def obligation_blocking?(state), do: map_size(obligation_map(state)) > 0

  defp input_id(messages, source) do
    found =
      Enum.find(messages, fn message ->
        obligation_value(message, "role") === "user" and
          obligation_value(message, "source_message_id") === source
      end)

    if found === nil, do: nil, else: obligation_value(found, "id")
  end

  defp input_origin(messages, source) do
    found =
      Enum.find(messages, fn message ->
        obligation_value(message, "role") === "user" and
          obligation_value(message, "source_message_id") === source
      end)

    if found === nil, do: nil, else: obligation_value(found, "trusted_origin")
  end

  @spec remaining_entry(map(), binary(), map()) :: map() | nil
  def remaining_entry(state, key, event) do
    entry = Map.get(obligation_map(state), key)

    if not is_map(entry) or obligation_value(entry, "kind") === "task_card" do
      nil
    else
      sources = entry_sources(obligation_value(entry, "source_message_ids"))
      messages = Data.wrap(Data.default(obligation_value(state, "messages"), []))
      declined = entry_sources(Data.event(event, "source_message_ids"))
      call = Data.event(event, "tool_call_id")

      kept =
        cond do
          Data.event(event, "handed_off") === true ->
            source = Data.event(event, "source_message_id")

            if is_binary(source) and source != "",
              do: Enum.reject(sources, &(&1 === source)),
              else: []

          declined != [] ->
            Enum.reject(sources, &(&1 in declined))

          true ->
            case event_round(state, event) do
              round when is_integer(round) ->
                Enum.filter(sources, fn source ->
                  case input_id(messages, source) do
                    x when is_integer(x) -> x > round
                    _ -> false
                  end
                end)

              _ ->
                compacted = Data.default(obligation_value(state, "compacted_through"), 0)
                opened = Data.default(obligation_value(entry, "message_id"), 0)

                notice? =
                  case call do
                    <<"runtime-failure-reply:", _::binary>> -> true
                    _ -> false
                  end

                lost? =
                  is_binary(call) and not notice? and is_integer(compacted) and is_integer(opened) and
                    compacted > 0 and compacted >= opened

                if lost?, do: sources, else: []
            end
        end

      egress = Data.event(event, "egress")

      kept =
        if is_list(obligation_value(egress, "participant_ids")) do
          reached = reached_sources(entry, egress)
          Data.uniq(kept ++ Enum.reject(sources, &(&1 in reached)))
        else
          kept
        end

      if kept == [] do
        nil
      else
        ids =
          Enum.flat_map(kept, fn source ->
            case input_id(messages, source) do
              x when is_integer(x) -> [x]
              _ -> []
            end
          end)

        opened =
          case ids do
            [] -> obligation_value(entry, "message_id")
            _ -> Enum.min(ids)
          end

        targets =
          entry
          |> obligation_value("targets")
          |> Data.wrap()
          |> Enum.filter(fn target ->
            case obligation_value(target, "source") do
              src when is_binary(src) -> src in kept
              _ -> true
            end
          end)

        origin =
          kept
          |> Enum.reverse()
          |> Enum.map(&input_origin(messages, &1))
          |> Enum.find(&is_map/1)

        entry =
          entry
          |> Map.put("source_message_ids", kept)
          |> Map.put("targets", targets)

        entry = if origin !== nil, do: Map.put(entry, "trusted_origin", origin), else: entry
        if is_integer(opened), do: Map.put(entry, "message_id", opened), else: entry
      end
    end
  end

  @spec reopen_entry(map(), binary(), term()) :: map()
  def reopen_entry(rest, key, left) do
    if is_map(left), do: Data.put(rest, key, left), else: rest
  end

  @spec obligation_resolve(map(), term(), map()) :: map()
  def obligation_resolve(state, key, event) do
    if not is_binary(key) do
      state
    else
      rest = Data.remove(obligation_map(state), key)
      left = remaining_entry(state, key, event)
      Data.write!(state, activation_sources: reopen_entry(rest, key, left))
    end
  end

  @spec obligation_card(map(), term(), term()) :: map()
  def obligation_card(state, conversation, limit) do
    targets =
      state
      |> obligation_map()
      |> Data.entries()
      |> Enum.map(&elem(&1, 1))
      |> Enum.sort_by(&Data.event(&1, "key"), &Data.at_most?/2)

    replies =
      Enum.filter(targets, fn target ->
        kind = obligation_value(target, "kind")
        (kind === nil or kind === "") and obligation_value(target, "provider") === "slack"
      end)

    if replies == [] or not is_integer(limit) or limit <= 0 do
      state
    else
      base = %{"provider" => "slack", "kind" => "task_card", "conversation_id" => conversation}

      raw =
        case replies do
          [only] -> Data.merge(base, Data.select(only, ["connect_id", "channel", "thread_ts"]))
          _ -> base
        end

      target = normalize_obligation(raw)

      if not (is_map(target) and Map.has_key?(target, "key")) do
        state
      else
        key = Map.get(target, "key")
        obligations = obligation_map(state)
        queued = queued_obligations(state)
        occupied = Data.uniq((obligations |> Data.entries() |> Enum.map(&elem(&1, 0))) ++ queued)

        if Map.has_key?(obligations, key) or length(occupied) < limit do
          Data.write!(state, activation_sources: Map.put(obligations, key, target))
        else
          state
        end
      end
    end
  end

  @spec present_string?(term()) :: boolean()
  def present_string?(value), do: is_binary(value) and value != ""

  @spec scope_value(map(), binary()) :: term()
  def scope_value(value, key) do
    if Map.has_key?(value, key),
      do: Map.get(value, key),
      else: Data.get_atom_key(value, key)
  end

  @spec valid_response_identity?(term()) :: boolean()
  def valid_response_identity?(<<"rsp_", rest::binary>>) when byte_size(rest) == 24 do
    url_safe_bytes?(rest)
  end

  def valid_response_identity?(_value), do: false

  defp url_safe_bytes?(<<>>), do: true

  defp url_safe_bytes?(<<n, rest::binary>>)
       when (n >= ?A and n <= ?Z) or (n >= ?a and n <= ?z) or (n >= ?0 and n <= ?9) or n == ?- or
              n == ?_,
       do: url_safe_bytes?(rest)

  defp url_safe_bytes?(_), do: false

  @spec valid_scope?(term()) :: boolean()
  def valid_scope?(scope) when is_map(scope) do
    ids = scope_value(scope, "source_message_ids")
    messages = scope_value(scope, "source_messages")

    valid_response_identity?(scope_value(scope, "response_identity")) and
      present_string?(scope_value(scope, "conversation_id")) and
      is_list(ids) and is_list(messages) and ids != [] and
      Enum.all?(ids, &present_string?/1) and Data.uniq(ids) === ids and
      length(messages) == length(ids) and
      Enum.map(messages, fn msg ->
        if is_map(msg), do: scope_value(msg, "source_message_id"), else: nil
      end) === ids
  end

  def valid_scope?(_scope), do: false

  @spec later_person_input?(map(), term()) :: boolean()
  def later_person_input?(state, hwm) do
    if not is_integer(hwm) do
      false
    else
      messages = state |> Data.field(:messages) |> Data.default([]) |> Data.wrap()

      Enum.any?(messages, fn message ->
        if is_map(message) do
          id = Data.default(Map.get(message, :id), Map.get(message, "id"))
          role = Data.default(Map.get(message, :role), Map.get(message, "role"))
          no_wake = Data.default(Map.get(message, :no_wake), Map.get(message, "no_wake"))
          Data.integer_value(id) > hwm and role === "user" and no_wake !== true
        else
          false
        end
      end)
    end
  end

  @spec repair_after(map(), map(), map()) :: term()
  def repair_after(state, event, repair) do
    cond do
      Data.event(event, "status") in ["completed", "aborted"] ->
        nil

      later_person_input?(state, Data.event(event, "diagnostic_hwm")) ->
        Data.field(state, :visible_reply_repair)

      true ->
        repair
    end
  end

  @spec reply_repair(map(), map()) :: map()
  def reply_repair(state, event) do
    repair =
      Data.select(
        event,
        [
          "status",
          "attempts",
          "revision",
          "diagnostic_hwm",
          "completed_at_hwm",
          "public_summary",
          "created_at"
        ],
        true
      )

    current = repair_after(state, event, repair)
    updated = Data.write!(state, visible_reply_repair: current)
    seq = Data.add(Data.default(Data.field(updated, :last_seq), 0), 1)
    fact = repair |> Map.put("kind", "visible_reply_repair") |> Map.put("seq", seq)
    events = Data.append(Data.default(Data.field(updated, :events), []), [fact])
    time = Data.default(Data.event(event, "created_at"), Data.field(updated, :last_activity_at))

    Data.write!(updated,
      events: events,
      last_seq: seq,
      llm_failure_streak: nil,
      last_activity_at: Ops.metadata_seconds(time)
    )
  end

  @spec reply_intent(map(), map()) :: map()
  def reply_intent(state, event) do
    intent =
      Data.stringify(
        Data.select(event, [
          "assistant_message_id",
          "content",
          "scope",
          "idempotency_key",
          "created_at"
        ])
      )

    time = Data.default(Data.event(event, "created_at"), Data.field(state, :last_activity_at))

    Data.write!(state,
      visible_reply_intent: intent,
      last_activity_at: Ops.metadata_seconds(time)
    )
  end

  @spec retire_intent(map(), map()) :: map()
  def retire_intent(state, event) do
    intent = Data.field(state, :visible_reply_intent)

    current =
      if is_map(intent),
        do: Data.alias_val(intent, "idempotency_key", :idempotency_key),
        else: nil

    if is_binary(current) and current === Data.event(event, "idempotency_key") do
      Data.write!(state, visible_reply_intent: nil)
    else
      state
    end
  end

  @spec activation_started(map(), term()) :: map()
  def activation_started(state, raw) do
    scope = Data.stringify(raw)

    if valid_scope?(scope) do
      Data.write!(state,
        visible_reply_activation_scope: scope,
        last_activity_at: Data.field(state, :last_activity_at)
      )
    else
      state
    end
  end

  @spec activation_finished(map(), term()) :: map()
  def activation_finished(state, identity) do
    scope = Data.field(state, :visible_reply_activation_scope)

    current =
      if is_map(scope),
        do: Data.alias_val(scope, "response_identity", :response_identity),
        else: nil

    if is_binary(current) and current === identity do
      Data.write!(state, visible_reply_activation_scope: nil)
    else
      state
    end
  end

  @spec cleared_when(boolean(), term(), term()) :: term()
  def cleared_when(true, cleared, _value), do: cleared
  def cleared_when(false, _cleared, value), do: value

  @spec fences?(integer(), map()) :: boolean()
  def fences?(hwm, entry) do
    case Map.get(entry, "message_id") do
      opened when is_integer(opened) ->
        obligation_value(entry, "kind") === "task_card" or opened <= hwm

      _ ->
        true
    end
  end

  @spec session_ack(map(), map()) :: map()
  def session_ack(state, event) do
    previous = Data.field(state, :last_ack_message_id)
    next = Data.maximum(previous, Data.default(Data.event(event, "last_ack_message_id"), 0))
    advanced? = Data.greater?(next, previous)
    pairs = Data.entries(obligation_map(state))

    if next !== previous and
         Enum.any?(pairs, fn {_k, v} -> fences?(Data.integer_value(next), v) end) do
      state
    else
      keep_rounds? = Data.event(event, "keep_round_budget") === true
      kept = Enum.reject(pairs, fn {_k, v} -> fences?(Data.integer_value(next), v) end)
      obligations = cleared_when(advanced?, Map.new(kept), Data.field(state, :activation_sources))
      sources = cleared_when(advanced?, [], Data.field(state, :active_source_message_ids))
      scope = cleared_when(advanced?, nil, Data.field(state, :visible_reply_activation_scope))

      egress =
        cleared_when(
          advanced?,
          %{},
          Data.default(Data.field(state, :visible_reply_egress_facts), %{})
        )

      streak = cleared_when(advanced?, nil, Data.field(state, :runaway_unsettled_streak))

      rounds =
        cleared_when(advanced? and not keep_rounds?, nil, Data.field(state, :input_round_streak))

      attempt = Data.field(state, :runtime_failure_reply)

      attempt =
        if is_map(attempt) and
             Data.integer_value(next) >= Data.integer_value(Map.get(attempt, "assistant_id")) do
          nil
        else
          attempt
        end

      Data.write!(state,
        last_ack_message_id: next,
        activation_sources: obligations,
        active_source_message_ids: sources,
        visible_reply_activation_scope: scope,
        visible_reply_egress_facts: egress,
        runaway_unsettled_streak: streak,
        input_round_streak: rounds,
        runtime_failure_reply: attempt
      )
    end
  end

  @spec wait_exact?(map(), term()) :: boolean()
  def wait_exact?(state, id) do
    wait = Map.get(state, :wait)

    if not is_map(wait) do
      false
    else
      raw = [Data.event(wait, "tool_call_id") | Data.wrap(Data.event(wait, "tool_call_ids"))]
      ids = Data.uniq(Enum.filter(raw, &present_string?/1))

      if Data.event(wait, "source") !== "auto_wait" or not Enum.any?(ids, &(&1 === id)) do
        false
      else
        Enum.all?(ids, fn key ->
          case SalixVerifiedKernel.Session.Async.resolve_result(state, key) do
            {:ok, record} -> SalixVerifiedKernel.Session.Progress.terminal?(record)
            {:archived, seq} when is_integer(seq) -> seq > 0
            _ -> false
          end
        end)
      end
    end
  end

  @spec wait_clear(map(), map()) :: map()
  def wait_clear(state, event) do
    id = Map.get(event, "tool_call_id")

    if present_string?(id) and not wait_exact?(state, id) do
      state
    else
      state
      |> Data.write!(wait: nil)
      |> SalixVerifiedKernel.Session.Queue.prune_result_refs()
    end
  end
end
